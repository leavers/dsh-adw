"""Delete worktrees that were queued for removal by `worktree::remove`."""

from __future__ import annotations

import sys
from argparse import Namespace
from pathlib import Path

from . import gitutil as git


def warn(message: str) -> None:
    """Reports a cleanup problem without stopping the caller."""
    print(f"worktree::drain: {message}", file=sys.stderr)


def marker_path(worktree: Path) -> Path:
    """Returns the drop marker stored in the worktree's own git dir."""
    directory = git.check_git("rev-parse", "--absolute-git-dir", cwd=worktree)
    return Path(directory.strip()) / "drop-pending"


def same_dir(first: Path, second: Path) -> bool:
    """Reports whether two paths name the same directory."""
    if first == second:
        return True
    try:
        return first.resolve() == second.resolve()
    except OSError:
        return False


def remove_entry(path: Path | None, branch: str, self_path: Path | None) -> None:
    """Deletes one queued worktree unless it is ours, gone, or changed."""
    if path is None or not branch.startswith("dropped/"):
        return
    if not path.is_dir():
        return
    if self_path is not None and same_dir(path, self_path):
        return
    try:
        marker = marker_path(path)
    except git.GitError:
        warn(f"could not find the git dir of {path}; kept it")
        return
    recorded = git.marker_field(marker, "commit")
    if not recorded:
        warn(f"{path} has no drop marker; kept it")
        return
    # A marker left by an abandoned queue must not authorize another branch
    # that happens to sit on the same commit.
    if git.marker_field(marker, "branch") != branch.removeprefix("dropped/"):
        warn(f"{path} has a marker for another branch; kept it")
        return
    # A detached HEAD is what an interrupted drain leaves behind; the commit
    # and marker checks below still decide whether the directory may go.
    head_ref = git.run_git("symbolic-ref", "--quiet", "--short", "HEAD", cwd=path)
    current_ref = head_ref.stdout.strip() if head_ref.returncode == 0 else ""
    if current_ref and current_ref != branch:
        warn(f"{path} no longer has {branch} checked out; kept it")
        return
    head = git.run_git("rev-parse", "HEAD", cwd=path)
    current = head.stdout.strip() if head.returncode == 0 else ""
    if current != recorded:
        warn(
            f"{path} changed after it was queued (HEAD {current or 'unknown'}, queued {recorded}); kept it"
        )
        return
    status = git.run_git("status", "--porcelain", cwd=path)
    if status.returncode != 0:
        warn(f"could not check {path} for uncommitted files; kept it")
        return
    if status.stdout:
        sys.stderr.write(status.stdout)
        warn(f"{path} has uncommitted or untracked files; kept it")
        return
    # Detach first so deleting the branch cannot leave an unborn HEAD behind.
    checkout = git.run_git("checkout", "--quiet", "--detach", recorded, cwd=path)
    if checkout.returncode != 0:
        warn(f"could not detach {path}; kept it")
        return
    # Delete the branch before the directory, and only while it still sits on
    # the queued commit: a moved ref or a ref lock then leaves the worktree in
    # place. The reverse order would already have destroyed the directory and
    # its ignored files by the time the ref deletion failed.
    deleted = git.run_git("update-ref", "-d", f"refs/heads/{branch}", recorded)
    if deleted.returncode != 0:
        # Put the branch back on HEAD so the queue stays recognizable.
        reattach = git.run_git("checkout", "--quiet", branch, cwd=path)
        if reattach.returncode != 0:
            warn(f"{path} is left detached; reattach {branch} before the next drain")
        warn(f"{path} changed after it was queued (or its branch is locked); kept it")
        return
    _remove_worktree(path, branch, recorded)


def _remove_worktree(path: Path, branch: str, recorded: str) -> None:
    """Removes the worktree, restoring its branch when removal fails."""
    removed = git.remove_worktree(path)
    if removed.returncode == 0:
        print(f"worktree::drain: removed {path}")
        return
    sys.stderr.write(removed.stderr)
    # The branch is gone but the queue is not: restore it so the next run retries.
    restored = git.run_git("update-ref", f"refs/heads/{branch}", recorded)
    checked_out = git.run_git("checkout", "--quiet", branch, cwd=path)
    if restored.returncode == 0 and checked_out.returncode == 0:
        warn(f"could not remove {path}; restored {branch} for the next drain")
    else:
        warn(
            f"deleted {branch} but could not remove {path}; the directory keeps the queued commit as its HEAD"
        )


def drain() -> None:
    """Removes every queued worktree except the caller's own directory."""
    top = git.run_git("rev-parse", "--show-toplevel")
    self_path = Path(top.stdout.strip()) if top.returncode == 0 else None
    listing = git.run_git("worktree", "list", "--porcelain")
    if listing.returncode != 0:
        warn(f"could not list worktrees: {listing.stderr.strip()}")
        return
    for entry in git.parse_worktrees(listing.stdout):
        remove_entry(entry.path, entry.branch, self_path)
    # Drop registrations whose directory disappeared outside this program.
    if git.run_git("worktree", "prune").returncode != 0:
        warn("could not prune stale worktree registrations")


def cli(_arguments: Namespace) -> int:
    """Runs the drain as a command."""
    drain()
    return 0
