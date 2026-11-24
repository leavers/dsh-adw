"""Types shared by the GTK widget-construction check."""

from __future__ import annotations

from dataclasses import dataclass


@dataclass(slots=True)
class Finding:
    """One forbidden-call occurrence in a file."""

    name: str
    line: int
