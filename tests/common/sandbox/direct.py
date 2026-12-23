"""Direct host execution sandbox (`--sandbox=direct`, used in PR CI)."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory, gettempdir, mkdtemp
from typing import override

from common import dsh_runtime
from common.target import FLATPAK_INSTALL_ENV, flatpak_install_dir

from .base import BaseSandbox, RunOptions, github_env


def _find_runtime(cache: Path, node: str, dsh: str) -> Path | None:
    """Locate an already prepared built-in `dsh` runtime if present."""
    for candidate in (
        Path(os.environ["E2E_RUNTIME"]) if os.environ.get("E2E_RUNTIME") else None,
        cache / "runtime" / f"{node}-{dsh}",
        Path.home() / ".cache/dsh-adw/runtime" / f"{node}-{dsh}",
    ):
        if candidate is not None and dsh_runtime.runtime_ready(candidate, dsh):
            return candidate
    return None


class DirectSandbox(BaseSandbox):
    """Run tests directly on the runner/host without nested user namespaces."""

    name = "direct"

    @override
    def run(self, options: RunOptions) -> int:
        """Prepare caches or launch `common/session.py` in a temporary XDG root."""
        cache = dsh_runtime.host_cache_dir()
        dsh_runtime.reclaim(cache, "dsh-direct", "logs")
        dsh_runtime.reclaim(Path(gettempdir()), "dsh-direct")
        node, dsh = dsh_runtime.runtime_versions()
        runtime = cache / "runtime" / f"{node}-{dsh}"
        env = {
            "PATH": os.environ["PATH"],
            "PYTHONUSERBASE": os.environ.get(
                "PYTHONUSERBASE", str(Path.home() / ".local")
            ),
            "XDG_DATA_DIRS": os.environ.get(
                "XDG_DATA_DIRS", "/usr/local/share:/usr/share"
            ),
            "LANG": "C.UTF-8",
            "LANGUAGE": "en",
            "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1",
            **dsh_runtime.host_zig_env(cache),
            **(options.extra_env or {}),
            **github_env(),
        }
        target = os.environ.get("DSH_ADW_TARGET", "").strip()
        if target in ("", "prefix") and (
            existing_prefix := os.environ.get("E2E_PREFIX")
        ):
            env["E2E_PREFIX"] = existing_prefix
        if target == "flatpak":
            flatpak_dir = flatpak_install_dir()
            env[FLATPAK_INSTALL_ENV] = str(flatpak_dir)
            env["FLATPAK_USER_DIR"] = str(flatpak_dir)
        for key in (
            "DSH_ADW_TARGET",
            "DSH_ADW_ARCHIVE_DIR",
            "DSH_ADW_ARCHIVE_VERSION",
            "ZIG_LOCAL_CACHE_DIR",
            "ZIG_GLOBAL_CACHE_DIR",
            "ZIG_LOCAL_PKG_DIR",
        ):
            if key in os.environ:
                env[key] = os.environ[key]
        if raw_cache := os.environ.get("DSH_ADW_E2E_CACHE"):
            env["DSH_ADW_E2E_CACHE"] = str(Path(raw_cache).expanduser())

        session_py = str(dsh_runtime.ROOT / "tests/common/session.py")
        with TemporaryDirectory(
            prefix=dsh_runtime.run_prefix("dsh-direct"),
            dir=cache if options.prepare else gettempdir(),
        ) as path:
            env["HOME"] = path
            if options.prepare:
                dsh_runtime.prepare_host_runtime(runtime, Path(path), env)
                return 0

            found = _find_runtime(cache, node, dsh)
            if found is not None:
                env["E2E_RUNTIME"] = str(found)
            logs = Path(mkdtemp(prefix=dsh_runtime.run_prefix("logs"), dir=cache))
            env.update(E2E_STATE=path, E2E_LOGS=str(logs))
            if options.show:
                env["E2E_PARENT_WAYLAND"] = str(dsh_runtime.parent_socket())
            status = 1
            try:
                proc = subprocess.run(
                    [sys.executable, session_py, "test", *options.args],
                    cwd=dsh_runtime.ROOT,
                    env=env,
                    check=False,
                )
                status = proc.returncode
                return status
            finally:
                dsh_runtime.finish_logs(logs, status)
