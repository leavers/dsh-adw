"""Manage the isolated headless GNOME Wayland session and runtime paths."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from collections.abc import Generator, Sequence
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import TYPE_CHECKING

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import DBusConnection, open_dbus_connection
from jeepney.wrappers import unwrap_msg

if TYPE_CHECKING:
    from common.desktop import Desktop

DISPLAY_CONFIG = (
    "/org/gnome/Mutter/DisplayConfig",
    "org.gnome.Mutter.DisplayConfig",
    "org.gnome.Mutter.DisplayConfig",
)


@dataclass(frozen=True)
class OuterSessionConfig:
    """Parameters needed to launch the inner capture runner."""

    module: str
    prefix: Path
    runtime: Path
    out_dir: Path
    use_bwrap: bool


def repo_root() -> Path:
    """Return the repository root directory."""
    return Path(__file__).resolve().parents[4]


def ensure_tests_path() -> None:
    """Expose shared `tests` modules (`common`) on `sys.path`."""
    tests_dir = str(repo_root() / "tests")
    if tests_dir not in sys.path:
        sys.path.insert(0, tests_dir)


def resolve_runtime(explicit: Path | None) -> Path:
    """Locate the prepared built-in `dsh` runtime directory."""
    if explicit is not None:
        if not (explicit / ".complete").is_file():
            raise FileNotFoundError(f"Runtime marker missing under {explicit}")
        return explicit

    ensure_tests_path()
    from common.dsh_runtime import cache_root, runtime_ready, runtime_versions

    node, dsh = runtime_versions()
    host_cache = cache_root() / f"host-{os.uname().machine}"
    runtime = host_cache / "runtime" / f"{node}-{dsh}"
    if runtime_ready(runtime, dsh):
        return runtime
    raise FileNotFoundError(
        f"Host E2E runtime missing at {runtime}; run `just test::e2e-prepare --sandbox bwrap`."
    )


def ensure_prefix(explicit: Path | None, scratch: Path) -> Path:
    """Return `explicit` install prefix or build `dsh-adw` into `scratch/app`."""
    if explicit is not None:
        if not (explicit / "bin/dsh-adw").is_file():
            raise FileNotFoundError(f"Missing binary at {explicit / 'bin/dsh-adw'}")
        return explicit

    ensure_tests_path()
    from common.dsh_runtime import cache_root

    prefix = scratch / "app"
    env = os.environ.copy()
    host_cache = cache_root() / f"host-{os.uname().machine}"
    if (host_cache / "packages").is_dir() and "ZIG_LOCAL_PKG_DIR" not in env:
        worktree = sha256(os.fsencode(repo_root())).hexdigest()[:16]
        zig_local = host_cache / "zig" / worktree
        zig_local.mkdir(parents=True, exist_ok=True)
        env["ZIG_LOCAL_CACHE_DIR"] = str(zig_local)
        env["ZIG_GLOBAL_CACHE_DIR"] = str(host_cache / "global")
        env["ZIG_LOCAL_PKG_DIR"] = str(host_cache / "packages")
    subprocess.run(
        ["zig", "build", "--prefix", str(prefix)],
        cwd=repo_root(),
        env=env,
        check=True,
    )
    return prefix


def bwrap_available() -> bool:
    """Return whether Bubblewrap can create user/network namespaces here."""
    if not shutil.which("bwrap"):
        return False
    probe = subprocess.run(
        ["bwrap", "--unshare-pid", "--unshare-net", "--ro-bind", "/", "/", "/bin/true"],
        capture_output=True,
        check=False,
    )
    return probe.returncode == 0


def _outer_env(
    state: Path, run_dir: Path, config: OuterSessionConfig
) -> dict[str, str]:
    """Build sanitized environment variables for the isolated session."""
    env = os.environ.copy()
    for drop in (
        "WAYLAND_DISPLAY",
        "DISPLAY",
        "DBUS_SESSION_BUS_ADDRESS",
        "VIRTUAL_ENV",
    ):
        env.pop(drop, None)
    env.update(
        {
            "LANG": "C.UTF-8",
            "LANGUAGE": "en",
            "HOME": str(state),
            "XDG_RUNTIME_DIR": str(run_dir),
            "XDG_CONFIG_HOME": str(state / "config"),
            "XDG_DATA_HOME": str(state / "data"),
            "XDG_CACHE_HOME": str(state / "cache"),
            "XDG_CURRENT_DESKTOP": "GNOME",
            "XDG_SESSION_TYPE": "wayland",
            "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={run_dir / 'system-bus'}",
            "GDK_BACKEND": "wayland",
            "GSETTINGS_BACKEND": "keyfile",
            "GTK_A11Y": "atspi",
            "ATSPI_DBUS_IMPLEMENTATION": "dbus-daemon",
            "DSH_SHOTS_INNER": "1",
            "DSH_SHOTS_PREFIX": str(config.prefix),
            "DSH_SHOTS_RUNTIME": str(config.runtime),
            "DSH_SHOTS_OUT": str(config.out_dir),
        }
    )
    if not config.use_bwrap:
        env["WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS"] = "1"
    return env


def _bwrap_prefix(state: Path, config: OuterSessionConfig) -> list[str]:
    """Return Bubblewrap isolation flags binding only session state and outputs."""
    args = ["bwrap", "--die-with-parent", "--unshare-pid", "--unshare-net"]
    ro_binds = (
        ("/", "/"),
        (str(config.prefix), str(config.prefix)),
        (str(config.runtime), str(config.runtime)),
    )
    rw_binds = (str(state), str(config.out_dir))
    args.extend(["--ro-bind", *ro_binds[0], "--proc", "/proc", "--dev", "/dev"])
    for tmp_dir in ("/tmp", "/run/user", "/run/dbus"):
        args.extend(["--tmpfs", tmp_dir])
    for path in rw_binds:
        args.extend(["--bind", path, path])
    for src, dst in ro_binds[1:]:
        args.extend(["--ro-bind", src, dst])
    return args


def launch_outer_session(config: OuterSessionConfig) -> None:
    """Re-execute `config.module` inside an isolated `dbus-run-session`."""
    with TemporaryDirectory(prefix="dsh-shots-") as outer:
        state = Path(outer) / "workspace"
        state.mkdir()
        run_dir = state / "run"
        run_dir.mkdir(mode=0o700)
        settings = state / "config/glib-2.0/settings"
        settings.mkdir(parents=True)
        (settings / "keyfile").write_text(
            "[org/gnome/shell]\nwelcome-dialog-last-shown-version='40.0'\n"
        )
        env = _outer_env(state, run_dir, config)
        cmd = _bwrap_prefix(state, config) if config.use_bwrap else []
        cmd.extend(["dbus-run-session", "--", sys.executable, "-m", config.module])
        subprocess.run(cmd, env=env, check=True)


def spawn_managed(
    stack: ExitStack,
    args: Sequence[str | Path],
    env: dict[str, str],
) -> subprocess.Popen[bytes]:
    """Start a background process and terminate it when `stack` exits."""
    proc = subprocess.Popen(
        [str(arg) for arg in args],
        env=env,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )

    def stop() -> None:
        """Terminate or kill the managed child process."""
        if proc.poll() is not None:
            return
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    stack.callback(stop)
    return proc


def _apply_monitor_scale(bus: DBusConnection, addr: DBusAddress, scale: float) -> None:
    """Apply `scale` to the first virtual monitor on `DisplayConfig`."""
    ensure_tests_path()
    from common.desktop import wait_for

    state = wait_for(
        lambda: unwrap_msg(
            bus.send_and_get_reply(new_method_call(addr, "GetCurrentState"), timeout=2)
        ),
        "Mutter DisplayConfig state",
    )
    serial, monitors, _, _ = state
    connector = monitors[0][0][0]
    mode_id = next(mode[0] for mode in monitors[0][1] if mode[6].get("is-current"))
    unwrap_msg(
        bus.send_and_get_reply(
            new_method_call(
                addr,
                "ApplyMonitorsConfig",
                "uua(iiduba(ssa{sv}))a{sv}",
                (serial, 1, [(0, 0, scale, 0, True, [(connector, mode_id, {})])], {}),
            ),
            timeout=3,
        )
    )


def configure_hidpi(scale: float = 2.0) -> None:
    """Configure the headless virtual monitor to render at `scale` (2.0 for HiDPI)."""
    path, bus_name, iface = DISPLAY_CONFIG
    addr = DBusAddress(path, bus_name=bus_name, interface=iface)
    bus = open_dbus_connection()
    try:
        _apply_monitor_scale(bus, addr, scale)
    finally:
        bus.close()


@contextmanager
def headless_desktop(
    width: int = 2800, height: int = 2000, scale: float = 2.0
) -> Generator[Desktop]:
    """Boot a private headless GNOME Shell session with HiDPI scaling enabled."""
    ensure_tests_path()
    from common.compositors import StartedCompositor
    from common.desktop import Desktop, wait_for

    run_dir = Path(os.environ["XDG_RUNTIME_DIR"])
    env = os.environ.copy()
    with ExitStack() as stack:
        spawn_managed(
            stack,
            [
                "dbus-daemon",
                "--session",
                "--nofork",
                f"--address={env['DBUS_SYSTEM_BUS_ADDRESS']}",
            ],
            env,
        )
        wait_for((run_dir / "system-bus").is_socket, "private system bus")
        spawn_managed(stack, ["pipewire"], env)
        wait_for((run_dir / "pipewire-0").is_socket, "PipeWire")
        spawn_managed(stack, ["wireplumber"], env)
        shell = spawn_managed(
            stack,
            [
                "gnome-shell",
                "--wayland",
                "--no-x11",
                "--unsafe-mode",
                "--headless",
                "--virtual-monitor",
                f"{width}x{height}",
                "--wayland-display",
                "wayland-0",
            ],
            env,
        )
        configure_hidpi(scale)
        yield Desktop(stack, StartedCompositor(shell, lambda: ""))
