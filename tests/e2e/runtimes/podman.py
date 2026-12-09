"""Prepare the test image and launch pytest in rootless Podman."""

import os
import shutil
import subprocess
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp
from typing import Any, override

from . import base
from .base import BaseRuntime

DOCKERFILE = Path("tests/e2e/Dockerfile")
CN_MIRROR = Path("ci/cn-mirror.sh")
IMAGE_INPUTS = (DOCKERFILE, Path("pyproject.toml"), Path("uv.lock"), CN_MIRROR)
PODMAN = ("podman", "--remote=false")
PYTHON = "/opt/e2e-venv/bin/python"
LABEL = "dsh-adw-e2e"


def fingerprint(*paths: str | Path):
    """Keep the existing image tags and cache keys across the launcher change."""
    checksums = "".join(
        f"{sha256((base.ROOT / path).read_bytes()).hexdigest()}  {path}\n"
        for path in paths
    )
    return sha256(checksums.encode()).hexdigest()[:16]


def podman(*args: str, **options: Any):
    """Use the local Podman CLI, never the remote service."""
    return subprocess.run([*PODMAN, *args], **options)


def reclaim():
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
        if cid and (not owner.isdigit() or not base.alive(int(owner))):
            podman("rm", "-f", cid, stdout=subprocess.DEVNULL, check=False)


def rootless():
    """Refuse to run the suite in a rootful container."""
    if not shutil.which(PODMAN[0]):
        raise ValueError("Install Podman to run E2E tests.")
    status = podman(
        "info",
        "--format",
        "{{.Host.Security.Rootless}}",
        capture_output=True,
        check=True,
    )
    if status.stdout.strip() != b"true":
        raise ValueError("Run E2E tests with rootless Podman, not sudo.")


class PodmanRuntime(BaseRuntime):
    """Share the Fedora caches and mount only the required repository inputs."""

    def __init__(self):
        rootless()
        self.image = f"localhost/dsh-adw-e2e:{fingerprint(*IMAGE_INPUTS)}"
        cache_home = os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache"
        self.cache = (
            Path(cache_home)
            / "dsh-adw/e2e"
            / f"{os.uname().machine}-{fingerprint(DOCKERFILE)}"
        )
        self.node, self.dsh = base.runtime_versions()
        self.runtime = self.cache / "runtime" / f"{self.node}-{self.dsh}"
        worktree = sha256(os.fsencode(base.ROOT)).hexdigest()[:16]
        self.mounts = []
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
            self.mounts += ["-v", f"{base.ROOT / path}:/repo/{path}:ro"]

    def image_exists(self):
        """Check the local image without pulling anything."""
        return podman("image", "exists", self.image).returncode == 0

    def container(self, state: Path, options: list[str], *command: str):
        """Return the container's exit status, removing it even on interruption."""
        cid = state / "cid"
        try:
            return podman(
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
                str(cid),
                "-e",
                "ZIG_LOCAL_CACHE_DIR=/work/zig",
                "-e",
                "ZIG_LOCAL_PKG_DIR=/packages",
                "-e",
                "ZIG_GLOBAL_CACHE_DIR=/global",
                *self.mounts,
                *options,
                self.image,
                PYTHON,
                "tests/e2e/session.py",
                *command,
            ).returncode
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

    def prepare(self, state: Path):
        """Prepare online, publishing only a complete and version-checked runtime."""
        if not self.image_exists():
            context = state / "context"
            context.mkdir()
            for path in IMAGE_INPUTS:
                # Keep the relative path: the Dockerfile COPYs it by that name.
                target = context / path
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(base.ROOT / path, target)
            podman(
                "build",
                "--layers",
                "--pull=missing",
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
        cached = base.runtime_ready(self.runtime, self.node)
        status = self.container(
            state,
            ["-v", f"{seed}:/seed:rw"],
            "prepare-container",
            *(() if cached else (self.node, self.dsh)),
        )
        if status or cached:
            return status
        staged = seed / "dsh-adw/runtime"
        if not base.runtime_ready(staged, self.node):
            raise ValueError("Runtime preparation did not finish.")
        self.runtime.parent.mkdir(exist_ok=True)
        staged.rename(self.runtime)
        return 0

    def test(self, state: Path, show: bool, args: tuple[str, ...]):
        """Run pytest offline and leave logs only on failure."""
        if not self.image_exists() or not base.runtime_ready(self.runtime, self.node):
            raise ValueError("E2E image or runtime missing; run just e2e-prepare.")
        visible = []
        if show:
            visible = [
                "-v",
                f"{base.parent_socket()}:/run/e2e-parent-wayland:ro",
                "-e",
                "E2E_PARENT_WAYLAND=/run/e2e-parent-wayland",
            ]
        logs = Path(mkdtemp(prefix=base.run_prefix("logs"), dir=self.cache))
        status = 1
        try:
            status = self.container(
                state,
                [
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
                ],
                "test",
                *args,
            )
            return status
        finally:
            base.finish_logs(logs, status)

    @override
    def run(self, prepare: bool, show: bool, args: tuple[str, ...]) -> int:
        """Run one preparation or test request with private temporary state."""
        reclaim()
        base.reclaim(self.cache, "run", "logs")
        with TemporaryDirectory(prefix=base.run_prefix("run"), dir=self.cache) as state:
            if prepare:
                return self.prepare(Path(state))
            return self.test(Path(state), show, args)
