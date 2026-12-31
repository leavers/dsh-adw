"""Isolated, scenario-based local demo launcher for `just app::demo`."""

from __future__ import annotations

import fcntl
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

from .common.cli import RecipeHelp, make_parser, repo_root
from .demo_build import (
    AnnounceFn,
    RunHeartbeatFn,
    ensure_binary,
    ensure_private_dir,
    ensure_runtime,
)

APP_ID = "io.github.leavers.dsh-adw"
APP_WINDOW_PATH = "/io/github/leavers/dsh_adw/window/1"
DEMO_MARKER = ".dsh-adw-demo-v1"

_KEEP_ENV_EXACT = frozenset(
    {
        "COLORTERM",
        "DISPLAY",
        "DSH_ADW_CN_MIRROR",
        "DSH_ADW_E2E_CACHE",
        "DSH_ADW_ZIG_CPU",
        "GDK_BACKEND",
        "GDK_SCALE",
        "GSK_RENDERER",
        "LANG",
        "LIBGL_ALWAYS_SOFTWARE",
        "NO_AT_BRIDGE",
        "PATH",
        "TERM",
        "TZ",
        "WEBKIT_DISABLE_DMABUF_RENDERER",
        "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS",
        "XDG_SESSION_TYPE",
    }
)

__all__ = [
    "APP_ID",
    "APP_WINDOW_PATH",
    "DEMO_MARKER",
    "SCENARIOS",
    "DemoRunDir",
    "Scenario",
    "build_isolated_env",
    "demo_base_dir",
    "format_scenarios_list",
    "gdbus_activate_share_cmd",
    "gdbus_describe_share_cmd",
    "handler",
    "link_runtime",
    "link_wayland_socket",
    "resolve_host_wayland_socket",
    "write_keyfile",
]


@dataclass(frozen=True)
class Scenario:
    """Declarative definition of a `just app::demo` scenario."""

    name: str
    description: str
    default_mode: str
    post_action: str | None = None

    @property
    def needs_runtime(self) -> bool:
        """Whether this scenario requires the built-in `dsh` runtime cache."""
        return self.default_mode == "builtin-dsh"


SCENARIOS: dict[str, Scenario] = {
    "default": Scenario(
        name="default",
        description="Open the initialization connection page (default-mode='none').",
        default_mode="none",
        post_action=None,
    ),
    "builtin": Scenario(
        name="builtin",
        description="Start directly into the built-in dsh main view.",
        default_mode="builtin-dsh",
        post_action=None,
    ),
    "builtin::share-qr": Scenario(
        name="builtin::share-qr",
        description=(
            "Start built-in dsh and open the Share via QR Code dialog "
            "(Sharing switch remains off)."
        ),
        default_mode="builtin-dsh",
        post_action="win.share",
    ),
}


def format_scenarios_list() -> str:
    """Format registered scenarios for `just app::demo --list`."""
    width = max(len(name) for name in SCENARIOS)
    lines = [f"{name:<{width}}  {s.description}" for name, s in SCENARIOS.items()]
    return "\n".join(lines)


def demo_base_dir(tmp_root: Path | None = None) -> Path:
    """Return `$TMPDIR/dsh-adw-demo-<UID>`, rejecting symlinks and wrong owners."""
    root = (tmp_root if tmp_root is not None else Path(tempfile.gettempdir())).resolve()
    base = root / f"dsh-adw-demo-{os.getuid()}"
    return ensure_private_dir(base, mode=0o700)


def _reclaim_stale_runs(base: Path) -> None:
    """Remove stale `run-*` directories while the caller holds the base lock."""
    for entry in base.iterdir():
        if (
            not entry.is_dir()
            or entry.is_symlink()
            or not entry.name.startswith("run-")
        ):
            continue
        marker = entry / DEMO_MARKER
        if not marker.exists() and not marker.is_symlink():
            # Created before SIGKILL wrote the marker; safe under base `.lock`.
            shutil.rmtree(entry, ignore_errors=True)
            continue
        if not marker.is_file() or marker.is_symlink():
            continue
        try:
            fd = os.open(marker, os.O_RDONLY)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue
        finally:
            os.close(fd)
        shutil.rmtree(entry, ignore_errors=True)


class DemoRunDir:
    """Context manager for an isolated, flock-protected demo runtime directory."""

    def __init__(self, scenario: str, tmp_root: Path | None = None) -> None:
        self.scenario = scenario
        self._tmp_root = tmp_root
        self.base: Path | None = None
        self.path: Path | None = None
        self._marker_fd: int | None = None

    def __enter__(self) -> Path:
        base = demo_base_dir(self._tmp_root)
        self.base = base
        lock_path = base / ".lock"
        lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        run_dir: Path | None = None
        marker_fd: int | None = None
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX)
            _reclaim_stale_runs(base)
            run_dir = base / f"run-{os.getpid()}-{uuid.uuid4().hex[:8]}"
            run_dir.mkdir(mode=0o700)
            for sub in ("home", "config", "data", "cache", "state", "tmp", "run"):
                (run_dir / sub).mkdir(mode=0o700)
            marker = run_dir / DEMO_MARKER
            marker_fd = os.open(marker, os.O_CREAT | os.O_RDWR, 0o600)
            fcntl.flock(marker_fd, fcntl.LOCK_EX)
            payload = json.dumps(
                {
                    "pid": os.getpid(),
                    "scenario": self.scenario,
                    "created_at": time.time(),
                }
            )
            os.write(marker_fd, (payload + "\n").encode("utf-8"))
            self.path = run_dir
            self._marker_fd = marker_fd
            marker_fd = None
            run_dir = None
            return self.path
        except BaseException:
            if marker_fd is not None:
                os.close(marker_fd)
            if run_dir is not None:
                shutil.rmtree(run_dir, ignore_errors=True)
            raise
        finally:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_UN)
            finally:
                os.close(lock_fd)

    def __exit__(self, *_: object) -> None:
        if self._marker_fd is not None:
            try:
                os.close(self._marker_fd)
            except OSError:
                pass
            self._marker_fd = None
        if self.path is not None:
            shutil.rmtree(self.path, ignore_errors=True)
            self.path = None


def resolve_host_wayland_socket(env: Mapping[str, str] | None = None) -> Path:
    """Locate the host Wayland socket without starting or mutating anything."""
    source = os.environ if env is None else env
    display = source.get("WAYLAND_DISPLAY", "")
    if not display:
        raise RuntimeError(
            "WAYLAND_DISPLAY is not set; `just app::demo` requires a Wayland session."
        )
    if display.startswith("/"):
        socket = Path(display)
    else:
        runtime_dir = source.get("XDG_RUNTIME_DIR", "")
        if not runtime_dir:
            raise RuntimeError(
                f"XDG_RUNTIME_DIR is not set; cannot locate Wayland socket {display!r}."
            )
        socket = Path(runtime_dir) / display
    if not socket.is_socket():
        raise RuntimeError(f"No Wayland socket found at {socket}.")
    return socket


def link_wayland_socket(run_dir: Path, host_socket: Path) -> str:
    """Symlink the host Wayland socket into the private `XDG_RUNTIME_DIR`."""
    private_run = run_dir / "run"
    private_run.mkdir(mode=0o700, exist_ok=True)
    link_path = private_run / host_socket.name
    if link_path.is_symlink() or link_path.exists():
        link_path.unlink()
    link_path.symlink_to(host_socket.resolve())
    return host_socket.name


def write_keyfile(run_dir: Path, default_mode: str) -> Path:
    """Write the isolated GSettings keyfile for the demo scenario."""
    keyfile = run_dir / "config" / "glib-2.0" / "settings" / "keyfile"
    keyfile.parent.mkdir(parents=True, exist_ok=True)
    content = (
        "[io/github/leavers/dsh-adw]\n"
        f"default-mode='{default_mode}'\n"
        "builtin-auto-update=false\n"
    )
    keyfile.write_text(content, encoding="utf-8")
    return keyfile


def link_runtime(run_dir: Path, runtime_cache: Path) -> Path:
    """Symlink the verified built-in runtime into `<run>/data/dsh-adw/runtime`."""
    dest = run_dir / "data" / "dsh-adw" / "runtime"
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.is_symlink() or dest.exists():
        dest.unlink()
    dest.symlink_to(runtime_cache, target_is_directory=True)
    return dest


def build_isolated_env(
    root: Path,
    run_dir: Path,
    wayland_name: str,
    host_env: Mapping[str, str] | None = None,
) -> dict[str, str]:
    """Build a sanitized environment isolated from host D-Bus, dconf, and DSH_HOME."""
    source = os.environ if host_env is None else host_env
    env: dict[str, str] = {}
    for key, value in source.items():
        if key in _KEEP_ENV_EXACT or key.startswith("LC_"):
            env[key] = value
    env.update(
        {
            "HOME": str(run_dir / "home"),
            "XDG_CONFIG_HOME": str(run_dir / "config"),
            "XDG_DATA_HOME": str(run_dir / "data"),
            "XDG_CACHE_HOME": str(run_dir / "cache"),
            "XDG_STATE_HOME": str(run_dir / "state"),
            "TMPDIR": str(run_dir / "tmp"),
            "XDG_RUNTIME_DIR": str(run_dir / "run"),
            "WAYLAND_DISPLAY": wayland_name,
            "GSETTINGS_BACKEND": "keyfile",
        }
    )
    schema_dir = root / "zig-out" / "share" / "glib-2.0" / "schemas"
    if schema_dir.is_dir():
        env["GSETTINGS_SCHEMA_DIR"] = str(schema_dir)
    return env


def _gdbus_window_action_cmd(method: str, *action_args: str) -> list[str]:
    """Build a `gdbus call` command targeting `org.gtk.Actions` on window 1."""
    return [
        "gdbus",
        "call",
        "--session",
        "--dest",
        APP_ID,
        "--object-path",
        APP_WINDOW_PATH,
        "--method",
        f"org.gtk.Actions.{method}",
        *action_args,
    ]


def gdbus_describe_share_cmd() -> list[str]:
    """Build the `gdbus` command probing whether `win.share` is exported."""
    return _gdbus_window_action_cmd("Describe", "share")


def gdbus_activate_share_cmd() -> list[str]:
    """Build the `gdbus` command opening `Share via QR Code` (switch stays off)."""
    return _gdbus_window_action_cmd("Activate", "share", "[]", "{}")


def _socket_inodes_for_pid(pid: int) -> set[str]:
    """Return the set of socket inodes currently open in process `pid`."""
    inodes: set[str] = set()
    try:
        entries = list(Path(f"/proc/{pid}/fd").iterdir())
    except OSError:
        return inodes
    for entry in entries:
        try:
            target = os.readlink(entry)
        except OSError:
            continue
        if target.startswith("socket:[") and target.endswith("]"):
            inodes.add(target[8:-1])
    return inodes


def _has_listen_inode(table: str, inodes: set[str]) -> bool:
    """Return True if `/proc/<pid>/net/tcp*` lists any inode in LISTEN (0A) state."""
    try:
        lines = Path(table).read_text(encoding="utf-8").splitlines()[1:]
    except OSError:
        return False
    for line in lines:
        parts = line.split()
        if len(parts) >= 10 and parts[3] == "0A" and parts[9] in inodes:
            return True
    return False


def _pid_has_listening_tcp(pid: int) -> bool:
    """Return True if process `pid` owns a TCP socket in LISTEN state (0A)."""
    inodes = _socket_inodes_for_pid(pid)
    if not inodes:
        return False
    return _has_listen_inode(f"/proc/{pid}/net/tcp", inodes) or _has_listen_inode(
        f"/proc/{pid}/net/tcp6", inodes
    )


def _find_builtin_dsh_pids(run_dir: Path, proc_root: Path = Path("/proc")) -> list[int]:
    """Return all built-in `dsh web` node PIDs belonging to this demo `run_dir`."""
    expected_home = b"DSH_HOME=" + os.fsencode(
        run_dir / "data" / "dsh-adw" / "dsh-home"
    )
    expected_exe = os.path.realpath(
        run_dir / "data" / "dsh-adw" / "runtime" / "node" / "bin" / "node"
    )
    matches: list[int] = []
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            exe = os.path.realpath(os.readlink(entry / "exe"))
        except OSError:
            continue
        if exe != expected_exe:
            continue
        try:
            cmdline = (entry / "cmdline").read_bytes()
            environ = (entry / "environ").read_bytes().split(b"\0")
        except OSError:
            continue
        if b"dsh" not in cmdline or expected_home not in environ:
            continue
        matches.append(int(entry.name))
    return matches


def _probe_share_action() -> bool:
    """Return True when `win.share` is exported on the private session bus."""
    try:
        probe = subprocess.run(
            gdbus_describe_share_cmd(),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5.0,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return False
    return probe.returncode == 0


def _activate_share_action() -> bool:
    """Call `org.gtk.Actions.Activate` on `win.share` and report success."""
    try:
        result = subprocess.run(
            gdbus_activate_share_cmd(),
            capture_output=True,
            text=True,
            timeout=5.0,
            check=False,
        )
    except subprocess.TimeoutExpired:
        print(
            "app::demo: warning: timed out activating win.share.",
            file=sys.stderr,
            flush=True,
        )
        return False
    if result.returncode != 0:
        print(
            f"app::demo: warning: failed to activate win.share: {result.stderr.strip()}",
            file=sys.stderr,
            flush=True,
        )
        return False
    print(
        "app::demo: opened Share via QR Code dialog (Sharing switch left off).",
        flush=True,
    )
    return True


def _wait_and_activate_share(
    proc: subprocess.Popen[bytes],
    run_dir: Path,
    *,
    timeout: float = 60.0,
    settle_seconds: float = 1.5,
) -> bool:
    """Wait for `win.share` and the local `dsh web` listener, then open Share dialog."""
    deadline = time.monotonic() + timeout
    action_ready = False
    listener_ready = False
    while time.monotonic() < deadline and proc.poll() is None:
        if not action_ready:
            action_ready = _probe_share_action()
        if action_ready and any(
            _pid_has_listening_tcp(pid) for pid in _find_builtin_dsh_pids(run_dir)
        ):
            listener_ready = True
            break
        time.sleep(0.2)

    if proc.poll() is not None:
        return False
    if not (action_ready and listener_ready):
        print(
            "app::demo: warning: timed out waiting for built-in dsh web; "
            "open Share via QR Code manually from the menu.",
            file=sys.stderr,
            flush=True,
        )
        return False

    time.sleep(settle_seconds)
    if proc.poll() is not None:
        return False
    return _activate_share_action()


def _session_main(argv: list[str]) -> int:
    """Internal `dbus-run-session` trampoline: launch `dsh-adw` and optional action."""
    if len(argv) < 3:
        print("app::demo: invalid internal session invocation", file=sys.stderr)
        return 2
    binary, run_dir_str, post_action = argv[0], argv[1], argv[2]
    run_dir = Path(run_dir_str)
    app_env = {k: v for k, v in os.environ.items() if k != "PYTHONPATH"}
    proc = subprocess.Popen([binary], env=app_env)

    def _forward_signal(signum: int, _frame: object) -> None:
        """Forward termination signals to the `dsh-adw` child process."""
        if proc.poll() is None:
            proc.send_signal(signum)

    signal.signal(signal.SIGTERM, _forward_signal)
    signal.signal(signal.SIGINT, _forward_signal)

    if post_action == "win.share":
        thread = threading.Thread(
            target=_wait_and_activate_share,
            args=(proc, run_dir),
            daemon=True,
        )
        thread.start()

    rc = proc.wait()
    return 128 + (-rc) if rc < 0 else rc


def _live_pgid_members(pgid: int, proc_root: Path = Path("/proc")) -> list[int]:
    """Return PIDs in process group `pgid` that are not zombies."""
    members: list[int] = []
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            stat_text = (entry / "stat").read_text(encoding="utf-8")
            fields = stat_text.rsplit(")", 1)[1].split()
            state = fields[0]
            entry_pgid = int(fields[2])
        except OSError, IndexError, ValueError:
            continue
        if entry_pgid == pgid and state != "Z":
            members.append(int(entry.name))
    return members


def _wait_pgid_drained(pgid: int, timeout: float) -> bool:
    """Wait until no non-zombie process remains in process group `pgid`."""
    deadline = time.monotonic() + timeout
    while True:
        if not _live_pgid_members(pgid):
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.05)


def _terminate_process_group(
    proc: subprocess.Popen[bytes],
    *,
    term_timeout: float = 5.0,
    kill_timeout: float = 2.0,
) -> None:
    """Terminate all live members in `proc`'s group and reap `proc`.

    Caller must keep `proc` unreaped (e.g. via `os.waitid(..., WNOWAIT)`) until
    this function runs so the kernel cannot reuse `proc.pid` as another PGID.
    """
    pgid = proc.pid
    if _live_pgid_members(pgid):
        try:
            os.killpg(pgid, signal.SIGTERM)
        except ProcessLookupError, PermissionError:
            pass
        if not _wait_pgid_drained(pgid, term_timeout):
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError, PermissionError:
                pass
            _wait_pgid_drained(pgid, kill_timeout)
    if proc.poll() is None:
        try:
            proc.wait(timeout=1.0)
        except subprocess.TimeoutExpired:
            pass


def _wait_leader_exited(
    proc: subprocess.Popen[bytes],
    received_signal: list[int],
    *,
    term_timeout: float = 5.0,
    kill_timeout: float = 2.0,
) -> int:
    """Wait for `proc` to exit without reaping it so `pgid` stays pinned."""
    deadline: float | None = None
    kill_deadline: float | None = None
    kill_sent = False
    pgid = proc.pid
    while True:
        if received_signal and not kill_sent and deadline is None:
            deadline = time.monotonic() + term_timeout
        try:
            info = os.waitid(
                os.P_PID,
                proc.pid,
                os.WEXITED | os.WNOWAIT | os.WNOHANG,
            )
        except ChildProcessError:
            break
        if info is not None:
            break
        now = time.monotonic()
        if not kill_sent and deadline is not None and now >= deadline:
            try:
                os.killpg(pgid, signal.SIGKILL)
            except ProcessLookupError, PermissionError:
                pass
            kill_sent = True
            kill_deadline = now + kill_timeout
        elif kill_sent and kill_deadline is not None and now >= kill_deadline:
            break
        time.sleep(0.05)

    _terminate_process_group(proc, term_timeout=term_timeout, kill_timeout=kill_timeout)
    try:
        rc = proc.wait(timeout=1.0)
    except subprocess.TimeoutExpired:
        rc = None
    if received_signal:
        return 128 + received_signal[0]
    if rc is None:
        return 1
    return 128 + (-rc) if rc < 0 else rc


_TERM_TIMEOUT_SECONDS = 5.0


def _launch_demo(
    binary: Path,
    run_dir: Path,
    scenario: Scenario,
    env: dict[str, str],
) -> int:
    """Launch `dsh-adw` under `dbus-run-session` inside a dedicated process group."""
    src_dir = str(Path(__file__).resolve().parents[1])
    inner_env = dict(env)
    inner_env["PYTHONPATH"] = src_dir
    cmd = [
        "dbus-run-session",
        "--",
        sys.executable,
        "-m",
        "just.demo",
        "--_session",
        str(binary),
        str(run_dir),
        scenario.post_action or "none",
    ]
    blocked = {signal.SIGINT, signal.SIGTERM}
    prev_mask = signal.pthread_sigmask(signal.SIG_BLOCK, blocked)
    received_signal: list[int] = []
    prev_sigint = signal.getsignal(signal.SIGINT)
    prev_sigterm = signal.getsignal(signal.SIGTERM)
    proc: subprocess.Popen[bytes] | None = None

    def _restore_child_sigmask() -> None:
        """Restore the parent signal mask before exec so children receive signals."""
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)

    try:
        # `_launch_demo` runs single-threaded, so `preexec_fn` safely unblocks
        # SIGINT/SIGTERM for `dbus-run-session` and its descendants.
        proc = subprocess.Popen(
            cmd,
            cwd=repo_root(),
            env=inner_env,
            start_new_session=True,
            preexec_fn=_restore_child_sigmask,
        )
        pgid = proc.pid

        def _on_signal(signum: int, _frame: object) -> None:
            """Forward signals to `pgid`; escalate to SIGKILL on a repeated signal."""
            if not received_signal:
                received_signal.append(signum)
                sig = signum
            else:
                sig = signal.SIGKILL
            try:
                os.killpg(pgid, sig)
            except ProcessLookupError, PermissionError:
                pass

        signal.signal(signal.SIGINT, _on_signal)
        signal.signal(signal.SIGTERM, _on_signal)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)

    assert proc is not None
    try:
        return _wait_leader_exited(
            proc, received_signal, term_timeout=_TERM_TIMEOUT_SECONDS
        )
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        signal.signal(signal.SIGTERM, prev_sigterm)
        if proc.returncode is None:
            _terminate_process_group(proc, term_timeout=_TERM_TIMEOUT_SECONDS)


def _check_host_tools(scenario: Scenario) -> None:
    """Ensure required host binaries exist before starting the isolated session."""
    required = ["dbus-run-session"]
    if scenario.post_action == "win.share":
        required.append("gdbus")
    missing = [tool for tool in required if shutil.which(tool) is None]
    if missing:
        raise FileNotFoundError(f"missing required executable(s): {', '.join(missing)}")


def _build_parser():
    """Construct the CLI argument parser for `just app::demo`."""
    parser = make_parser(
        RecipeHelp(
            "app",
            "demo",
            "Launch an isolated, fast-starting demo instance for a named scenario.",
            examples=(
                "just app::demo",
                "just app::demo default",
                "just app::demo builtin",
                "just app::demo builtin::share-qr",
                "just app::demo --list",
                "just app::demo builtin --no-build",
                "just app::demo builtin --rebuild",
            ),
            epilog_note=(
                "Each run creates an isolated temp HOME/XDG/runtime directory protected\n"
                "by flock and a private D-Bus session (never touching host dconf or\n"
                "~/.dsh). Closing the window or pressing Ctrl+C terminates child\n"
                "processes and removes the temporary directory."
            ),
        )
    )
    parser.add_argument(
        "scenario",
        nargs="?",
        default="default",
        help="Scenario name (default: default). Use --list to show all scenarios.",
    )
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument(
        "--list",
        action="store_true",
        help="List available demo scenarios and exit without building or launching.",
    )
    mode_group.add_argument(
        "--no-build",
        action="store_true",
        help="Skip building and run the existing zig-out/bin/dsh-adw binary.",
    )
    mode_group.add_argument(
        "--rebuild",
        action="store_true",
        help="Ignore the build stamp and run an incremental `zig build`.",
    )
    return parser


class _Terminated(BaseException):
    """Raised on SIGTERM during setup so finally blocks clean up staging dirs."""


@dataclass(frozen=True)
class _DemoHooks:
    """Optional caller hooks injected by `app.py` for build/runtime steps."""

    announce_runtime_sources: AnnounceFn | None = None
    run_with_heartbeat: RunHeartbeatFn | None = None


def _run_scenario(
    root: Path,
    scenario: Scenario,
    args: object,
    hooks: _DemoHooks,
) -> int:
    """Prepare prerequisites, build/link isolated state, and launch the scenario."""
    host_socket = resolve_host_wayland_socket()
    _check_host_tools(scenario)
    binary = ensure_binary(
        root,
        no_build=bool(getattr(args, "no_build", False)),
        rebuild=bool(getattr(args, "rebuild", False)),
        run_cmd_fn=hooks.run_with_heartbeat,
    )
    runtime_path: Path | None = None
    if scenario.needs_runtime:
        runtime_path = ensure_runtime(
            root,
            announce_fn=hooks.announce_runtime_sources,
            run_cmd_fn=hooks.run_with_heartbeat,
        )
    with DemoRunDir(scenario.name) as run_dir:
        wayland_name = link_wayland_socket(run_dir, host_socket)
        write_keyfile(run_dir, scenario.default_mode)
        if runtime_path is not None:
            link_runtime(run_dir, runtime_path)
        env = build_isolated_env(root, run_dir, wayland_name)
        print(f"app::demo: launching scenario '{scenario.name}'...", flush=True)
        return _launch_demo(binary, run_dir, scenario, env)


def handler(
    argv: list[str],
    *,
    announce_runtime_sources: AnnounceFn | None = None,
    run_with_heartbeat: RunHeartbeatFn | None = None,
) -> int:
    """Parse arguments for `just app::demo` and run the selected isolated scenario."""
    # Internal trampoline spawned by `_launch_demo()` inside `dbus-run-session`.
    if argv and argv[0] == "--_session":
        return _session_main(argv[1:])

    args = _build_parser().parse_args(argv)
    if args.list:
        print(format_scenarios_list())
        return 0

    scenario = SCENARIOS.get(args.scenario)
    if scenario is None:
        print(
            f"app::demo: unknown scenario {args.scenario!r}; "
            "run `just app::demo --list` to see available scenarios.",
            file=sys.stderr,
        )
        return 2

    root = repo_root()
    hooks = _DemoHooks(
        announce_runtime_sources=announce_runtime_sources,
        run_with_heartbeat=run_with_heartbeat,
    )

    def _raise_sigterm(_signum: int, _frame: object) -> None:
        """Convert SIGTERM during setup into `_Terminated` so finally blocks run."""
        raise _Terminated

    prev_sigterm = signal.signal(signal.SIGTERM, _raise_sigterm)
    try:
        return _run_scenario(root, scenario, args, hooks)
    except _Terminated:
        return 143
    except KeyboardInterrupt:
        return 130
    except (FileNotFoundError, RuntimeError, ValueError, PermissionError) as exc:
        print(f"app::demo: {exc}", file=sys.stderr)
        return 1
    finally:
        signal.signal(signal.SIGTERM, prev_sigterm)


if __name__ == "__main__":
    raise SystemExit(handler(sys.argv[1:]))
