"""Path segment normalization for Markdown links."""

from __future__ import annotations


def normalize_segments(path: str) -> str:
    """Resolve `.` and `..` without touching the filesystem."""
    segments: list[str] = []
    for segment in path.split("/"):
        if segment in ("", "."):
            continue
        if segment == "..":
            segments = segments[:-1]
            continue
        segments.append(segment)
    return "/".join(segments)
