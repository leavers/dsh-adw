"""Git queries shared by the worktree commands."""

from __future__ import annotations

import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path


class GitError(Exception):
    """A git command the caller cannot continue without."""


@dataclass(frozen=True)
class Worktree:
    """One entry of `git worktree list --porcelain`."""

    path: Path
    """Absolute directory that Git registered for this worktree."""

    branch: str
    """Short branch name, or an empty string when HEAD is detached."""


def run_git(*args: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    """Runs git without raising; the caller decides whether failure is fatal."""
    return subprocess.run(
        ["git", *args], cwd=cwd, text=True, capture_output=True, check=False
    )


def check_git(*args: str, cwd: Path | None = None) -> str:
    """Runs git and returns stdout; raises GitError with its stderr on failure."""
    result = run_git(*args, cwd=cwd)
    if result.returncode != 0:
        detail = result.stderr.strip() or f"git {' '.join(args)} failed"
        raise GitError(detail)
    return result.stdout


def remove_worktree(
    path: Path, force: bool = False
) -> subprocess.CompletedProcess[str]:
    """Runs `git worktree remove`, with `--force` when asked, without raising."""
    args = ["worktree", "remove"]
    if force:
        args.append("--force")
    args.append(str(path))
    return subprocess.run(
        ["git", *args],
        stdin=subprocess.DEVNULL,
        text=True,
        capture_output=True,
        check=False,
    )


def parse_worktrees(text: str) -> list[Worktree]:
    """Parses `git worktree list --porcelain` output, main first."""
    entries: list[Worktree] = []
    path: Path | None = None
    branch = ""
    for line in text.splitlines():
        if line.startswith("worktree "):
            append_entry(entries, path, branch)
            path = Path(line.removeprefix("worktree "))
            branch = ""
        elif line.startswith("branch "):
            branch = line.removeprefix("branch ").removeprefix("refs/heads/")
    append_entry(entries, path, branch)
    return entries


def append_entry(entries: list[Worktree], path: Path | None, branch: str) -> None:
    """Records the entry that just ended, unless nothing was pending."""
    if path is not None:
        entries.append(Worktree(path, branch))


def worktrees() -> list[Worktree]:
    """Returns every registered worktree, main first."""
    return parse_worktrees(check_git("worktree", "list", "--porcelain"))


def toplevel(cwd: Path | None = None) -> Path:
    """Returns the root of the worktree that contains cwd."""
    return Path(check_git("rev-parse", "--show-toplevel", cwd=cwd).strip())


def main_worktree() -> Path:
    """Returns the path of the main worktree."""
    entries = worktrees()
    if not entries:
        raise GitError("not inside a git repository")
    return entries[0].path


def ref_exists(ref: str) -> bool:
    """Reports whether a local ref exists."""
    return run_git("rev-parse", "--verify", "--quiet", ref).returncode == 0


def current_branch() -> str:
    """Returns the checked-out branch, or an empty string when detached."""
    result = run_git("rev-parse", "--abbrev-ref", "HEAD")
    if result.returncode != 0:
        return ""
    name = result.stdout.strip()
    return "" if name == "HEAD" else name


def marker_field(marker: Path, name: str) -> str:
    """Returns one `name=value` field of a drop marker, or an empty string."""
    try:
        lines = marker.read_text(encoding="utf-8").splitlines()
    except OSError, UnicodeDecodeError:
        return ""
    prefix = f"{name}="
    for line in lines:
        if line.startswith(prefix):
            return line.removeprefix(prefix)
    return ""


def warn(message: str) -> None:
    """Prints a worktree-remove style warning to stderr."""
    print(f"worktree-remove: {message}", file=sys.stderr)
