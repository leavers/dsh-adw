"""Run GNOME E2E with the host toolchain and a loopback-only network."""

import os
import shutil
import subprocess
import sys
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp
from typing import override

from . import base
from .base import BaseRuntime


class HostRuntime(BaseRuntime):
    """Run the host toolchain with private state and no inherited credentials."""

    @override
    def run(self, prepare: bool, show: bool, args: tuple[str, ...]) -> int:
        """Prepare host caches or run pytest with Bubblewrap isolation."""
        cache_home = os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache"
        cache = Path(cache_home) / "dsh-adw/e2e" / f"host-{os.uname().machine}"
        base.reclaim(cache, "dsh-e2e", "logs")
        base.reclaim(Path("/tmp"), "dsh-e2e")
        node, dsh = base.runtime_versions()
        runtime = cache / "runtime" / f"{node}-{dsh}"
        worktree = sha256(os.fsencode(base.ROOT)).hexdigest()[:16]
        zig = cache / "zig" / worktree
        zig.mkdir(parents=True, exist_ok=True)
        env = {
            "PATH": os.environ["PATH"],
            "LANG": "C.UTF-8",
            "LANGUAGE": "en",
            "E2E_RUNTIME": str(runtime),
            "ZIG_LOCAL_CACHE_DIR": str(zig),
            "ZIG_GLOBAL_CACHE_DIR": str(cache / "global"),
            "ZIG_LOCAL_PKG_DIR": str(cache / "packages"),
        }
        if not prepare and not base.runtime_ready(runtime, node):
            raise ValueError("Host E2E runtime missing; run just e2e-prepare --host.")
        with TemporaryDirectory(
            prefix=base.run_prefix("dsh-e2e"), dir=cache if prepare else "/tmp"
        ) as path:
            env["HOME"] = path
            if not prepare:
                return self._test(cache, env, show, args)
            cached = base.runtime_ready(runtime, node)
            subprocess.run(
                [
                    sys.executable,
                    "tests/e2e/session.py",
                    "prepare-host",
                    *(() if cached else (node, dsh)),
                ],
                cwd=base.ROOT,
                env=env,
                check=True,
            )
            if not cached:
                staged = Path(path) / "dsh-adw/runtime"
                if not base.runtime_ready(staged, node):
                    raise ValueError("Host runtime preparation did not finish.")
                runtime.parent.mkdir(exist_ok=True)
                staged.rename(runtime)
            return 0

    @staticmethod
    def _test(cache: Path, env: dict[str, str], show: bool, args: tuple[str, ...]):
        """Expose the user's display only to a run that requests Devkit."""
        if not shutil.which("bwrap"):
            raise ValueError("Install Bubblewrap to run E2E tests on the host.")
        viewer = base.parent_socket() if show else None
        state = Path(env["HOME"])
        logs = Path(mkdtemp(prefix=base.run_prefix("logs"), dir=cache))
        runtime = env["E2E_RUNTIME"]
        env.update(E2E_STATE=str(state), E2E_LOGS=str(logs))
        command = [
            "bwrap",
            "--die-with-parent",
            "--unshare-pid",
            "--unshare-net",
            "--ro-bind",
            "/",
            "/",
            "--proc",
            "/proc",
            "--dev",
            "/dev",
            "--tmpfs",
            "/tmp",
            "--tmpfs",
            "/run/user",
            "--tmpfs",
            "/run/dbus",
            "--bind",
            str(state),
            str(state),
            "--bind",
            str(cache),
            str(cache),
            "--ro-bind",
            runtime,
            runtime,
        ]
        if viewer:
            socket = str(state / "viewer-wayland")
            command += ["--ro-bind", str(viewer), socket]
            env["E2E_PARENT_WAYLAND"] = socket

        status = 1
        try:
            with subprocess.Popen(
                [*command, sys.executable, "tests/e2e/session.py", "test", *args],
                cwd=base.ROOT,
                env=env,
            ) as process:
                try:
                    status = process.wait()
                finally:
                    if process.poll() is None:
                        process.kill()
            return status
        finally:
            base.finish_logs(logs, status)
