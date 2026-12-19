"""Wayland compositor registry for isolated GUI and AT-SPI test runs."""

from __future__ import annotations

from .base import DISPLAY, BaseCompositor, StartedCompositor
from .gnome_shell import GnomeShellCompositor
from .mutter import MutterCompositor
from .weston import WestonCompositor

COMPOSITORS: dict[str, type[BaseCompositor]] = {
    "gnome-shell": GnomeShellCompositor,
    "mutter": MutterCompositor,
    "weston": WestonCompositor,
}


def get_compositor(name: str) -> BaseCompositor:
    """Instantiate a compositor backend by its CLI/marker name."""
    cls = COMPOSITORS.get(name)
    if cls is None:
        raise ValueError(f"Unknown compositor: {name}")
    return cls()


__all__ = [
    "COMPOSITORS",
    "DISPLAY",
    "BaseCompositor",
    "GnomeShellCompositor",
    "MutterCompositor",
    "StartedCompositor",
    "WestonCompositor",
    "get_compositor",
]
