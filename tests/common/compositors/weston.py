"""Lightweight headless Weston compositor backend (`capabilities={'a11y'}`)."""

from __future__ import annotations

from collections.abc import Mapping
from contextlib import ExitStack
from pathlib import Path

from common.services.dbus import wait_for
from common.services.process import log_tail, spawn

from .base import DISPLAY, BaseCompositor, StartedCompositor


class WestonCompositor(BaseCompositor):
    """Run `weston --backend=headless-backend.so` for fast AT-SPI-only tests."""

    name = "weston"
    capabilities = frozenset({"a11y"})

    def start(
        self, stack: ExitStack, env: Mapping[str, str], show: bool
    ) -> StartedCompositor:
        """Start headless Weston on `DISPLAY` and wait for its socket."""
        if show:
            raise ValueError("--show is only supported with gnome-shell.")
        runtime = Path(env["XDG_RUNTIME_DIR"])
        process, log = spawn(
            stack,
            "weston",
            [
                "weston",
                "--backend=headless-backend.so",
                "--width=1280",
                "--height=800",
                f"--socket={DISPLAY}",
            ],
            env,
        )

        def ready() -> bool:
            if process.poll() is not None:
                raise RuntimeError(
                    f"weston exited with status {process.returncode}:\n{log_tail(log)}"
                )
            return (runtime / DISPLAY).exists()

        wait_for(ready, "Weston Wayland socket")
        return StartedCompositor(process, lambda: log_tail(log))
