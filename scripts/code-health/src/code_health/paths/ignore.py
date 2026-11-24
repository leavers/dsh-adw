"""A small gitignore-style matcher for configured file names and paths."""

from __future__ import annotations

import re


def _escape(value: str) -> str:
    """Escape one regex metacharacter."""
    return re.escape(value)


def _star_source(pattern: str, index: int) -> tuple[str, int]:
    """Translate one `*` or `**` token and return the next index."""
    if index + 1 < len(pattern) and pattern[index + 1] == "*":
        if index + 2 < len(pattern) and pattern[index + 2] == "/":
            return "(?:.*/)?", index + 3
        return ".*", index + 2
    return "[^/]*", index + 1


def _class_source(pattern: str, index: int) -> tuple[str, int]:
    """Translate a bracket class and return the next index."""
    close = pattern.find("]", index + 1)
    if close == -1:
        return r"\[", index + 1
    value = pattern[index + 1 : close]
    if value.startswith("!"):
        value = "^" + value[1:]
    return f"[{value}]", close + 1


def _glob_source(pattern: str) -> str:
    """Convert a glob segment into regular-expression source."""
    source = ""
    index = 0
    while index < len(pattern):
        character = pattern[index]
        if character == "*":
            value, index = _star_source(pattern, index)
            source += value
            continue
        if character == "?":
            source += "[^/]"
            index += 1
            continue
        if character == "[":
            value, index = _class_source(pattern, index)
            source += value
            continue
        source += _escape(character)
        index += 1
    return source


def _candidates(path: str, include_path: bool) -> list[str]:
    """Return the path plus every ancestor directory."""
    parts = path.split("/")
    paths = [path] if include_path else []
    for index in range(1, len(parts)):
        paths.append("/".join(parts[:index]))
    return paths


def _matches(path: str, pattern: str, is_directory: bool) -> bool:
    """Test one gitignore-style pattern against a path and its ancestors."""
    directory_only = pattern.endswith("/")
    clean = pattern.lstrip("/").rstrip("/")
    if not clean:
        return False
    has_slash = "/" in clean
    anchored = pattern.startswith("/")
    expression = re.compile(f"^{_glob_source(clean)}$")
    for candidate in _candidates(path, not directory_only or is_directory):
        target = candidate if has_slash or anchored else candidate.rsplit("/", 1)[-1]
        if expression.fullmatch(target):
            return True
    return False


def ignored_by_patterns(
    path: str, patterns: list[str], is_directory: bool = False
) -> bool:
    """Return whether an ordered gitignore-style list ignores a path."""
    ignored = False
    for raw in patterns:
        pattern = raw.strip()
        if not pattern or pattern.startswith("#"):
            continue
        negated = pattern.startswith("!")
        value = pattern[1:] if negated else pattern
        if _matches(path, value, is_directory):
            ignored = not negated
    return ignored
