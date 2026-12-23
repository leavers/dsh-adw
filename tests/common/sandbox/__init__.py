"""Outer isolation sandbox registry (`podman`, `bwrap`, `direct`)."""

from __future__ import annotations

from .base import BaseSandbox, RunOptions
from .bwrap import BwrapSandbox
from .direct import DirectSandbox
from .podman import PodmanSandbox

SANDBOXES: dict[str, type[BaseSandbox]] = {
    "podman": PodmanSandbox,
    "bwrap": BwrapSandbox,
    "direct": DirectSandbox,
}


def get_sandbox(name: str) -> BaseSandbox:
    """Instantiate an outer sandbox backend by its CLI/marker name."""
    cls = SANDBOXES.get(name)
    if cls is None:
        raise ValueError(f"Unknown sandbox: {name}")
    return cls()


__all__ = [
    "SANDBOXES",
    "BaseSandbox",
    "RunOptions",
    "BwrapSandbox",
    "DirectSandbox",
    "PodmanSandbox",
    "get_sandbox",
]
