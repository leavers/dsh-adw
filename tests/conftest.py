"""Shared pytest configuration, two-phase sandbox dispatch, and compositor fixtures."""

from __future__ import annotations

import os
import signal
import sys
from collections.abc import Iterator
from contextlib import ExitStack, suppress
from dataclasses import dataclass
from pathlib import Path
from subprocess import CalledProcessError, Popen
from tempfile import mkdtemp
from time import monotonic, sleep
from types import FrameType

import pytest
from common.a11y import wait_for
from common.compositors import get_compositor
from common.desktop import Desktop, launch_app
from common.dsh_runtime import SESSION
from common.marks import (
    DEFAULT_COMPOSITOR,
    DEFAULT_SANDBOX,
    required_capabilities,
    resolve_compositors,
    resolve_sandbox,
)
from common.narration import CliOptions, load_config, parse_hold, validate_cli_options
from common.sandbox import RunOptions, get_sandbox
from common.services.process import spawn
from common.services.user_interrupt import format_interrupt_message
from common.target import AppTarget

pytest_plugins = ("common.duration_guard.plugin",)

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
        "--narrate-hold",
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
    group.addoption(
        "--narrate",
        action="store_true",
        help="show narration captions and target frames (requires --show)",
    )
    group.addoption(
        "--narrate-hold",
        default=None,
        metavar="SECONDS",
        help="seconds to hold each narration caption (default: 1.5)",
    )
    group.addoption(
        "--step",
        action="store_true",
        help="pause before each narrated step and read commands from stdin",
    )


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


def _collect_items(config: pytest.Config) -> list[pytest.Item]:
    """Collect tests in the outer process and return the collected items."""
    config._do_configure()
    try:
        session = pytest.Session.from_config(config)
        config.hook.pytest_sessionstart(session=session)
        try:
            session.perform_collect()
            return list(session.items)
        finally:
            config.hook.pytest_sessionfinish(session=session, exitstatus=0)
    finally:
        config._ensure_unconfigure()


def _target_compositors(
    items: list[pytest.Item] | None, cli_compositor: str | None
) -> tuple[str, ...]:
    """Return the compositors targeted by collected items or the CLI override."""
    if cli_compositor is not None:
        return (cli_compositor,)
    if not items:
        return (DEFAULT_COMPOSITOR,)
    names: set[str] = set()
    for item in items:
        callspec = getattr(item, "callspec", None)
        if callspec is not None and "compositor_name" in callspec.params:
            names.add(str(callspec.params["compositor_name"]))
        else:
            names.update(resolve_compositors(item, None))
    return tuple(sorted(names)) or (DEFAULT_COMPOSITOR,)


@dataclass(frozen=True)
class _CliRequest:
    """Validated outer invocation settings passed to sandbox dispatch."""

    sandbox: str | None
    compositor: str | None
    show: bool
    narrate: bool
    step: bool
    prepare: bool
    hold: float
    args: tuple[str, ...]
    extra_env: dict[str, str]


def _parse_request(config: pytest.Config) -> _CliRequest:
    """Read CLI and environment options, validate them, and build child args."""
    env_config = load_config(os.environ)
    show = bool(config.getoption("--show"))
    narrate = bool(config.getoption("--narrate")) or env_config.narrate
    step = bool(config.getoption("--step")) or env_config.step
    raw_hold = config.getoption("--narrate-hold")
    hold = parse_hold(raw_hold) if raw_hold is not None else env_config.hold
    if step:
        # Outer pytest's default fd capture redirects fd 0 to /dev/null; restore
        # the real terminal stdin before checking isatty() or launching sandboxes.
        capture = config.pluginmanager.getplugin("capturemanager")
        if capture is not None:
            capture.suspend_global_capture(in_=True)
    validate_cli_options(CliOptions(show, narrate, step, (), sys.stdin.isatty()))
    args = tuple(config.invocation_params.args)
    if step and "-s" not in args:
        args = (*args, "-s")
    extra_env: dict[str, str] = {}
    if narrate:
        extra_env["DSH_E2E_NARRATE"] = "1"
        extra_env["DSH_E2E_HOLD"] = str(hold)
    if step:
        extra_env["DSH_E2E_STEP"] = "1"
    return _CliRequest(
        sandbox=config.getoption("--sandbox"),
        compositor=config.getoption("--compositor"),
        show=show,
        narrate=narrate,
        step=step,
        prepare=bool(config.getoption("--e2e-prepare")),
        hold=hold,
        args=args,
        extra_env=extra_env,
    )


def _validate_request(request: _CliRequest, compositors: tuple[str, ...]) -> None:
    """Validate options whose compositor support depends on the targets."""
    validate_cli_options(
        CliOptions(
            show=request.show,
            narrate=request.narrate,
            step=request.step,
            compositors=compositors,
            is_tty=sys.stdin.isatty(),
        )
    )


def _run_sandbox(
    sandbox: str,
    request: _CliRequest,
    args: tuple[str, ...],
    *,
    prepare: bool = False,
) -> int:
    """Execute one sandbox request using the shared run options."""
    return get_sandbox(sandbox).run(
        RunOptions(
            prepare=prepare,
            show=request.show,
            args=args,
            extra_env=request.extra_env,
            interactive=request.step,
        )
    )


def _run_groups(items: list[pytest.Item], request: _CliRequest) -> int:
    """Run collected tests grouped by their resolved sandbox."""
    groups = _group_items_by_sandbox(items)
    if len(groups) == 1:
        (only_sandbox,) = groups
        return _run_sandbox(
            only_sandbox, request, (*request.args, f"--sandbox={only_sandbox}")
        )

    base_args = _strip_positional_targets(request.args)
    exit_code = 0
    for target_sandbox, nodeids in groups.items():
        rc = _run_sandbox(
            target_sandbox,
            request,
            (*base_args, f"--sandbox={target_sandbox}", *nodeids),
        )
        if rc != 0:
            exit_code = rc
    return exit_code


def _dispatch_request(config: pytest.Config, request: _CliRequest) -> int:
    """Route one invocation to preparation or to per-sandbox test groups."""
    if request.prepare:
        _validate_request(request, _target_compositors(None, request.compositor))
        return _run_sandbox(
            request.sandbox or DEFAULT_SANDBOX, request, request.args, prepare=True
        )

    items: list[pytest.Item] | None = None
    if request.sandbox is None or (request.narrate and request.compositor is None):
        items = _collect_items(config)
        if not items:
            return pytest.ExitCode.NO_TESTS_COLLECTED
    _validate_request(request, _target_compositors(items, request.compositor))
    if request.sandbox is not None:
        return _run_sandbox(request.sandbox, request, request.args)
    assert items is not None
    return _run_groups(items, request)


@pytest.hookimpl(tryfirst=True)
def pytest_cmdline_main(config: pytest.Config) -> int | pytest.ExitCode | None:
    """Dispatch outer pytest invocations into the selected sandbox backend."""
    if os.environ.get(SESSION) == "1" or any(
        config.getoption(option) for option in ("help", "version", "collectonly")
    ):
        return None

    previous = signal.signal(signal.SIGTERM, _terminate)
    try:
        request = _parse_request(config)
        return _dispatch_request(config, request)
    except KeyboardInterrupt as error:
        print(f"E2E: {format_interrupt_message(error)}", file=sys.stderr)
        return pytest.ExitCode.INTERRUPTED
    except (OSError, ValueError, CalledProcessError) as error:
        print(f"E2E: {error}", file=sys.stderr)
        return pytest.ExitCode.TESTS_FAILED
    finally:
        signal.signal(signal.SIGTERM, previous)


def pytest_keyboard_interrupt(excinfo: pytest.ExceptionInfo[BaseException]) -> None:
    """Print an explicit reason when user interruption aborts the inner session."""
    print(f"E2E: {format_interrupt_message(excinfo.value)}", file=sys.stderr)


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
            spawn(stack, "wireplumber", ["wireplumber", "--profile", "policy"], env)
        started = comp.start(stack, env, show)
        desktop = Desktop(stack, started, comp)
        stack.callback(desktop.clear_narration)
        yield desktop


@pytest.fixture(autouse=True)
def _reap_detached_servers(tmp_path: Path) -> Iterator[None]:
    """Stop detached `dsh web` servers spawned under this test's tmp_path."""
    yield
    victims: list[int] = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            cmdline = (entry / "cmdline").read_bytes().split(b"\0")
            environ = (entry / "environ").read_bytes().split(b"\0")
        except OSError:
            continue
        args = [arg.decode(errors="ignore") for arg in cmdline if arg]
        if not any("dsh/lib/bin.js" in arg for arg in args) or "web" not in args:
            continue
        owned = {
            f"HOME={tmp_path}".encode(),
            f"XDG_DATA_HOME={tmp_path / 'data'}".encode(),
        }
        if not any(item in environ for item in owned):
            continue
        victims.append(int(entry.name))
    for pid in victims:
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGTERM)

    def alive(pid: int) -> bool:
        """Return True while `pid` is a live (non-zombie) process."""
        try:
            # Field 3 of /proc/<pid>/stat is 'Z' once the process is a zombie.
            return (
                Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
                != "Z"
            )
        except OSError:
            return False

    deadline = monotonic() + 3
    remaining = victims
    while remaining and monotonic() < deadline:
        sleep(0.1)
        remaining = [pid for pid in remaining if alive(pid)]
    for pid in remaining:
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGKILL)


@pytest.fixture
def app(
    desktop: Desktop, tmp_path: Path, request: pytest.FixtureRequest
) -> Iterator[Popen[bytes]]:
    """Launch the real app with new preferences and a read-only E2E runtime."""
    env = AppTarget.current().prepare_env(tmp_path, need_runtime=True)
    with launch_app(desktop, env, request.node.name) as process:
        yield process
