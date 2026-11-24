"""Directory count and lone-file checks."""

from __future__ import annotations

from collections.abc import Sequence
from pathlib import PurePosixPath

from code_health.analysis.metrics import language_of
from code_health.core.context import ScanContext
from code_health.core.models import Candidate, CheckResult
from code_health.paths.git import FileChange
from code_health.paths.ignore import ignored_by_patterns

CODE_LANGUAGES = {
    "ts",
    "tsx",
    "js",
    "typescript",
    "javascript",
    "python",
    "zig",
    "rust",
    "bash",
    "powershell",
}


def _code_directory(path: str, ignored_files: list[str]) -> str | None:
    """Return the directory when a path is a counted code file."""
    if ignored_by_patterns(path, ignored_files):
        return None
    if language_of(path) not in CODE_LANGUAGES:
        return None
    parent = str(PurePosixPath(path).parent)
    return None if parent in (".", "") else parent


def _count_by_directory(paths: list[str], ignored_files: list[str]) -> dict[str, int]:
    """Count code files per directory, skipping root-level files."""
    counts: dict[str, int] = {}
    for path in paths:
        directory = _code_directory(path, ignored_files)
        if directory is not None:
            counts[directory] = counts.get(directory, 0) + 1
    return counts


def _change_directories(change: FileChange, ignored_files: list[str]) -> set[str]:
    """Return the code directories touched by one file change."""
    directories: set[str] = set()
    for path in (change.path, change.from_path):
        if not path:
            continue
        directory = _code_directory(path, ignored_files)
        if directory is not None:
            directories.add(directory)
    return directories


def _affected_directories(
    changes: Sequence[FileChange], ignored_files: list[str]
) -> set[str]:
    """Collect directories touched on either side of the change."""
    directories: set[str] = set()
    for change in changes:
        directories.update(_change_directories(change, ignored_files))
    return directories


def _directory_candidate(
    directory: str,
    current: dict[str, int],
    base: dict[str, int],
    max_files: int,
) -> Candidate | None:
    """Return the count candidate when a directory is too large."""
    count = current.get(directory, 0)
    base_count = base.get(directory, 0)
    if count <= max_files:
        return None
    return Candidate(
        id=f"directory-count|{directory}|-",
        category="directory",
        path=directory,
        value=count,
        limit=max_files,
        state="existing" if base_count > max_files else "introduced",
        detail=f"{count} code files (limit {max_files})",
    )


def _singleton_candidate(
    directory: str,
    current: dict[str, int],
    base: dict[str, int],
    max_files: int,
) -> Candidate | None:
    """Return the lone-file candidate when a directory has one file."""
    count = current.get(directory, 0)
    parent = str(PurePosixPath(directory).parent)
    if count != 1 or parent in (".", "", directory):
        return None
    parent_count = current.get(parent, 0)
    extra = (
        f" (limit {max_files}); merge into a similar directory "
        "or document the exception"
        if parent_count >= max_files
        else ""
    )
    return Candidate(
        id=f"directory-singleton|{directory}|-",
        category="directory",
        path=directory,
        value=count,
        limit=1,
        state="existing" if base.get(directory, 0) == 1 else "introduced",
        detail=f"1 code file; parent has {parent_count} code files{extra}",
    )


def invoke(context: ScanContext) -> CheckResult:
    """Report directory count and lone-file violations."""
    config = context.config.directory_structure
    ignored = config.ignored_files
    current = _count_by_directory(context.head_paths, ignored)
    base = _count_by_directory(context.base_paths, ignored)
    candidates: list[Candidate] = []
    for directory in sorted(_affected_directories(context.changes, ignored)):
        if ignored_by_patterns(directory, config.excludes, True):
            continue
        candidate = _directory_candidate(
            directory, current, base, config.max_code_files
        ) or _singleton_candidate(directory, current, base, config.max_code_files)
        if candidate is not None:
            candidates.append(candidate)
    notes = [
        f"existing directory rule: {candidate.detail} ({candidate.path})"
        for candidate in candidates
        if candidate.state == "existing"
    ]
    return CheckResult(
        candidates=[item for item in candidates if item.state != "existing"],
        notes=notes,
    )


__all__ = ["invoke"]
