"""Start one private GNOME desktop and a fresh app for each scenario."""

import os
import re
import signal
import sys
from collections.abc import Sequence
from contextlib import ExitStack
from pathlib import Path
from subprocess import CalledProcessError, Popen, TimeoutExpired
from tempfile import TemporaryFile
from types import FrameType
from typing import IO

import pytest
from desktop import Desktop, wait_for
from runtimes.base import SESSION, BaseRuntime
from runtimes.host import HostRuntime
from runtimes.podman import PodmanRuntime

# libwayland uses this socket when WAYLAND_DISPLAY is unset.
DISPLAY = "wayland-0"


def pytest_addoption(parser: pytest.Parser):
    """Expose container preparation and the optional Wayland viewer."""
    group = parser.getgroup("GNOME E2E")
    group.addoption(
        "--e2e-prepare", action="store_true", help="prepare E2E caches online"
    )
    group.addoption("--show", action="store_true", help="show the nested GNOME desktop")
    group.addoption("--host", action="store_true", help="use the host GNOME toolchain")


def terminate(signum: int, _frame: FrameType | None):
    """Unwind the runtime so it can clean up on SIGTERM."""
    raise SystemExit(128 + signum)


@pytest.hookimpl(tryfirst=True)
def pytest_cmdline_main(config: pytest.Config):
    """Start the selected private session and return its pytest exit status."""
    if os.environ.get(SESSION) == "1" or any(
        config.getoption(option) for option in ("help", "version", "collectonly")
    ):
        return None

    previous = signal.signal(signal.SIGTERM, terminate)
    try:
        runtime: BaseRuntime = (
            HostRuntime() if config.getoption("--host") else PodmanRuntime()
        )
        return runtime.run(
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


def log_tail(log: IO[bytes]):
    """Read recent output without moving the running child's write offset."""
    fd = log.fileno()
    offset = max(0, os.fstat(fd).st_size - 32_768)
    return redact(os.pread(fd, 32_768, offset).decode(errors="replace"))


def start(
    stack: ExitStack,
    name: str,
    args: Sequence[str | Path],
    env: dict[str, str],
):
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
        (Path(os.environ["E2E_LOGS"]) / f"{name}.log").write_text(log_tail(log))

    stack.callback(stop)
    return process, log


def redact(text: str):
    """Do not persist launch URLs, which can contain dsh session tokens."""
    return re.sub(r"https?://[^\s]+", "[URL]", text)


@pytest.fixture(scope="session")
def desktop():
    """Run Shell and sound services on private sockets, with Xwayland disabled."""
    env = os.environ.copy()
    runtime = Path(env["XDG_RUNTIME_DIR"])
    system_bus = env["DBUS_SYSTEM_BUS_ADDRESS"]
    # The test harness drives the Shell screenshot interface; this stays inside
    # the private session launched below.
    args = [
        "gnome-shell",
        "--wayland",
        "--no-x11",
        "--unsafe-mode",
        "--wayland-display",
        DISPLAY,
    ]
    if viewer := env.get("E2E_PARENT_WAYLAND"):
        env["WAYLAND_DISPLAY"] = viewer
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
        shell, log = start(stack, "gnome-shell", args, env)
        yield Desktop(stack, shell, lambda: log_tail(log))


@pytest.fixture
def app(desktop: Desktop, tmp_path: Path, request: pytest.FixtureRequest):
    """Launch the real app with new preferences and a read-only runtime."""
    data = tmp_path / "data" / "dsh-adw"
    data.mkdir(parents=True)
    (tmp_path / "workspace").mkdir()
    (data / "runtime").symlink_to(os.environ["E2E_RUNTIME"], target_is_directory=True)
    prefix = Path(os.environ["E2E_PREFIX"])
    # Let GTK find the default socket without making dsh choose a native picker.
    env = os.environ | {
        "HOME": str(tmp_path),
        "XDG_DATA_HOME": str(data.parent),
        "XDG_CONFIG_HOME": str(tmp_path / "config"),
        "XDG_CACHE_HOME": str(tmp_path / "cache"),
        "GSETTINGS_SCHEMA_DIR": str(prefix / "share/glib-2.0/schemas"),
    }
    with ExitStack() as stack:
        process, log = start(stack, request.node.name, [prefix / "bin/dsh-adw"], env)
        try:
            wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
            yield process
        finally:
            # A critical is a call GTK or GLib refused to honour, and the widget
            # it names keeps its wrong state without an error of its own, so the
            # tree below can look right while the window is broken.
            text = log_tail(log)
            assert "CRITICAL" not in text, f"the application logged a critical:\n{text}"
            root = desktop.application()
            tree = "\n".join(
                f"{'  ' * level}{role}: {name}"
                for level, _, role, name in (desktop.tree(root) if root else ())
            )
            logs = Path(os.environ["E2E_LOGS"])
            (logs / f"{request.node.name}.tree").write_text(redact(tree[:32_768]))
