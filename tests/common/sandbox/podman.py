"""Rootless Podman Fedora 44 container sandbox (`--sandbox=podman`)."""

from __future__ import annotations

import os
import shutil
import subprocess
from collections.abc import Mapping
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp
from typing import Any, override

from common import dsh_runtime

from .base import BaseSandbox, RunOptions, github_env

DOCKERFILE = Path("tests/common/sandbox/Dockerfile")
CN_MIRROR = Path("scripts/ci/cn-mirror.sh")
IMAGE_INPUTS = (DOCKERFILE, Path("pyproject.toml"), Path("uv.lock"), CN_MIRROR)
PODMAN = ("podman", "--remote=false")
PYTHON = "/opt/e2e-venv/bin/python"
LABEL = "dsh-adw-e2e"


def fingerprint(*paths: str | Path) -> str:
    """Compute a stable short hash across the container build inputs."""
    checksums = "".join(
        f"{sha256((dsh_runtime.ROOT / path).read_bytes()).hexdigest()}  {path}\n"
        for path in paths
    )
    return sha256(checksums.encode()).hexdigest()[:16]


def podman(*args: str, **options: Any) -> subprocess.CompletedProcess[Any]:
    """Use the local Podman CLI, never the remote service."""
    return subprocess.run([*PODMAN, *args], **options)


def _env_args(values: Mapping[str, str] | None) -> list[str]:
    """Turn an environment mapping into Podman `-e` arguments."""
    return [
        arg for key, value in (values or {}).items() for arg in ("-e", f"{key}={value}")
    ]


def reclaim() -> None:
    """Stop containers left running by a killed launcher."""
    listing = podman(
        "ps",
        "-a",
        "--filter",
        f"label={LABEL}",
        "--format",
        f'{{{{.ID}}}} {{{{.Label "{LABEL}"}}}}',
        capture_output=True,
        check=True,
        text=True,
    )
    for line in listing.stdout.splitlines():
        cid, _, owner = line.partition(" ")
        if cid and (not owner.isdigit() or not dsh_runtime.alive(int(owner))):
            podman("rm", "-f", cid, stdout=subprocess.DEVNULL, check=False)


def rootless() -> None:
    """Refuse to run the suite in a rootful container."""
    if not shutil.which(PODMAN[0]):
        raise ValueError("Install Podman to run tests with --sandbox=podman.")
    status = podman(
        "info",
        "--format",
        "{{.Host.Security.Rootless}}",
        capture_output=True,
        check=True,
    )
    if status.stdout.strip() != b"true":
        raise ValueError("Run E2E tests with rootless Podman, not sudo.")


class PodmanSandbox(BaseSandbox):
    """Share the Fedora caches and mount only the required repository inputs."""

    name = "podman"

    def __init__(self) -> None:
        rootless()
        self.image = f"localhost/dsh-adw-e2e:{fingerprint(*IMAGE_INPUTS)}"
        cache_dir = f"{os.uname().machine}-{fingerprint(DOCKERFILE)}"
        self.cache = dsh_runtime.cache_root() / cache_dir
        self.node, self.dsh = dsh_runtime.runtime_versions()
        self.runtime = self.cache / "runtime" / f"{self.node}-{self.dsh}"
        worktree = sha256(os.fsencode(dsh_runtime.ROOT)).hexdigest()[:16]
        self.mounts: list[str] = []
        for name, target in (
            (f"zig/{worktree}", "/work"),
            ("packages", "/packages"),
            ("global", "/global"),
        ):
            path = self.cache / name
            path.mkdir(parents=True, exist_ok=True)
            self.mounts += ["-v", f"{path}:{target}:rw"]
        for path in (
            "build.zig",
            "build.zig.zon",
            "data",
            "po",
            "src",
            "tests",
            "pyproject.toml",
        ):
            self.mounts += ["-v", f"{dsh_runtime.ROOT / path}:/repo/{path}:ro"]

    def image_exists(self) -> bool:
        """Check the local image without pulling anything."""
        return podman("image", "exists", self.image).returncode == 0

    def _container_args(
        self, state: Path, options: list[str], command: tuple[str, ...]
    ) -> list[str]:
        """Build Podman run arguments for one repository container command."""
        return [
            "run",
            "--rm",
            "--pull=never",
            "--userns=keep-id",
            "--http-proxy=false",
            "--label",
            f"{LABEL}={os.getpid()}",
            "--workdir",
            "/repo",
            "--cidfile",
            str(state / "cid"),
            "-e",
            "ZIG_LOCAL_CACHE_DIR=/work/zig",
            "-e",
            "ZIG_LOCAL_PKG_DIR=/packages",
            "-e",
            "ZIG_GLOBAL_CACHE_DIR=/global",
            *_env_args(github_env()),
            *self.mounts,
            *options,
            self.image,
            PYTHON,
            "tests/common/session.py",
            *command,
        ]

    def container(self, state: Path, options: list[str], *command: str) -> int:
        """Return the container's exit status, removing it even on interruption."""
        cid = state / "cid"
        try:
            return podman(*self._container_args(state, options, command)).returncode
        finally:
            if cid.is_file():
                podman(
                    "rm",
                    "-f",
                    "--ignore",
                    cid.read_text().strip(),
                    stdout=subprocess.DEVNULL,
                    check=True,
                )

    def prepare(self, state: Path) -> int:
        """Prepare online, publishing only a complete and version-checked runtime."""
        if not self.image_exists():
            context = state / "context"
            context.mkdir()
            for path in IMAGE_INPUTS:
                target = context / path
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(dsh_runtime.ROOT / path, target)
            podman(
                "build",
                "--layers",
                "--pull=missing",
                "-f",
                str(context / DOCKERFILE),
                *(
                    ("--build-arg", f"CN_MIRROR={os.environ['DSH_ADW_CN_MIRROR']}")
                    if os.environ.get("DSH_ADW_CN_MIRROR")
                    else ()
                ),
                "--tag",
                self.image,
                str(context),
                check=True,
            )
        seed = state / "seed"
        seed.mkdir()
        cached = dsh_runtime.runtime_ready(self.runtime, self.dsh)
        status = self.container(
            state,
            ["-v", f"{seed}:/seed:rw"],
            "prepare-container",
            *(() if cached else (self.node, self.dsh)),
        )
        if status or cached:
            return status
        staged = seed / "dsh-adw/runtime"
        if not dsh_runtime.runtime_ready(staged, self.dsh):
            raise ValueError("Runtime preparation did not finish.")
        self.runtime.parent.mkdir(exist_ok=True)
        staged.rename(self.runtime)
        return 0

    def _test_args(self, logs: Path, options: RunOptions) -> list[str]:
        """Build container options for an offline pytest invocation."""
        visible: list[str] = []
        if options.show:
            visible = [
                "-v",
                f"{dsh_runtime.parent_socket()}:/run/e2e-parent-wayland:ro",
                "-e",
                "E2E_PARENT_WAYLAND=/run/e2e-parent-wayland",
            ]
        return [
            *visible,
            "--network=none",
            "-v",
            f"{self.runtime}:/fixture/runtime:ro",
            "-v",
            f"{logs}:/logs:rw",
            "-e",
            "LANG=en_US.UTF-8",
            "-e",
            "E2E_RUNTIME=/fixture/runtime",
            "-e",
            "E2E_LOGS=/logs",
            *_env_args(options.extra_env),
            *(["-i"] if options.interactive else []),
        ]

    def test(self, state: Path, options: RunOptions) -> int:
        """Run pytest offline and leave logs only on failure."""
        if not self.image_exists() or not dsh_runtime.runtime_ready(
            self.runtime, self.dsh
        ):
            raise ValueError(
                "E2E image or runtime missing; run just test::e2e-prepare."
            )
        logs = Path(mkdtemp(prefix=dsh_runtime.run_prefix("logs"), dir=self.cache))
        status = 1
        try:
            status = self.container(
                state, self._test_args(logs, options), "test", *options.args
            )
            return status
        finally:
            dsh_runtime.finish_logs(logs, status)

    @override
    def run(self, options: RunOptions) -> int:
        """Run one preparation or test request with private temporary state."""
        reclaim()
        dsh_runtime.reclaim(self.cache, "run", "logs")
        with TemporaryDirectory(
            prefix=dsh_runtime.run_prefix("run"), dir=self.cache
        ) as state:
            if options.prepare:
                return self.prepare(Path(state))
            return self.test(Path(state), options)
