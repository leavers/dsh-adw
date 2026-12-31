"""Isolated, scenario-based local demo launcher for `just app::demo`."""

from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path

from .common.cli import RecipeHelp, make_parser, repo_root

APP_ID = "io.github.leavers.dsh-adw"
APP_WINDOW_PATH = "/io/github/leavers/dsh_adw/window/1"
DEMO_MARKER = ".dsh-adw-demo-v1"
STAMP_REL = Path(".zig-cache/dsh-adw-demo-build.json")

_NODE_VERSION_RE = re.compile(r'^const node_version = "(v[0-9.]+)";', re.MULTILINE)
_DSH_VERSION_RE = re.compile(r'^const dsh_version = "([0-9a-zA-Z.-]+)";', re.MULTILINE)

_STAMP_FILES = ("build.zig", "build.zig.zon")
_STAMP_DIRS = ("src", "po", "data")
_STAMP_SKIP_PARTS = frozenset({".git", "__pycache__"})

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
_REMOVE_ENV_EXACT = frozenset(
    {
        "DBUS_SESSION_BUS_ADDRESS",
        "DESKTOP_STARTUP_ID",
        "DSH_HOME",
        "VIRTUAL_ENV",
        "XDG_ACTIVATION_TOKEN",
    }
)

AnnounceFn = Callable[..., None]
RunHeartbeatFn = Callable[..., int]


@dataclass(frozen=True)
class Scenario:
    """Declarative definition of a `just app::demo` scenario."""

    name: str
    description: str
    default_mode: str
    needs_runtime: bool = False
    post_action: str | None = None


SCENARIOS: dict[str, Scenario] = {
    "default": Scenario(
        name="default",
        description="Open the initialization connection page (default-mode='none').",
        default_mode="none",
        needs_runtime=False,
        post_action=None,
    ),
    "builtin": Scenario(
        name="builtin",
        description="Start directly into the built-in dsh main view.",
        default_mode="builtin-dsh",
        needs_runtime=True,
        post_action=None,
    ),
    "builtin::share-qr": Scenario(
        name="builtin::share-qr",
        description=(
            "Start built-in dsh and open the Share via QR Code dialog "
            "(Sharing switch remains off)."
        ),
        default_mode="builtin-dsh",
        needs_runtime=True,
        post_action="win.share",
    ),
}


def format_scenarios_list() -> str:
    """Format registered scenarios for `just app::demo --list`."""
    width = max(len(name) for name in SCENARIOS)
    lines = [f"{name:<{width}}  {s.description}" for name, s in SCENARIOS.items()]
    return "\n".join(lines)


def runtime_versions(root: Path) -> tuple[str, str]:
    """Read the pinned Node.js and dsh versions from `src/connect/builtin_dsh.zig`."""
    source = (root / "src/connect/builtin_dsh.zig").read_text(encoding="utf-8")
    node = _NODE_VERSION_RE.search(source)
    dsh = _DSH_VERSION_RE.search(source)
    if not node or not dsh:
        raise ValueError("Could not read the built-in runtime versions.")
    return node[1], dsh[1]


def runtime_ready(runtime: Path, dsh: str) -> bool:
    """Return True when a built-in runtime directory is complete and runnable."""
    marker = runtime / ".complete"
    return (
        marker.is_file()
        and marker.read_text(encoding="utf-8") == dsh
        and os.access(runtime / "node/bin/node", os.X_OK)
        and (runtime / "dsh/node_modules/@deepseek-ai/dsh/lib/bin.js").is_file()
    )


def cache_root(env: Mapping[str, str] | None = None) -> Path:
    """Resolve the shared E2E cache root without touching the production cache."""
    source = os.environ if env is None else env
    if override := source.get("DSH_ADW_E2E_CACHE"):
        root = Path(override).expanduser()
        root.mkdir(parents=True, exist_ok=True)
        return root
    root = Path(tempfile.gettempdir()) / f"dsh-adw-e2e-{os.getuid()}"
    root.mkdir(mode=0o700, exist_ok=True)
    if root.stat().st_uid != os.getuid():
        raise ValueError(f"{root} is not owned by this user.")
    return root


def host_cache_dir(env: Mapping[str, str] | None = None) -> Path:
    """Return the per-architecture host cache directory."""
    return cache_root(env) / f"host-{os.uname().machine}"


def host_zig_env(root: Path, cache: Path | None = None) -> dict[str, str]:
    """Return Zig cache env vars matching `tests/common/dsh_runtime.py`."""
    target = cache if cache is not None else host_cache_dir()
    worktree = sha256(os.fsencode(root)).hexdigest()[:16]
    zig_local = target / "zig" / worktree
    zig_local.mkdir(parents=True, exist_ok=True)
    return {
        "ZIG_LOCAL_CACHE_DIR": str(zig_local),
        "ZIG_GLOBAL_CACHE_DIR": str(target / "global"),
        "ZIG_LOCAL_PKG_DIR": str(target / "packages"),
    }


def _hash_file(path: Path) -> str:
    """Return the SHA-256 hex digest of a file's bytes."""
    digest = sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _walk_stamp_dir(root: Path, rel_dir: str) -> list[tuple[str, int, str]]:
    """Collect relative path, size, and SHA-256 entries for files in `rel_dir`."""
    base = root / rel_dir
    if not base.is_dir():
        return []
    found: list[tuple[str, int, str]] = []
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in _STAMP_SKIP_PARTS)
        for name in sorted(filenames):
            if name.endswith(".tmp"):
                continue
            path = Path(dirpath) / name
            if path.is_file():
                rel = path.relative_to(root).as_posix()
                found.append((rel, path.stat().st_size, _hash_file(path)))
    return found


def compute_build_inputs_digest(root: Path) -> str:
    """Compute a deterministic digest of build inputs under `root`."""
    entries: list[tuple[str, int, str]] = []
    for rel in _STAMP_FILES:
        path = root / rel
        if path.is_file():
            entries.append((rel, path.stat().st_size, _hash_file(path)))
    for rel_dir in _STAMP_DIRS:
        entries.extend(_walk_stamp_dir(root, rel_dir))
    entries.sort()
    payload = json.dumps(entries, separators=(",", ":")).encode("utf-8")
    return sha256(payload).hexdigest()


def _stamp_path(root: Path) -> Path:
    """Return the path to the demo build stamp file under `root`."""
    return root / STAMP_REL


def read_stamp(root: Path) -> dict[str, str] | None:
    """Load the saved demo build stamp, or return None when absent/invalid."""
    path = _stamp_path(root)
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError, json.JSONDecodeError:
        return None
    if not isinstance(data, dict):
        return None
    if not isinstance(data.get("inputs"), str) or not isinstance(
        data.get("binary"), str
    ):
        return None
    return {"inputs": data["inputs"], "binary": data["binary"]}


def write_stamp(root: Path, inputs_digest: str, binary_digest: str) -> None:
    """Atomically write the demo build stamp file."""
    path = _stamp_path(root)
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(
        {"inputs": inputs_digest, "binary": binary_digest},
        indent=2,
        sort_keys=True,
    )
    fd, tmp_name = tempfile.mkstemp(
        prefix=".dsh-adw-demo-build.", suffix=".tmp", dir=path.parent
    )
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(payload + "\n")
        os.replace(tmp_name, path)
    except BaseException:
        Path(tmp_name).unlink(missing_ok=True)
        raise


def _run_default(
    cmd: Sequence[str | Path],
    *,
    cwd: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> int:
    """Fallback subprocess runner when no heartbeat runner is injected."""
    merged_env = {**os.environ, **env} if env is not None else None
    return subprocess.run([str(p) for p in cmd], cwd=cwd, env=merged_env).returncode


def ensure_binary(
    root: Path,
    *,
    no_build: bool = False,
    rebuild: bool = False,
    run_cmd_fn: RunHeartbeatFn | None = None,
) -> Path:
    """Ensure `zig-out/bin/dsh-adw` is built, skipping when the stamp matches."""
    binary = root / "zig-out/bin/dsh-adw"
    if no_build:
        if not (binary.is_file() and os.access(binary, os.X_OK)):
            raise FileNotFoundError(
                f"--no-build requested, but binary is missing: {binary}"
            )
        return binary

    inputs_digest = compute_build_inputs_digest(root)
    if not rebuild and binary.is_file() and os.access(binary, os.X_OK):
        stamp = read_stamp(root)
        if stamp is not None and stamp["inputs"] == inputs_digest:
            if _hash_file(binary) == stamp["binary"]:
                print(
                    "app::demo: build up to date (stamp matched), skipping zig build",
                    flush=True,
                )
                return binary

    if shutil.which("zig") is None:
        raise FileNotFoundError("zig is required to build dsh-adw")

    runner = run_cmd_fn or _run_default
    print("app::demo: building dsh-adw (Debug)...", flush=True)
    rc = runner(["zig", "build"], cwd=root, env=host_zig_env(root))
    if rc != 0:
        raise RuntimeError(f"zig build failed with exit code {rc}")
    if not (binary.is_file() and os.access(binary, os.X_OK)):
        raise RuntimeError(f"zig build did not produce {binary}")
    write_stamp(root, inputs_digest, _hash_file(binary))
    return binary


def ensure_runtime(
    root: Path,
    *,
    cache: Path | None = None,
    announce_fn: AnnounceFn | None = None,
    run_cmd_fn: RunHeartbeatFn | None = None,
) -> Path:
    """Return a verified built-in dsh runtime directory, preparing it if missing."""
    node, dsh = runtime_versions(root)
    host_cache = cache if cache is not None else host_cache_dir()
    runtime = host_cache / "runtime" / f"{node}-{dsh}"
    if runtime_ready(runtime, dsh):
        return runtime

    if shutil.which("zig") is None:
        raise FileNotFoundError("zig is required to prepare the built-in dsh runtime")

    if announce_fn is not None:
        announce_fn(show_hint=True)
    else:
        raw = os.environ.get("DSH_ADW_CN_MIRROR")
        print(
            f"app::demo: runtime: DSH_ADW_CN_MIRROR={raw or 'unset'}",
            flush=True,
        )

    runtime.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(
        tempfile.mkdtemp(prefix=f".staging-{node}-{dsh}-", dir=runtime.parent)
    )
    env = host_zig_env(root, host_cache)
    env["XDG_DATA_HOME"] = str(staging)
    runner = run_cmd_fn or _run_default
    started = time.monotonic()
    print(f"app::demo: preparing built-in dsh runtime at {runtime}...", flush=True)
    try:
        rc = runner(["zig", "build", "e2e-runtime"], cwd=root, env=env)
        if rc != 0:
            raise RuntimeError(f"zig build e2e-runtime failed with exit code {rc}")
        staged_runtime = staging / "dsh-adw" / "runtime"
        if not runtime_ready(staged_runtime, dsh):
            raise RuntimeError(
                f"Prepared runtime at {staged_runtime} is incomplete for dsh {dsh}"
            )
        if runtime.exists():
            shutil.rmtree(runtime, ignore_errors=True)
        staged_runtime.rename(runtime)
        elapsed = time.monotonic() - started
        print(
            f"app::demo: runtime ready at {runtime} ({elapsed:.1f}s)",
            flush=True,
        )
        return runtime
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def demo_base_dir(tmp_root: Path | None = None) -> Path:
    """Return `$TMPDIR/dsh-adw-demo-<UID>`, creating it with mode 0700."""
    root = tmp_root if tmp_root is not None else Path(tempfile.gettempdir())
    base = root / f"dsh-adw-demo-{os.getuid()}"
    base.mkdir(mode=0o700, exist_ok=True)
    if base.stat().st_uid != os.getuid():
        raise PermissionError(f"{base} is not owned by uid {os.getuid()}")
    os.chmod(base, 0o700)
    return base


def _reclaim_stale_runs(base: Path) -> None:
    """Remove `run-*` directories whose `.dsh-adw-demo-v1` lock is unheld."""
    for entry in base.iterdir():
        if (
            not entry.is_dir()
            or entry.is_symlink()
            or not entry.name.startswith("run-")
        ):
            continue
        marker = entry / DEMO_MARKER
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
            return run_dir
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
        if key in _REMOVE_ENV_EXACT:
            continue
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


def _find_builtin_dsh_pid(run_dir: Path) -> int | None:
    """Find a built-in `dsh web` node process belonging to this demo `run_dir`."""
    expected_home = f"DSH_HOME={run_dir / 'data' / 'dsh-adw' / 'dsh-home'}".encode()
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            cmdline = (entry / "cmdline").read_bytes()
        except OSError:
            continue
        if b"node" not in cmdline or b"dsh" not in cmdline:
            continue
        try:
            environ = (entry / "environ").read_bytes().split(b"\0")
        except OSError:
            continue
        if expected_home in environ:
            return int(entry.name)
    return None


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
            probe = subprocess.run(
                gdbus_describe_share_cmd(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            action_ready = probe.returncode == 0
        if action_ready and not listener_ready:
            node_pid = _find_builtin_dsh_pid(run_dir)
            if node_pid is not None and _pid_has_listening_tcp(node_pid):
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

    result = subprocess.run(
        gdbus_activate_share_cmd(),
        capture_output=True,
        text=True,
        check=False,
    )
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


def _session_main(argv: list[str]) -> int:
    """Run `dsh-adw` inside the private D-Bus session and trigger optional post-action."""
    if len(argv) < 3:
        print("app::demo: invalid internal session invocation", file=sys.stderr)
        return 2
    binary, run_dir_str, post_action = argv[0], argv[1], argv[2]
    run_dir = Path(run_dir_str)
    proc = subprocess.Popen([binary])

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

    return proc.wait()


def _wait_process_group_exit(
    proc: subprocess.Popen[bytes],
    pgid: int,
    timeout: float,
) -> bool:
    """Poll until `proc` is reaped and no process remains in `pgid`."""
    deadline = time.monotonic() + timeout
    while True:
        proc.poll()
        try:
            os.killpg(pgid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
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
    """Terminate all members of a process group started with `start_new_session=True`.

    The group leader (`dbus-run-session`) can exit before grandchildren such as
    `node` (`dsh web`) finish shutting down, so we keep signalling and polling
    the group ID even after `proc.poll()` is non-None.
    """
    pgid = proc.pid
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError, PermissionError:
        proc.poll()
        return
    if _wait_process_group_exit(proc, pgid, term_timeout):
        return
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError, PermissionError:
        proc.poll()
        return
    _wait_process_group_exit(proc, pgid, kill_timeout)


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
    proc = subprocess.Popen(
        cmd,
        cwd=repo_root(),
        env=inner_env,
        start_new_session=True,
    )

    def _on_signal(signum: int, _frame: object) -> None:
        """Forward signals to the private session process group."""
        if proc.poll() is None:
            try:
                os.killpg(os.getpgid(proc.pid), signum)
            except OSError:
                pass

    prev_sigint = signal.signal(signal.SIGINT, _on_signal)
    prev_sigterm = signal.signal(signal.SIGTERM, _on_signal)
    try:
        return proc.wait()
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        signal.signal(signal.SIGTERM, prev_sigterm)
        _terminate_process_group(proc)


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
    parser.add_argument(
        "--list",
        action="store_true",
        help="List available demo scenarios and exit without building or launching.",
    )
    build_group = parser.add_mutually_exclusive_group()
    build_group.add_argument(
        "--no-build",
        action="store_true",
        help="Skip building and run the existing zig-out/bin/dsh-adw binary.",
    )
    build_group.add_argument(
        "--rebuild",
        action="store_true",
        help="Ignore the build stamp and run an incremental `zig build`.",
    )
    return parser


def handler(
    argv: list[str],
    *,
    announce_runtime_sources: AnnounceFn | None = None,
    run_with_heartbeat: RunHeartbeatFn | None = None,
) -> int:
    """Parse arguments for `just app::demo` and run the selected isolated scenario."""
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
    try:
        host_socket = resolve_host_wayland_socket()
        _check_host_tools(scenario)
        binary = ensure_binary(
            root,
            no_build=args.no_build,
            rebuild=args.rebuild,
            run_cmd_fn=run_with_heartbeat,
        )
        runtime_path: Path | None = None
        if scenario.needs_runtime:
            runtime_path = ensure_runtime(
                root,
                announce_fn=announce_runtime_sources,
                run_cmd_fn=run_with_heartbeat,
            )
    except (FileNotFoundError, RuntimeError, ValueError, PermissionError) as exc:
        print(f"app::demo: {exc}", file=sys.stderr)
        return 1

    with DemoRunDir(scenario.name) as run_dir:
        wayland_name = link_wayland_socket(run_dir, host_socket)
        write_keyfile(run_dir, scenario.default_mode)
        if runtime_path is not None:
            link_runtime(run_dir, runtime_path)
        env = build_isolated_env(root, run_dir, wayland_name)
        print(f"app::demo: launching scenario '{scenario.name}'...", flush=True)
        return _launch_demo(binary, run_dir, scenario, env)


if __name__ == "__main__":
    raise SystemExit(handler(sys.argv[1:]))
