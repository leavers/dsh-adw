"""Shared pytest configuration, two-phase sandbox dispatch, and compositor fixtures."""

from __future__ import annotations

import os
import signal
import sys
from collections.abc import Iterator
from contextlib import ExitStack
from pathlib import Path
from subprocess import CalledProcessError, Popen
from tempfile import mkdtemp
from types import FrameType

import pytest
from common.a11y import spawn, wait_for
from common.compositors import BaseCompositor, get_compositor
from common.desktop import Desktop, launch_app
from common.dsh_runtime import SESSION, resolve_host_runtime
from common.marks import (
    DEFAULT_COMPOSITOR,
    DEFAULT_SANDBOX,
    required_capabilities,
    resolve_sandbox,
)
from common.sandbox import get_sandbox

_VALUE_OPTIONS = frozenset(
    {
        "-c",
        "-k",
        "-m",
        "-n",
        "-o",
        "-p",
        "--capture",
        "--compositor",
        "--confcutdir",
        "--deselect",
        "--dist",
        "--ignore",
        "--ignore-glob",
        "--junitxml",
        "--log-level",
        "--maxfail",
        "--maxprocesses",
        "--numprocesses",
        "--override-ini",
        "--rootdir",
        "--sandbox",
        "--tb",
        "--tx",
        "--verbosity",
    }
)


def pytest_addoption(parser: pytest.Parser) -> None:
    """Expose sandbox, compositor, preparation, and viewer options."""
    group = parser.getgroup("dsh-adw wayland")
    group.addoption(
        "--sandbox",
        choices=("podman", "bwrap", "direct"),
        default=None,
        help="outer isolation backend (overrides @sandbox; default: podman)",
    )
    group.addoption(
        "--compositor",
        choices=("gnome-shell", "mutter", "weston"),
        default=None,
        help="Wayland compositor (overrides @compositor; default: gnome-shell)",
    )
    group.addoption(
        "--e2e-prepare", action="store_true", help="prepare test caches online"
    )
    group.addoption("--show", action="store_true", help="show the nested GNOME desktop")


def _terminate(signum: int, _frame: FrameType | None) -> None:
    """Unwind the active sandbox so it cleans up on SIGTERM."""
    raise SystemExit(128 + signum)


def _strip_positional_targets(args: tuple[str, ...]) -> list[str]:
    """Keep pytest option flags while dropping positional file/nodeid arguments."""
    kept: list[str] = []
    skip_next = False
    for arg in args:
        if skip_next:
            kept.append(arg)
            skip_next = False
            continue
        if arg.startswith("-"):
            kept.append(arg)
            if "=" not in arg and arg in _VALUE_OPTIONS:
                skip_next = True
    return kept


def _group_items_by_sandbox(items: list[pytest.Item]) -> dict[str, list[str]]:
    """Group collected pytest items by their resolved outer sandbox name."""
    groups: dict[str, list[str]] = {}
    for item in items:
        target = resolve_sandbox(item, None)
        nodeid = item.nodeid.split("[", 1)[0]
        bucket = groups.setdefault(target, [])
        if nodeid not in bucket:
            bucket.append(nodeid)
    return groups


def _collect_sandbox_groups(config: pytest.Config) -> dict[str, list[str]]:
    """Collect tests in the outer process and group node IDs by target sandbox."""
    config._do_configure()
    try:
        session = pytest.Session.from_config(config)
        config.hook.pytest_sessionstart(session=session)
        try:
            session.perform_collect()
            return _group_items_by_sandbox(session.items)
        finally:
            config.hook.pytest_sessionfinish(session=session, exitstatus=0)
    finally:
        config._ensure_unconfigure()


@pytest.hookimpl(tryfirst=True)
def pytest_cmdline_main(config: pytest.Config) -> int | pytest.ExitCode | None:
    """Dispatch outer pytest invocations into the selected sandbox backend."""
    if os.environ.get(SESSION) == "1" or any(
        config.getoption(option) for option in ("help", "version", "collectonly")
    ):
        return None

    previous = signal.signal(signal.SIGTERM, _terminate)
    try:
        cli_sandbox: str | None = config.getoption("--sandbox")
        show = bool(config.getoption("--show"))
        prepare = bool(config.getoption("--e2e-prepare"))
        args = tuple(config.invocation_params.args)

        if prepare:
            return get_sandbox(cli_sandbox or DEFAULT_SANDBOX).run(True, show, args)
        if cli_sandbox is not None:
            return get_sandbox(cli_sandbox).run(False, show, args)

        groups = _collect_sandbox_groups(config)
        if not groups:
            return pytest.ExitCode.NO_TESTS_COLLECTED
        if len(groups) == 1:
            (only_sandbox,) = groups
            return get_sandbox(only_sandbox).run(
                False, show, (*args, f"--sandbox={only_sandbox}")
            )

        base_args = _strip_positional_targets(args)
        exit_code = 0
        for target_sandbox, nodeids in groups.items():
            rc = get_sandbox(target_sandbox).run(
                False, show, (*base_args, f"--sandbox={target_sandbox}", *nodeids)
            )
            if rc != 0:
                exit_code = rc
        return exit_code
    except KeyboardInterrupt:
        return pytest.ExitCode.INTERRUPTED
    except (OSError, ValueError, CalledProcessError) as error:
        print(f"E2E: {error}", file=sys.stderr)
        return pytest.ExitCode.TESTS_FAILED
    finally:
        signal.signal(signal.SIGTERM, previous)


def pytest_generate_tests(metafunc: pytest.Metafunc) -> None:
    """Parametrize `compositor_name` from `--compositor` > `@compositor` > default."""
    if (
        "desktop" not in metafunc.fixturenames
        and "compositor_name" not in metafunc.fixturenames
    ):
        return
    cli_compositor: str | None = metafunc.config.getoption("--compositor")
    if cli_compositor is not None:
        targets: tuple[str, ...] = (cli_compositor,)
    else:
        marker = metafunc.definition.get_closest_marker("compositor")
        targets = (
            tuple(str(arg) for arg in marker.args)
            if marker and marker.args
            else (DEFAULT_COMPOSITOR,)
        )
    metafunc.parametrize("compositor_name", targets, scope="session")


def pytest_collection_modifyitems(items: list[pytest.Item]) -> None:
    """Group collected tests by `compositor_name` so session fixtures are reused."""

    def sort_key(item: pytest.Item) -> str:
        """Return the parametrized compositor name for grouping tests."""
        callspec = getattr(item, "callspec", None)
        if callspec is None:
            return ""
        return str(callspec.params.get("compositor_name", ""))

    items.sort(key=sort_key)


def pytest_runtest_setup(item: pytest.Item) -> None:
    """Skip tests whose `@requires(...)` capabilities are absent on the compositor."""
    needed = required_capabilities(item)
    if not needed:
        return
    callspec = getattr(item, "callspec", None)
    comp_name = (
        str(callspec.params["compositor_name"])
        if callspec is not None and "compositor_name" in callspec.params
        else (item.config.getoption("--compositor") or DEFAULT_COMPOSITOR)
    )
    available = get_compositor(comp_name).capabilities
    missing = sorted(needed - available)
    if missing:
        pytest.skip(
            f"requires {', '.join(missing)} "
            f"(compositor {comp_name!r} provides {sorted(available)})"
        )


def _isolate_xdist_worker(stack: ExitStack, worker_id: str) -> dict[str, str]:
    """Give each `pytest-xdist` worker its own session bus and XDG runtime root."""
    worker_home = Path(
        mkdtemp(prefix=f"{worker_id}.", dir=os.environ.get("E2E_STATE", "/tmp"))
    )
    run = worker_home / "run"
    run.mkdir(mode=0o700)
    settings = worker_home / "config/glib-2.0/settings/keyfile"
    settings.parent.mkdir(parents=True)
    settings.write_text("[org/gnome/shell]\nwelcome-dialog-last-shown-version='40.0'\n")

    bus_socket = run / "session-bus"
    bus_addr = f"unix:path={bus_socket}"
    updates: dict[str, str] = {
        "DBUS_SESSION_BUS_ADDRESS": bus_addr,
        "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={run / 'system-bus'}",
        "HOME": str(worker_home),
        "XDG_RUNTIME_DIR": str(run),
        "XDG_CONFIG_HOME": str(worker_home / "config"),
        "XDG_DATA_HOME": str(worker_home / "data"),
        "XDG_CACHE_HOME": str(worker_home / "cache"),
    }
    if parent_logs := os.environ.get("E2E_LOGS"):
        worker_logs = Path(parent_logs) / worker_id
        worker_logs.mkdir(parents=True, exist_ok=True)
        updates["E2E_LOGS"] = str(worker_logs)

    previous = {key: os.environ.get(key) for key in updates}
    os.environ.update(updates)

    def restore_env() -> None:
        """Restore worker environment variables after the session fixture exits."""
        for key, old in previous.items():
            if old is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = old

    stack.callback(restore_env)
    env = os.environ.copy()
    spawn(
        stack,
        "session-bus",
        ["dbus-daemon", "--session", "--nofork", f"--address={bus_addr}"],
        env,
    )
    wait_for(bus_socket.is_socket, f"private session bus for {worker_id}")
    return env


@pytest.fixture(scope="session")
def desktop(compositor_name: str, request: pytest.FixtureRequest) -> Iterator[Desktop]:
    """Start the requested Wayland compositor and yield a connected `Desktop`."""
    comp = get_compositor(compositor_name)
    show = bool(request.config.getoption("--show"))

    with ExitStack() as stack:
        if worker_id := os.environ.get("PYTEST_XDIST_WORKER"):
            env = _isolate_xdist_worker(stack, worker_id)
        else:
            env = os.environ.copy()
        runtime = Path(env["XDG_RUNTIME_DIR"])
        if comp.needs_system_bus:
            system_bus = env["DBUS_SYSTEM_BUS_ADDRESS"]
            spawn(
                stack,
                "system-bus",
                ["dbus-daemon", "--session", "--nofork", f"--address={system_bus}"],
                env,
            )
            wait_for((runtime / "system-bus").is_socket, "the private system bus")
        if comp.needs_pipewire:
            spawn(stack, "pipewire", ["pipewire"], env)
            wait_for((runtime / "pipewire-0").is_socket, "PipeWire")
            spawn(stack, "wireplumber", ["wireplumber"], env)
        started = comp.start(stack, env, show)
        yield Desktop(stack, started, comp)


@pytest.fixture
def app(
    desktop: Desktop, tmp_path: Path, request: pytest.FixtureRequest
) -> Iterator[Popen[bytes]]:
    """Launch the real app with new preferences and a read-only E2E runtime."""
    prefix = Path(os.environ["E2E_PREFIX"])
    runtime = resolve_host_runtime()
    env = BaseCompositor.private_environment(tmp_path, prefix, runtime=runtime)
    with launch_app(desktop, env, request.node.name) as process:
        yield process
