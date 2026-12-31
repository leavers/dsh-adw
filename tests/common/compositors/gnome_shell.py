"""Full headless GNOME Shell backend (`a11y`, `input`, `capture`, `shell`)."""

from __future__ import annotations

from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path

from jeepney.io.blocking import DBusConnection

from common.services.dbus import Endpoint, call
from common.services.process import log_tail, spawn

from .base import DISPLAY, BaseCompositor, StartedCompositor

SCREENSHOT: Endpoint = (
    "org.gnome.Shell.Screenshot",
    "/org/gnome/Shell/Screenshot",
    "org.gnome.Shell.Screenshot",
)


class GnomeShellCompositor(BaseCompositor):
    """Run `gnome-shell` with Mutter RemoteDesktop, ScreenCast, and Shell Eval."""

    name = "gnome-shell"
    capabilities = frozenset({"a11y", "input", "capture", "shell"})
    needs_system_bus = True
    needs_pipewire = True

    def start(
        self, stack: ExitStack, env: Mapping[str, str], show: bool
    ) -> StartedCompositor:
        """Start headless or Devkit-backed GNOME Shell on `DISPLAY`."""
        launch_env = dict(env)
        args = [
            "gnome-shell",
            "--wayland",
            "--no-x11",
            "--unsafe-mode",
            "--wayland-display",
            DISPLAY,
        ]
        has_viewer = bool(show and (viewer := launch_env.get("E2E_PARENT_WAYLAND")))
        if has_viewer:
            launch_env["WAYLAND_DISPLAY"] = viewer
            args += ["--devkit"]
        else:
            args += ["--headless", "--virtual-monitor", "1280x800"]
        process, log = spawn(stack, "gnome-shell", args, launch_env)
        return StartedCompositor(process, lambda: log_tail(log), viewer=has_viewer)

    def screenshot(
        self, session: DBusConnection, path: str | Path, *, node_id: int | None = None
    ) -> str:
        """Save the desktop to `path` via `org.gnome.Shell.Screenshot`."""
        _ = node_id
        _, saved = call(
            session, SCREENSHOT, "Screenshot", "bbs", False, False, str(path)
        )
        return str(saved)
