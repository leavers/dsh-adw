"""Shared builders for configuration tests."""

from __future__ import annotations


def gtk(**overrides: object) -> dict[str, object]:
    """Build valid GTK widget-construction parameters."""
    value: dict[str, object] = {
        "includes": ["src/**/*.zig"],
        "forbid": ["gtk.Button.new"],
        "canonical": "Use template.defineClass.",
    }
    value.update(overrides)
    return value
