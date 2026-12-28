"""Standalone headless Mutter backend (`a11y`, `input`, `capture`)."""

from __future__ import annotations

import subprocess
from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path

from jeepney.io.blocking import DBusConnection

from common.services.dbus import wait_for
from common.services.process import log_tail, spawn

from .base import DISPLAY, BaseCompositor, StartedCompositor


class MutterCompositor(BaseCompositor):
    """Run headless `mutter` with PipeWire for keyboard input and ScreenCast."""

    name = "mutter"
    capabilities = frozenset({"a11y", "input", "capture"})
    needs_pipewire = True

    def __init__(self) -> None:
        self._env: dict[str, str] = {}

    def start(
        self, stack: ExitStack, env: Mapping[str, str], show: bool
    ) -> StartedCompositor:
        """Start headless Mutter on `DISPLAY` and wait for its socket."""
        if show:
            raise ValueError("--show is only supported with gnome-shell.")
        self._env = dict(env)
        runtime = Path(env["XDG_RUNTIME_DIR"])
        process, log = spawn(
            stack,
            "mutter",
            [
                "mutter",
                "--wayland",
                "--no-x11",
                "--headless",
                "--virtual-monitor",
                "1280x800",
                "--wayland-display",
                DISPLAY,
            ],
            env,
        )

        def ready() -> bool:
            if process.poll() is not None:
                raise RuntimeError(
                    f"mutter exited with status {process.returncode}:\n{log_tail(log)}"
                )
            return (runtime / DISPLAY).exists()

        wait_for(ready, "Mutter Wayland socket")
        return StartedCompositor(process, lambda: log_tail(log))

    def screenshot(
        self, session: DBusConnection, path: str | Path, *, node_id: int | None = None
    ) -> str:
        """Capture one frame from Mutter's PipeWire ScreenCast node to `path`."""
        _ = session
        if node_id is None:
            raise RuntimeError("Mutter ScreenCast PipeWire node_id is not ready.")
        target = str(path)
        subprocess.run(
            [
                "gst-launch-1.0",
                "-q",
                "pipewiresrc",
                f"path={node_id}",
                "num-buffers=1",
                "!",
                "videoconvert",
                "!",
                "pngenc",
                "!",
                "filesink",
                f"location={target}",
            ],
            env=self._env,
            check=True,
            timeout=15,
        )
        return target
