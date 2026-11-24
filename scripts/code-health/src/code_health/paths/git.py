"""Git revision access used by range scans."""

from __future__ import annotations

import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

from code_health.core.errors import GitError

WORKTREE = "WORKTREE"


@dataclass(slots=True)
class FileChange:
    """One path-level change between two revisions."""

    path: str
    status: str
    from_path: str | None = None


def _clean_env() -> dict[str, str]:
    """Copy the environment without Git variables that retarget discovery."""
    env = dict(os.environ)
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"):
        env.pop(key, None)
    return env


def _run(
    repo: Path, args: list[str], stdin: bytes | None = None
) -> subprocess.CompletedProcess[bytes]:
    """Run one Git command and capture its exit code and streams."""
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        input=stdin,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        env=_clean_env(),
        check=False,
    )


def git(repo: Path, args: list[str]) -> str:
    """Run Git and raise GitError when it exits non-zero."""
    result = _run(repo, args)
    if result.returncode != 0:
        message = result.stderr.decode(errors="replace").strip()
        raise GitError(f"git {' '.join(args)} failed: {message}")
    return result.stdout.decode(errors="replace")


def git_maybe(repo: Path, args: list[str]) -> str | None:
    """Run Git, returning None instead of raising when it fails."""
    result = _run(repo, args)
    return result.stdout.decode(errors="replace") if result.returncode == 0 else None


def empty_tree(repo: Path) -> str:
    """Return the empty tree hash."""
    result = _run(repo, ["hash-object", "-t", "tree", "--stdin"], b"")
    if result.returncode != 0:
        message = result.stderr.decode(errors="replace").strip()
        raise GitError(f"git hash-object failed: {message}")
    return result.stdout.decode().strip()


def repo_root(path: Path) -> Path:
    """Return the absolute worktree root that contains path."""
    return Path(git(path, ["rev-parse", "--show-toplevel"]).strip())


def resolve_commit(repo: Path, rev: str) -> str:
    """Resolve a revision to a full commit hash, passing WORKTREE through."""
    if rev == WORKTREE:
        return WORKTREE
    return git(repo, ["rev-parse", "--verify", f"{rev}^{{commit}}"]).strip()


def is_ancestor(repo: Path, ancestor: str, descendant: str) -> bool:
    """Return whether ancestor is reachable from descendant."""
    result = _run(repo, ["merge-base", "--is-ancestor", ancestor, descendant])
    return result.returncode == 0


def merge_base(repo: Path, a: str, b: str) -> str:
    """Return the best common ancestor of two revisions."""
    return git(repo, ["merge-base", a, b]).strip()


def _parse_change(parts: list[str], index: int) -> tuple[FileChange | None, int]:
    """Parse one name-status record and return the next index."""
    status = parts[index]
    kind = status[:1]
    if kind in ("R", "C") and index + 2 < len(parts):
        return FileChange(parts[index + 2], kind, parts[index + 1]), index + 3
    if index + 1 < len(parts):
        return FileChange(parts[index + 1], kind), index + 2
    return None, index + 1


def _parse_name_status(raw: str) -> list[FileChange]:
    """Parse NUL-separated `git diff --name-status` output."""
    parts = [part for part in raw.split("\0") if part]
    changes: list[FileChange] = []
    index = 0
    while index < len(parts):
        change, index = _parse_change(parts, index)
        if change is not None:
            changes.append(change)
    return changes


def changed_files(repo: Path, base: str, head: str) -> list[FileChange]:
    """List changed paths from base to head, adding untracked worktree files."""
    if head == WORKTREE:
        tracked = _parse_name_status(
            git(repo, ["diff", "--name-status", "-z", base, "--"])
        )
        untracked = [
            FileChange(path, "A")
            for path in git(
                repo, ["ls-files", "--others", "--exclude-standard", "-z"]
            ).split("\0")
            if path
        ]
        by_path = {change.path: change for change in tracked}
        for change in untracked:
            by_path[change.path] = change
        return list(by_path.values())
    return _parse_name_status(git(repo, ["diff", "--name-status", "-z", base, head]))


def list_files(repo: Path, rev: str) -> list[str]:
    """List tracked paths at a revision, plus untracked worktree files."""
    tracked = [
        path
        for path in git(
            repo,
            [
                "ls-tree",
                "-r",
                "--name-only",
                "-z",
                "HEAD" if rev == WORKTREE else rev,
            ],
        ).split("\0")
        if path
    ]
    if rev != WORKTREE:
        return tracked
    untracked = [
        path
        for path in git(
            repo, ["ls-files", "--others", "--exclude-standard", "-z"]
        ).split("\0")
        if path
    ]
    return list(dict.fromkeys([*tracked, *untracked]))


def read_files_at(repo: Path, rev: str, paths: list[str]) -> dict[str, str]:
    """Read many files at one revision, keyed by path."""
    contents: dict[str, str] = {}
    for path in paths:
        content = read_at(repo, rev, path)
        if content is not None:
            contents[path] = content
    return contents


def read_at(repo: Path, rev: str, path: str) -> str | None:
    """Read a file at a revision, from disk for WORKTREE."""
    if rev == WORKTREE:
        absolute = repo / path
        if not absolute.exists():
            return None
        return absolute.read_text(encoding="utf-8", errors="replace")
    return git_maybe(repo, ["show", f"{rev}:{path}"])


def commits_touching(repo: Path, path: str) -> list[tuple[str, int]]:
    """Return commits touching a path, oldest first."""
    raw = git_maybe(repo, ["log", "--format=%H%x1f%ct", "-z", "--", path]) or ""
    commits: list[tuple[str, int]] = []
    for entry in raw.split("\0"):
        entry = entry.strip()
        if not entry:
            continue
        sha, _, timestamp = entry.partition("\x1f")
        if sha:
            commits.append((sha, int(timestamp or "0")))
    commits.reverse()
    return commits
