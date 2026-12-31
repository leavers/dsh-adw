"""Build-stamp and shared built-in runtime cache helpers for `just app::demo`."""

from __future__ import annotations

import fcntl
import json
import os
import re
import shutil
import stat
import subprocess
import tempfile
import time
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path
from typing import Protocol

STAMP_REL = Path(".zig-cache/dsh-adw-demo-build.json")
BUILD_LOCK_REL = Path(".zig-cache/dsh-adw-demo-build.lock")
SCHEMAS_REL = Path("zig-out/share/glib-2.0/schemas/gschemas.compiled")

_NODE_VERSION_RE = re.compile(r'^const node_version = "(v[0-9.]+)";', re.MULTILINE)
_DSH_VERSION_RE = re.compile(r'^const dsh_version = "([0-9a-zA-Z.-]+)";', re.MULTILINE)

_STAMP_FILES = ("build.zig", "build.zig.zon")
_STAMP_DIRS = ("src", "po", "data")
_STAMP_SKIP_PARTS = frozenset({".git", "__pycache__"})


class AnnounceFn(Protocol):
    """Callback that prints runtime download sources and mirror state."""

    def __call__(self, *, show_hint: bool = True) -> None: ...


class RunHeartbeatFn(Protocol):
    """Callback that runs a long command while printing periodic heartbeats."""

    def __call__(
        self,
        cmd: Sequence[str | Path],
        *,
        cwd: Path | None = None,
        env: Mapping[str, str] | None = None,
    ) -> int: ...


def ensure_private_dir(path: Path, mode: int = 0o700) -> Path:
    """Create or validate `path` as a real directory owned by the current user."""
    try:
        os.mkdir(path, mode)
    except FileExistsError:
        pass
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode):
        raise PermissionError(f"Refusing symlink directory: {path}")
    if not stat.S_ISDIR(st.st_mode):
        raise PermissionError(f"Expected directory at {path}")
    if st.st_uid != os.getuid():
        raise PermissionError(f"{path} is not owned by uid {os.getuid()}")
    os.chmod(path, mode)
    return path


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
    try:
        marker_text = marker.read_text(encoding="utf-8")
    except OSError, UnicodeDecodeError:
        return False
    return (
        marker.is_file()
        and marker_text == dsh
        and os.access(runtime / "node/bin/node", os.X_OK)
        and (runtime / "dsh/node_modules/@deepseek-ai/dsh/lib/bin.js").is_file()
    )


def cache_root(env: Mapping[str, str] | None = None) -> Path:
    """Resolve the shared E2E cache root without touching the production cache."""
    source = os.environ if env is None else env
    if override := source.get("DSH_ADW_E2E_CACHE"):
        root = Path(override).expanduser().resolve()
        root.mkdir(parents=True, exist_ok=True)
        return root
    root = Path(tempfile.gettempdir()).resolve() / f"dsh-adw-e2e-{os.getuid()}"
    return ensure_private_dir(root, mode=0o700)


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


def hash_file(path: Path) -> str:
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
                found.append((rel, path.stat().st_size, hash_file(path)))
    return found


def compute_build_inputs_digest(root: Path) -> str:
    """Compute a deterministic digest of build inputs under `root`."""
    entries: list[tuple[str, int, str]] = []
    for rel in _STAMP_FILES:
        path = root / rel
        if path.is_file():
            entries.append((rel, path.stat().st_size, hash_file(path)))
    for rel_dir in _STAMP_DIRS:
        entries.extend(_walk_stamp_dir(root, rel_dir))
    entries.sort()
    payload = json.dumps(entries, separators=(",", ":")).encode("utf-8")
    return sha256(payload).hexdigest()


def read_stamp(root: Path) -> dict[str, str] | None:
    """Load the saved demo build stamp, or return None when absent/invalid."""
    path = root / STAMP_REL
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError, json.JSONDecodeError:
        return None
    if not isinstance(data, dict):
        return None
    inputs = data.get("inputs")
    binary = data.get("binary")
    schemas = data.get("schemas")
    if (
        not isinstance(inputs, str)
        or not isinstance(binary, str)
        or not isinstance(schemas, str)
    ):
        return None
    return {"inputs": inputs, "binary": binary, "schemas": schemas}


def write_stamp(
    root: Path, inputs_digest: str, binary_digest: str, schemas_digest: str
) -> None:
    """Atomically write the demo build stamp file."""
    path = root / STAMP_REL
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(
        {
            "inputs": inputs_digest,
            "binary": binary_digest,
            "schemas": schemas_digest,
        },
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


def _stamp_matches(root: Path, binary: Path, schemas: Path, inputs_digest: str) -> bool:
    """Return True when the saved stamp matches current inputs, binary, and schema."""
    if not (binary.is_file() and os.access(binary, os.X_OK) and schemas.is_file()):
        return False
    stamp = read_stamp(root)
    if stamp is None or stamp["inputs"] != inputs_digest:
        return False
    return (
        hash_file(binary) == stamp["binary"] and hash_file(schemas) == stamp["schemas"]
    )


def _build_binary_locked(
    root: Path,
    *,
    rebuild: bool,
    run_cmd_fn: RunHeartbeatFn | None,
) -> Path:
    """Check the stamp under the build lock and run `zig build` if stale."""
    binary = root / "zig-out/bin/dsh-adw"
    schemas = root / SCHEMAS_REL
    inputs_digest = compute_build_inputs_digest(root)
    if not rebuild and _stamp_matches(root, binary, schemas, inputs_digest):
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
    if not schemas.is_file():
        raise RuntimeError(f"zig build did not produce {schemas}")
    write_stamp(root, inputs_digest, hash_file(binary), hash_file(schemas))
    return binary


def ensure_binary(
    root: Path,
    *,
    no_build: bool = False,
    rebuild: bool = False,
    run_cmd_fn: RunHeartbeatFn | None = None,
) -> Path:
    """Ensure `zig-out/bin/dsh-adw` is built, skipping when the stamp matches."""
    binary = root / "zig-out/bin/dsh-adw"
    schemas = root / SCHEMAS_REL
    if no_build:
        if not (binary.is_file() and os.access(binary, os.X_OK)):
            raise FileNotFoundError(
                f"--no-build requested, but binary is missing: {binary}"
            )
        if not schemas.is_file():
            raise FileNotFoundError(
                f"--no-build requested, but compiled schema is missing: {schemas}"
            )
        return binary

    lock_path = root / BUILD_LOCK_REL
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        return _build_binary_locked(root, rebuild=rebuild, run_cmd_fn=run_cmd_fn)
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)


def _announce_runtime_sources(announce_fn: AnnounceFn | None) -> None:
    """Announce runtime download sources and mirror configuration."""
    if announce_fn is not None:
        announce_fn(show_hint=True)
        return
    raw = os.environ.get("DSH_ADW_CN_MIRROR")
    print(f"app::demo: runtime: DSH_ADW_CN_MIRROR={raw or 'unset'}", flush=True)


def _replace_runtime_dir(staged: Path, runtime: Path) -> None:
    """Replace an incomplete `runtime` path with the verified `staged` directory."""
    if runtime.is_symlink() or (runtime.exists() and not runtime.is_dir()):
        runtime.unlink()
    elif runtime.exists():
        shutil.rmtree(runtime)
    staged.rename(runtime)


@dataclass(frozen=True)
class _RuntimeTarget:
    """Resolved paths and pinned version for one built-in runtime install."""

    root: Path
    host_cache: Path
    runtime: Path
    dsh: str


def _prepare_runtime_locked(
    target: _RuntimeTarget,
    *,
    announce_fn: AnnounceFn | None,
    run_cmd_fn: RunHeartbeatFn | None,
) -> Path:
    """Build the runtime into a staging dir and swap it into `target.runtime`."""
    if shutil.which("zig") is None:
        raise FileNotFoundError("zig is required to prepare the built-in dsh runtime")
    _announce_runtime_sources(announce_fn)
    staging = Path(
        tempfile.mkdtemp(
            prefix=f".staging-{target.runtime.name}-", dir=target.runtime.parent
        )
    )
    env = host_zig_env(target.root, target.host_cache)
    env["XDG_DATA_HOME"] = str(staging)
    runner = run_cmd_fn or _run_default
    started = time.monotonic()
    print(
        f"app::demo: preparing built-in dsh runtime at {target.runtime}...",
        flush=True,
    )
    try:
        rc = runner(["zig", "build", "e2e-runtime"], cwd=target.root, env=env)
        if rc != 0:
            raise RuntimeError(f"zig build e2e-runtime failed with exit code {rc}")
        staged_runtime = staging / "dsh-adw" / "runtime"
        if not runtime_ready(staged_runtime, target.dsh):
            raise RuntimeError(
                f"Prepared runtime at {staged_runtime} is incomplete for dsh {target.dsh}"
            )
        _replace_runtime_dir(staged_runtime, target.runtime)
        elapsed = time.monotonic() - started
        print(
            f"app::demo: runtime ready at {target.runtime} ({elapsed:.1f}s)",
            flush=True,
        )
        return target.runtime
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def ensure_runtime(
    root: Path,
    *,
    cache: Path | None = None,
    announce_fn: AnnounceFn | None = None,
    run_cmd_fn: RunHeartbeatFn | None = None,
) -> Path:
    """Return a verified built-in dsh runtime directory, preparing it under a lock."""
    node, dsh = runtime_versions(root)
    host_cache = cache if cache is not None else host_cache_dir()
    runtime = host_cache / "runtime" / f"{node}-{dsh}"
    if runtime_ready(runtime, dsh):
        return runtime

    runtime.parent.mkdir(parents=True, exist_ok=True)
    lock_fd = os.open(runtime.parent / ".lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        if runtime_ready(runtime, dsh):
            return runtime
        return _prepare_runtime_locked(
            _RuntimeTarget(root, host_cache, runtime, dsh),
            announce_fn=announce_fn,
            run_cmd_fn=run_cmd_fn,
        )
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)
