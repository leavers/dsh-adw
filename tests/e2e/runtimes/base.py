"""Define the E2E runtime interface and shared launch helpers."""

import os
import re
import shutil
import sys
from abc import ABC, abstractmethod
from pathlib import Path
from tempfile import gettempdir

ROOT = Path(__file__).resolve().parents[3]
SESSION = "DSH_ADW_E2E_SESSION"


class BaseRuntime(ABC):
    """Prepare and run tests in an isolated GNOME environment."""

    @abstractmethod
    def run(self, prepare: bool, show: bool, args: tuple[str, ...]) -> int:
        """Prepare caches or run pytest with the supplied arguments."""


def runtime_versions():
    """Read the built-in installer pins, which also name the runtime cache."""
    source = (ROOT / "src/connect/builtin_dsh.zig").read_text()
    node = re.search(r'^const node_version = "(v[0-9.]+)";', source, re.MULTILINE)
    dsh = re.search(r'^const dsh_version = "([0-9a-zA-Z.-]+)";', source, re.MULTILINE)
    if not node or not dsh:
        raise ValueError("Could not read the built-in runtime versions.")
    return node[1], dsh[1]


def runtime_ready(runtime: Path, dsh: str):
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


def cache_root():
    """Keep the E2E caches out of the application's production cache."""
    root = Path(gettempdir()) / f"dsh-adw-e2e-{os.getuid()}"
    root.mkdir(mode=0o700, exist_ok=True)
    if root.stat().st_uid != os.getuid():
        raise ValueError(f"{root} is not owned by this user.")
    return root


def run_prefix(name: str):
    """Name a per-run directory so a later run can reclaim it."""
    return f"{name}.{os.getpid()}."


def alive(pid: int):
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


def reclaim(root: Path, *names: str):
    """Remove per-run directories left behind by a killed launcher."""
    for name in names:
        for path in root.glob(f"{name}.*"):
            parts = path.name.split(".")
            if len(parts) < 3 or not parts[1].isdigit() or alive(int(parts[1])):
                continue
            shutil.rmtree(path, ignore_errors=True)


def parent_socket():
    """Find the Wayland socket used only by the Devkit viewer."""
    display = os.environ.get("WAYLAND_DISPLAY")
    runtime = os.environ.get("XDG_RUNTIME_DIR")
    socket = Path(display) if display else None
    if socket and not socket.is_absolute():
        socket = Path(runtime) / socket if runtime else None
    if not socket or not socket.is_socket():
        raise ValueError("--show requires an active host Wayland display.")
    return socket


def finish_logs(logs: Path, status: int):
    """Retain redacted diagnostics only on failure."""
    if status:
        print(f"E2E diagnostics: {logs}", file=sys.stderr)
    else:
        shutil.rmtree(logs)
