"""Bubblewrap host isolation sandbox (`--sandbox=bwrap`, replaces `--host`)."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory, gettempdir, mkdtemp
from typing import override

from common import dsh_runtime

from .base import BaseSandbox, RunOptions, github_env


class BwrapSandbox(BaseSandbox):
    """Run the host toolchain inside Bubblewrap with loopback-only networking."""

    name = "bwrap"

    def __init__(self) -> None:
        self.cache = dsh_runtime.host_cache_dir()

    @override
    def run(self, options: RunOptions) -> int:
        """Prepare host caches or run pytest inside `bwrap`."""
        dsh_runtime.reclaim(self.cache, "dsh-e2e", "logs")
        dsh_runtime.reclaim(Path(gettempdir()), "dsh-e2e")
        node, dsh = dsh_runtime.runtime_versions()
        runtime = self.cache / "runtime" / f"{node}-{dsh}"
        env = {
            "PATH": os.environ["PATH"],
            "LANG": "C.UTF-8",
            "LANGUAGE": "en",
            **dsh_runtime.host_zig_env(self.cache),
            **(options.extra_env or {}),
            **github_env(),
        }
        ready_runtime = runtime if dsh_runtime.runtime_ready(runtime, dsh) else None
        if ready_runtime is not None:
            env["E2E_RUNTIME"] = str(ready_runtime)
        with TemporaryDirectory(
            prefix=dsh_runtime.run_prefix("dsh-e2e"),
            dir=self.cache if options.prepare else gettempdir(),
        ) as path:
            env["HOME"] = path
            if options.prepare:
                dsh_runtime.prepare_host_runtime(runtime, Path(path), env)
                return 0
            if options.show:
                env["E2E_PARENT_WAYLAND"] = str(dsh_runtime.parent_socket())
            return self._test(ready_runtime, env, options.args)

    def _test(
        self,
        runtime: Path | None,
        env: dict[str, str],
        args: tuple[str, ...],
    ) -> int:
        """Launch `common/session.py test` inside an isolated Bubblewrap sandbox."""
        if not shutil.which("bwrap"):
            raise ValueError("Install Bubblewrap to run tests with --sandbox=bwrap.")
        viewer = env.get("E2E_PARENT_WAYLAND")
        state = Path(env["HOME"])
        logs = Path(mkdtemp(prefix=dsh_runtime.run_prefix("logs"), dir=self.cache))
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
            str(self.cache),
            str(self.cache),
        ]
        if runtime is not None:
            command += ["--ro-bind", str(runtime), str(runtime)]
        if viewer:
            socket = str(state / "viewer-wayland")
            command += ["--ro-bind", viewer, socket]
            env["E2E_PARENT_WAYLAND"] = socket

        status = 1
        try:
            with subprocess.Popen(
                [
                    *command,
                    sys.executable,
                    str(dsh_runtime.ROOT / "tests/common/session.py"),
                    "test",
                    *args,
                ],
                cwd=dsh_runtime.ROOT,
                env=env,
            ) as process:
                try:
                    status = process.wait()
                finally:
                    if process.poll() is None:
                        process.kill()
            return status
        finally:
            dsh_runtime.finish_logs(logs, status)
