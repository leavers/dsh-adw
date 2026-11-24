"""File-set selection shared by every check."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

from code_health.core.config import Config
from code_health.paths.git import (
    WORKTREE,
    FileChange,
    changed_files,
    empty_tree,
    git_maybe,
    is_ancestor,
    list_files,
    repo_root,
    resolve_commit,
)
from code_health.paths.ignore import ignored_by_patterns

CACHE_PREFIX = ".cache/code-health"


@dataclass(slots=True)
class ScanContext:
    """File set and revision metadata shared by all dimensions."""

    repo: Path
    config: Config
    mode: str
    base_revision: str | None
    head_revision: str
    has_range: bool
    changes: list[FileChange]
    head_paths: list[str]
    all_head_paths: list[str]
    base_paths: list[str]


def _has_negation(patterns: list[str]) -> bool:
    """Return whether a pattern can re-include a path below an ignored dir."""
    return any(pattern.strip().startswith("!") for pattern in patterns)


def _keep_dir(
    relative_dir: str,
    name: str,
    config: Config,
    filter_paths: bool,
) -> bool:
    """Return whether a directory should remain in the walk."""
    path = f"{relative_dir}/{name}".lstrip("/")
    if name in {".git", "node_modules", ".venv"} or path == CACHE_PREFIX:
        return False
    prune = not _has_negation(config.common.excludes)
    return not (
        filter_paths
        and prune
        and ignored_by_patterns(path, config.common.excludes, True)
    )


def _files_in(
    relative_dir: str,
    filenames: list[str],
    config: Config,
    filter_paths: bool,
) -> list[str]:
    """Return the retained files directly below one directory."""
    files: list[str] = []
    for name in filenames:
        path = f"{relative_dir}/{name}".lstrip("/")
        if filter_paths and ignored_by_patterns(path, config.common.excludes):
            continue
        files.append(path)
    return files


def _walk_files(root: Path, config: Config, filter_paths: bool = True) -> list[str]:
    """Recursively list files, applying common exclusions."""
    files: list[str] = []
    for directory, dirnames, filenames in os.walk(root):
        current = Path(directory)
        relative_dir = current.relative_to(root).as_posix()
        if relative_dir == ".":
            relative_dir = ""
        dirnames[:] = [
            name
            for name in dirnames
            if _keep_dir(relative_dir, name, config, filter_paths)
        ]
        files.extend(_files_in(relative_dir, filenames, config, filter_paths))
    return sorted(files)


def _load_full_context(target: Path, config: Config) -> ScanContext:
    """Build a context for a scan of the current filesystem."""
    paths = _walk_files(target, config)
    return ScanContext(
        repo=target,
        config=config,
        mode="full",
        base_revision=None,
        head_revision=WORKTREE,
        has_range=False,
        changes=[FileChange(path, "A") for path in paths],
        head_paths=paths,
        all_head_paths=_walk_files(target, config, False),
        base_paths=[],
    )


def _load_range_context(
    target: Path, config: Config, base: str | None, head: str | None
) -> ScanContext:
    """Build a context for a Git revision range."""
    repo = repo_root(target)
    if base and head:
        base_revision = resolve_commit(repo, base)
        head_revision = resolve_commit(repo, head)
        if not is_ancestor(repo, base_revision, head_revision):
            raise ValueError(f"base {base} is not an ancestor of head {head}")
        mode = "range"
    elif base:
        base_revision = resolve_commit(repo, base)
        head_revision = WORKTREE
        mode = "base"
    else:
        head_revision = resolve_commit(repo, head or "")
        parent = git_maybe(
            repo, ["rev-parse", "--verify", f"{head_revision}^^{{commit}}"]
        )
        base_revision = parent.strip() if parent else empty_tree(repo)
        mode = "head"

    changes = [
        change
        for change in changed_files(repo, base_revision, head_revision)
        if not ignored_by_patterns(change.path, config.common.excludes)
    ]
    return ScanContext(
        repo=repo,
        config=config,
        mode=mode,
        base_revision=base_revision,
        head_revision=head_revision,
        has_range=True,
        changes=changes,
        head_paths=[
            path
            for path in list_files(repo, head_revision)
            if not path.startswith(CACHE_PREFIX)
            and not ignored_by_patterns(path, config.common.excludes)
        ],
        all_head_paths=[
            path
            for path in list_files(repo, head_revision)
            if not path.startswith(CACHE_PREFIX)
        ],
        base_paths=[
            path
            for path in list_files(repo, base_revision)
            if not path.startswith(CACHE_PREFIX)
            and not ignored_by_patterns(path, config.common.excludes)
        ],
    )


def load_scan_context(
    repo: Path, config: Config, base: str | None = None, head: str | None = None
) -> ScanContext:
    """Resolve the requested range, or walk the current tree."""
    target = repo.resolve()
    if not base and not head:
        return _load_full_context(target, config)
    return _load_range_context(target, config, base, head)
