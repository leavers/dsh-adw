"""Shared Zig build, built-in dsh runtime cache, and process-reclaim helpers."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from collections.abc import Callable, Mapping
from hashlib import sha256
from pathlib import Path
from tempfile import gettempdir

from .services.user_interrupt import USER_INTERRUPTED_EXIT_CODE, is_user_interrupted

ROOT = Path(__file__).resolve().parents[2]
SESSION = "DSH_ADW_E2E_SESSION"


def app_version() -> str:
    """Read the client version from `build.zig.zon`."""
    source = (ROOT / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.version\s*=\s*"([^"]+)"', source)
    if not match:
        raise ValueError("Could not read the app version from build.zig.zon.")
    return match[1]


def runtime_versions() -> tuple[str, str]:
    """Read the built-in installer pins, which also name the runtime cache."""
    source = (ROOT / "src/connect/builtin_dsh.zig").read_text()
    node = re.search(r'^const node_version = "(v[0-9.]+)";', source, re.MULTILINE)
    dsh = re.search(r'^const dsh_version = "([0-9a-zA-Z.-]+)";', source, re.MULTILINE)
    if not node or not dsh:
        raise ValueError("Could not read the built-in runtime versions.")
    return node[1], dsh[1]


def runtime_ready(runtime: Path, dsh: str) -> bool:
    """Check the completion marker and the files the app will launch.

    The marker carries the dsh version: `install` in src/connect/builtin_dsh.zig
    writes it after npm finishes.
    """
    marker = runtime / ".complete"
    return (
        marker.is_file()
        and marker.read_text() == dsh
        and os.access(runtime / "node/bin/node", os.X_OK)
        and (runtime / "dsh/node_modules/@deepseek-ai/dsh/lib/bin.js").is_file()
    )


def cache_root() -> Path:
    """Keep test caches out of the application's production cache."""
    if override := os.environ.get("DSH_ADW_E2E_CACHE"):
        root = Path(override).expanduser()
        root.mkdir(parents=True, exist_ok=True)
        return root
    root = Path(gettempdir()) / f"dsh-adw-e2e-{os.getuid()}"
    root.mkdir(mode=0o700, exist_ok=True)
    if root.stat().st_uid != os.getuid():
        raise ValueError(f"{root} is not owned by this user.")
    return root


def host_cache_dir() -> Path:
    """Return the per-architecture host cache directory under `cache_root()`."""
    return cache_root() / f"host-{os.uname().machine}"


def host_zig_env(cache: Path | None = None) -> dict[str, str]:
    """Return Zig cache environment variables pointing at the host test cache."""
    target = cache or host_cache_dir()
    worktree = sha256(os.fsencode(ROOT)).hexdigest()[:16]
    zig = target / "zig" / worktree
    zig.mkdir(parents=True, exist_ok=True)
    return {
        "ZIG_LOCAL_CACHE_DIR": str(zig),
        "ZIG_GLOBAL_CACHE_DIR": str(target / "global"),
        "ZIG_LOCAL_PKG_DIR": str(target / "packages"),
    }


def resolve_host_runtime() -> Path:
    """Locate an already prepared host built-in `dsh` runtime directory."""
    node, dsh = runtime_versions()
    if explicit := os.environ.get("E2E_RUNTIME"):
        candidate = Path(explicit)
        if runtime_ready(candidate, dsh):
            return candidate
    runtime = host_cache_dir() / "runtime" / f"{node}-{dsh}"
    if runtime_ready(runtime, dsh):
        return runtime
    raise ValueError(
        f"Host E2E runtime missing at {runtime}; "
        "run `just test::e2e-prepare --sandbox bwrap`."
    )


def run_prefix(name: str) -> str:
    """Name a per-run directory so a later run can reclaim it."""
    return f"{name}.{os.getpid()}."


def alive(pid: int) -> bool:
    """Check whether a launcher process still owns its temporary directories."""
    if pid < 1:
        return True
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def reclaim(root: Path, *names: str) -> None:
    """Remove per-run directories left behind by a killed launcher."""
    for name in names:
        for path in root.glob(f"{name}.*"):
            parts = path.name.split(".")
            if len(parts) < 3 or not parts[1].isdigit() or alive(int(parts[1])):
                continue
            shutil.rmtree(path, ignore_errors=True)


def parent_socket() -> Path:
    """Find the Wayland socket used only by the Devkit viewer."""
    display = os.environ.get("WAYLAND_DISPLAY")
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    socket = Path(display) if display else None
    if socket and not socket.is_absolute():
        socket = Path(runtime) / socket if runtime else None
    if not socket or not socket.is_socket():
        raise ValueError("--show requires an active host Wayland display.")
    return socket


def finish_logs(logs: Path, status: int) -> None:
    """Retain redacted diagnostics only on non-interrupt failures."""
    if status == 0 or is_user_interrupted(status):
        shutil.rmtree(logs, ignore_errors=True)
    else:
        print(f"E2E diagnostics: {logs}", file=sys.stderr)


def run_with_logs(logs: Path, action: Callable[[], int]) -> int:
    """Run `action` and finish `logs`, treating KeyboardInterrupt as user abort."""
    status = 1
    try:
        status = action()
        return status
    except KeyboardInterrupt:
        status = USER_INTERRUPTED_EXIT_CODE
        raise
    finally:
        finish_logs(logs, status)


def _zig_packages_cached() -> bool:
    """Return True when every `build.zig.zon` hash is already cached locally."""
    hashes = re.findall(
        r'\.hash\s*=\s*"([^"]+)"',
        (ROOT / "build.zig.zon").read_text(encoding="utf-8"),
    )
    if not hashes:
        return False
    pkg_dir = Path(os.environ.get("ZIG_LOCAL_PKG_DIR", ROOT / "zig-pkg"))
    global_p = (
        Path(os.environ.get("ZIG_GLOBAL_CACHE_DIR", Path.home() / ".cache/zig")) / "p"
    )
    return all(
        (pkg_dir / h).is_dir()
        or (global_p / h).is_dir()
        or (global_p / f"{h}.tar.gz").is_file()
        for h in hashes
    )


def prepare_runtime(versions: list[str]) -> None:
    """Fetch Zig packages and, on a cache miss, install the pinned runtime."""
    seed = Path(os.environ["HOME"])
    os.environ["XDG_DATA_HOME"] = str(seed)
    if not _zig_packages_cached():
        subprocess.run(["zig", "build", "--fetch=all"], cwd=ROOT, check=True)
    if not versions:
        return
    subprocess.run(["zig", "build", "e2e-runtime"], cwd=ROOT, check=True, timeout=600)
    runtime = seed / "dsh-adw/runtime"
    node = [str(runtime / "node/bin/node")]
    installed = [
        subprocess.check_output([*node, "--version"], text=True).strip(),
        subprocess.check_output(
            [
                *node,
                "-p",
                'require("./dsh/node_modules/@deepseek-ai/dsh/package.json").version',
            ],
            cwd=runtime,
            text=True,
        ).strip(),
    ]
    if installed != versions:
        raise SystemExit(f"Expected runtime {versions}, got {installed}.")


def build_app(prefix: Path, env: Mapping[str, str] | None = None) -> Path:
    """Compile and install `dsh-adw` into `prefix` if not already staged."""
    merged = os.environ if env is None else env
    subprocess.run(
        ["zig", "build", "-De2e=true", "--prefix", str(prefix)],
        cwd=ROOT,
        env=merged,
        check=True,
    )
    return prefix


def prepare_host_runtime(
    runtime: Path, staging_home: Path, env: Mapping[str, str]
) -> None:
    """Prepare Zig packages and the built-in `dsh` runtime on the host."""
    node, dsh = runtime_versions()
    cached = runtime_ready(runtime, dsh)
    subprocess.run(
        [
            sys.executable,
            str(ROOT / "tests/common/session.py"),
            "prepare-host",
            *(() if cached else (node, dsh)),
        ],
        cwd=ROOT,
        env=env,
        check=True,
    )
    if cached:
        return
    staged = staging_home / "dsh-adw/runtime"
    if not runtime_ready(staged, dsh):
        raise ValueError("Host runtime preparation did not finish.")
    runtime.parent.mkdir(exist_ok=True)
    staged.rename(runtime)
