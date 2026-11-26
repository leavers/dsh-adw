"""Start one private GNOME desktop and a fresh app for each scenario."""

import os
import re
import signal
import sys
from contextlib import ExitStack
from pathlib import Path
from subprocess import CalledProcessError, Popen, TimeoutExpired
from tempfile import TemporaryFile

import pytest
from desktop import Desktop, wait_for
from launcher import CONTAINER, launch

LOGS = Path("/logs")
DISPLAY = "e2e-wayland"


def pytest_addoption(parser):
    """Expose container preparation and the optional Wayland viewer."""
    group = parser.getgroup("GNOME E2E")
    group.addoption(
        "--e2e-prepare", action="store_true", help="prepare E2E caches online"
    )
    group.addoption("--show", action="store_true", help="show the nested GNOME desktop")


def terminate(signum, _frame):
    """Unwind the Podman launcher even if the host run is terminated."""
    raise SystemExit(128 + signum)


@pytest.hookimpl(tryfirst=True)
def pytest_cmdline_main(config):
    """Run E2E in the container and return the inner pytest exit status."""
    if os.environ.get(CONTAINER) == "1" or any(
        config.getoption(option) for option in ("help", "version", "collectonly")
    ):
        return None

    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        return launch(
            config.getoption("--e2e-prepare"),
            config.getoption("--show"),
            config.invocation_params.args,
        )
    except KeyboardInterrupt:
        return pytest.ExitCode.INTERRUPTED
    except (OSError, ValueError, CalledProcessError) as error:
        print(f"E2E: {error}", file=sys.stderr)
        return pytest.ExitCode.TESTS_FAILED
    finally:
        signal.signal(signal.SIGTERM, previous)


def start(stack, name, args, env):
    """Stop the process at teardown and retain only a redacted log tail."""
    log = stack.enter_context(TemporaryFile())
    process = Popen(args, env=env, stdout=log, stderr=log)

    def stop():
        """Flush this process's log after its last write."""
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except TimeoutExpired:
                process.kill()
                process.wait()
        log.seek(max(0, log.seek(0, os.SEEK_END) - 32_768))
        text = log.read().decode(errors="replace")
        (LOGS / f"{name}.log").write_text(redact(text))

    stack.callback(stop)
    return process


def redact(text):
    """Do not persist launch URLs, which can contain dsh session tokens."""
    return re.sub(r"https?://[^\s]+", "[URL]", text)


@pytest.fixture(scope="session")
def desktop():
    """Run Shell and sound services on private sockets, with Xwayland disabled."""
    if not (LOGS.is_dir() and Path("/fixture/runtime/.complete").is_file()):
        pytest.fail("The E2E container is missing its runtime or logs.", pytrace=False)
    env = os.environ.copy()
    runtime = Path(env["XDG_RUNTIME_DIR"])
    system_bus = f"unix:path={runtime}/system-bus"
    env["DBUS_SYSTEM_BUS_ADDRESS"] = system_bus
    args = ["gnome-shell", "--wayland", "--no-x11", "--wayland-display", DISPLAY]
    if env.get("E2E_SHOW"):
        env["WAYLAND_DISPLAY"] = "/run/e2e-parent-wayland"
        args += ["--devkit"]
    else:
        args += ["--headless", "--virtual-monitor", "1280x800"]

    with ExitStack() as stack:
        start(
            stack,
            "system-bus",
            ["dbus-daemon", "--session", "--nofork", f"--address={system_bus}"],
            env,
        )
        wait_for((runtime / "system-bus").is_socket, "the private system bus")
        start(stack, "pipewire", ["pipewire"], env)
        wait_for((runtime / "pipewire-0").is_socket, "PipeWire")
        start(stack, "wireplumber", ["wireplumber"], env)
        shell = start(stack, "gnome-shell", args, env)
        yield Desktop(stack, shell)


@pytest.fixture
def app(desktop, tmp_path, request):
    """Launch the real app with new preferences and a read-only runtime."""
    data = tmp_path / "data" / "dsh-adw"
    data.mkdir(parents=True)
    (tmp_path / "workspace").mkdir()
    (data / "runtime").symlink_to("/fixture/runtime", target_is_directory=True)
    env = os.environ | {
        "HOME": str(tmp_path),
        "XDG_DATA_HOME": str(data.parent),
        "XDG_CONFIG_HOME": str(tmp_path / "config"),
        "XDG_CACHE_HOME": str(tmp_path / "cache"),
        "WAYLAND_DISPLAY": DISPLAY,
        "GSETTINGS_SCHEMA_DIR": "/tmp/e2e-app/share/glib-2.0/schemas",
    }
    with ExitStack() as stack:
        process = start(stack, request.node.name, ["/tmp/e2e-app/bin/dsh-adw"], env)
        try:
            yield process
        finally:
            root = desktop.application()
            tree = "\n".join(
                f"{'  ' * level}{role}: {name}"
                for level, _, role, name in (desktop.tree(root) if root else ())
            )
            (LOGS / f"{request.node.name}.tree").write_text(redact(tree[:32_768]))
