"""Prepare the test image and launch pytest in rootless Podman."""

import os
import re
import shutil
import subprocess
import sys
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory, mkdtemp

ROOT = Path(__file__).resolve().parents[2]
DOCKERFILE = Path("tests/e2e/Dockerfile")
IMAGE_INPUTS = (DOCKERFILE, Path("pyproject.toml"), Path("uv.lock"))
PODMAN = ("podman", "--remote=false")
CONTAINER = "DSH_ADW_E2E_CONTAINER"
PYTHON = "/opt/e2e-venv/bin/python"


def fingerprint(*paths):
    """Keep the existing image tags and cache keys across the launcher change."""
    checksums = "".join(
        f"{sha256((ROOT / path).read_bytes()).hexdigest()}  {path}\n" for path in paths
    )
    return sha256(checksums.encode()).hexdigest()[:16]


def runtime_versions():
    """Read the built-in installer pins, which also name the runtime cache."""
    source = (ROOT / "src/connect/builtin_dsh.zig").read_text()
    node = re.search(r'^const node_version = "(v[0-9.]+)";', source, re.MULTILINE)
    dsh = re.search(r'^const dsh_version = "([0-9a-zA-Z.-]+)";', source, re.MULTILINE)
    if not node or not dsh:
        raise ValueError("Could not read the built-in runtime versions.")
    return node[1], dsh[1]


def runtime_ready(runtime, node):
    """Check the completion marker and the files the app will launch."""
    marker = runtime / ".complete"
    return (
        marker.is_file()
        and marker.read_text() == node
        and os.access(runtime / "node/bin/node", os.X_OK)
        and (runtime / "dsh/node_modules/@deepseek-ai/dsh/lib/bin.js").is_file()
    )


def podman(*args, **options):
    """Use the local Podman CLI, never the remote service."""
    return subprocess.run([*PODMAN, *args], **options)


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


def visible_options():
    """Mount only the parent Wayland socket, for the Devkit viewer."""
    display = os.environ.get("WAYLAND_DISPLAY")
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    socket = Path(display) if display else None
    if socket and not socket.is_absolute():
        socket = Path(runtime) / socket if runtime else None
    if not socket or not socket.is_socket():
        raise ValueError("--show requires an active host Wayland display.")
    return ["-v", f"{socket}:/run/e2e-parent-wayland:ro", "-e", "E2E_SHOW=1"]


class Launcher:
    """Share the Fedora caches and mount only the required repository inputs."""

    def __init__(self):
        self.image = f"localhost/dsh-adw-e2e:{fingerprint(*IMAGE_INPUTS)}"
        base = os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache"
        self.cache = (
            Path(base)
            / "dsh-adw/e2e"
            / f"{os.uname().machine}-{fingerprint(DOCKERFILE)}"
        )
        self.node, self.dsh = runtime_versions()
        self.runtime = self.cache / "runtime" / f"{self.node}-{self.dsh}"
        worktree = sha256(os.fsencode(ROOT)).hexdigest()[:16]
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
            self.mounts += ["-v", f"{ROOT / path}:/repo/{path}:ro"]

    def image_exists(self):
        """Check the local image without pulling anything."""
        return podman("image", "exists", self.image).returncode == 0

    def container(self, state, options, *command):
        """Return the container's exit status, removing it even on interruption."""
        cid = state / "cid"
        try:
            return podman(
                "run",
                "--rm",
                "--pull=never",
                "--userns=keep-id",
                "--http-proxy=false",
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
                "tests/e2e/container_entry.py",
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

    def prepare(self, state):
        """Prepare online, publishing only a complete and version-checked runtime."""
        if not self.image_exists():
            context = state / "context"
            context.mkdir()
            for path in IMAGE_INPUTS:
                shutil.copyfile(ROOT / path, context / path.name)
            podman(
                "build",
                "--layers",
                "--pull=missing",
                "--tag",
                self.image,
                str(context),
                check=True,
            )
        seed = state / "seed"
        seed.mkdir()
        cached = runtime_ready(self.runtime, self.node)
        status = self.container(
            state,
            ["-v", f"{seed}:/seed:rw"],
            "prepare",
            *(() if cached else (self.node, self.dsh)),
        )
        if status or cached:
            return status
        staged = seed / "dsh-adw/runtime"
        if not runtime_ready(staged, self.node):
            raise ValueError("Runtime preparation did not finish.")
        self.runtime.parent.mkdir(exist_ok=True)
        staged.rename(self.runtime)
        return 0

    def test(self, state, show, args):
        """Run pytest offline and leave logs only on failure."""
        if not self.image_exists() or not runtime_ready(self.runtime, self.node):
            raise ValueError("E2E image or runtime missing; run just e2e-prepare.")
        visible = visible_options() if show else []
        logs = Path(mkdtemp(prefix="logs.", dir=self.cache))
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
                    f"{CONTAINER}=1",
                ],
                "test",
                *args,
            )
            return status
        finally:
            if status:
                print(f"E2E diagnostics: {logs}", file=sys.stderr)
            else:
                shutil.rmtree(logs)


def launch(prepare, show, args):
    """Run one preparation or test request with private temporary state."""
    rootless()
    launcher = Launcher()
    with TemporaryDirectory(prefix="run.", dir=launcher.cache) as state:
        if prepare:
            return launcher.prepare(Path(state))
        return launcher.test(Path(state), show, args)
