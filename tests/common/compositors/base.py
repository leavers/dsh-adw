"""Base compositor interface and private XDG environment helper."""

from __future__ import annotations

import os
from abc import ABC, abstractmethod
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from subprocess import Popen

from jeepney.io.blocking import DBusConnection

# libwayland uses this socket when WAYLAND_DISPLAY is unset.
DISPLAY = "wayland-0"


@dataclass(frozen=True)
class StartedCompositor:
    """Running compositor process paired with its redacted log reader."""

    process: Popen[bytes]
    log_tail: Callable[[], str]
    viewer: bool = False


class BaseCompositor(ABC):
    """Lifecycle and capability contract for headless Wayland compositors."""

    name: str
    capabilities: frozenset[str]
    needs_system_bus: bool = False
    needs_pipewire: bool = False

    @abstractmethod
    def start(
        self, stack: ExitStack, env: Mapping[str, str], show: bool
    ) -> StartedCompositor:
        """Start the compositor and wait until `DISPLAY` socket exists."""

    def screenshot(
        self, session: DBusConnection, path: str | Path, *, node_id: int | None = None
    ) -> str:
        """Capture a screenshot of the compositor output to `path`."""
        raise NotImplementedError(f"{self.name!r} does not implement screenshot().")

    @staticmethod
    def private_environment(
        tmp_path: Path,
        prefix: Path | None = None,
        runtime: Path | None = None,
        extra: Mapping[str, str] | None = None,
    ) -> dict[str, str]:
        """Build an isolated XDG environment for `dsh-adw` without WAYLAND_DISPLAY."""
        data = tmp_path / "data" / "dsh-adw"
        data.mkdir(parents=True, exist_ok=True)
        if prefix is not None:
            (tmp_path / "workspace").mkdir(exist_ok=True)
        if runtime is not None and not (data / "runtime").exists():
            (data / "runtime").symlink_to(runtime, target_is_directory=True)
        # Leave WAYLAND_DISPLAY/DISPLAY unset so GTK uses wayland-0 and dsh
        # keeps its in-page directory picker.
        env = os.environ.copy()
        for dropped in ("WAYLAND_DISPLAY", "DISPLAY"):
            env.pop(dropped, None)
        env.update(
            {
                "HOME": str(tmp_path),
                "XDG_DATA_HOME": str(data.parent),
                "XDG_CONFIG_HOME": str(tmp_path / "config"),
                "XDG_CACHE_HOME": str(tmp_path / "cache"),
                "GSETTINGS_BACKEND": "keyfile",
                "GIO_USE_NETWORK_MONITOR": "base",
            }
        )
        if prefix is not None:
            env["GSETTINGS_SCHEMA_DIR"] = str(prefix / "share/glib-2.0/schemas")
        else:
            env.pop("GSETTINGS_SCHEMA_DIR", None)
        if extra:
            env.update(extra)
        return env
