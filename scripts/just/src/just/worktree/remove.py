"""Remove a worktree, or queue it when the caller runs inside it.

A session cannot survive the removal of its own directory: every later tool
call fails on a missing cwd. Inside the target without `--no-confirm`, this
command therefore only renames the branch to `dropped/...` and records the
commit; the directory is removed later by `worktree-drain` from outside, on
the next worktree-add or worktree-remove. `--no-confirm` skips both the prompt
and that deferral.

One y/N question is the only gate: the branch and the directory go, including
uncommitted files, without a merge or cleanliness analysis.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NoReturn

from . import gitutil as git
from .drain import drain, marker_path
from .gitutil import GitError, Worktree

# Usage block printed for malformed or terminal-less invocations.
USAGE = (
    "usage: worktree-remove [<branch|path>] [--no-confirm]\n"
    "  inside the worktree: queue it for the next worktree-add or worktree-remove\n"
    "  --no-confirm: remove branch and directory now, keeping no prompt, and end\n"
    "                the session that runs inside it"
)


class Failure(Exception):
    """A refusal that exits with status 1."""


class UsageError(Exception):
    """A malformed invocation that exits with status 2."""


def warn(message: str) -> None:
    """Reports a problem that does not stop the cleanup."""
    print(f"worktree-remove: {message}", file=sys.stderr)


def die(message: str) -> NoReturn:
    """Refuses the removal and exits with status 1."""
    raise Failure(message)


def find_entry(want: str) -> list[Worktree]:
    """Returns worktrees whose path, last segment or branch equals want."""
    try:
        entries = git.worktrees()
    except GitError as error:
        die(f"could not list worktrees: {error}")
    return [
        entry
        for entry in entries
        if str(entry.path) == want or entry.path.name == want or entry.branch == want
    ]


def find_queued_entry(want: str) -> list[Worktree]:
    """Returns queued worktrees whose marker still names the original branch."""
    matches: list[Worktree] = []
    for entry in git.worktrees():
        if not entry.branch.startswith("dropped/"):
            continue
        try:
            marker = marker_path(entry.path)
        except GitError:
            continue
        original = git.marker_field(marker, "branch")
        if original == want and entry.branch == f"dropped/{original}":
            matches.append(entry)
    return matches


def list_entries(main: Path) -> list[str]:
    """Returns one picker line per worktree except the main one."""
    return [
        f"{entry.path}\t[{entry.branch or 'detached'}]"
        for entry in git.worktrees()
        if entry.path != main
    ]


def resolve_target(target: str) -> str:
    """Turns a directory argument into the worktree path it names."""
    if not Path(target).is_dir():
        return target
    result = git.run_git("rev-parse", "--show-toplevel", cwd=Path(target))
    if result.returncode == 0:
        return result.stdout.strip()
    return str(Path(target).resolve())


def pick_worktree(main: Path) -> tuple[Path, str] | None:
    """Asks fzf for a worktree; the caller confirms the choice."""
    if not sys.stdin.isatty():
        print(
            "worktree-remove: no terminal to pick a worktree; pass a branch or path",
            file=sys.stderr,
        )
        raise UsageError
    if shutil.which("fzf") is None:
        die("fzf is not installed; pass a branch or path")
    chosen = subprocess.run(
        ["fzf", "--prompt=Remove worktree> ", "--height=40%", "--reverse"],
        input="\n".join(list_entries(main)),
        text=True,
        capture_output=True,
        check=False,
    )
    if chosen.returncode != 0 or not chosen.stdout:
        return None
    path = Path(chosen.stdout.split("\t")[0])
    branch = git.run_git("branch", "--show-current", cwd=path).stdout.strip()
    return path, branch


def confirm(path: Path, branch: str) -> bool:
    """Asks the one y/N question that authorizes an unconditional removal."""
    if not sys.stdin.isatty():
        print(
            "worktree-remove: no terminal to confirm; pass --no-confirm",
            file=sys.stderr,
        )
        raise UsageError
    label = branch or "detached HEAD"
    print(
        f"Remove {label} branch+worktree {path}? Uncommitted files are lost. [y/N] ",
        end="",
        flush=True,
    )
    if not sys.stdin.readline().startswith(("y", "Y")):
        print("Aborted.")
        return False
    return True


def write_marker(path: Path, branch: str, commit: str) -> None:
    """Records which branch and commit were queued, so the drain can refuse
    to delete later work."""
    try:
        directory = git.check_git("rev-parse", "--absolute-git-dir", cwd=path)
    except GitError:
        die(f"could not find the git dir of {path}")
    marker = Path(directory.strip()) / "drop-pending"
    marker.write_text(f"branch={branch}\ncommit={commit}\n", encoding="utf-8")


def remove_now(path: Path, branch: str, tip: str) -> None:
    """Deletes the branch and then the directory, restoring on failure."""
    branch_deleted = delete_branch(path, branch, tip) if branch else False
    removed = git.remove_worktree(path, force=True)
    if removed.returncode == 0:
        return
    sys.stderr.write(removed.stderr)
    if branch_deleted:
        restore_branch(path, branch, tip)
    die(f"kept {path}; git refused to remove it (see above)")


def delete_branch(path: Path, branch: str, tip: str) -> bool:
    """Detaches and deletes the branch, refusing to go on when it cannot."""
    checkout = git.run_git("checkout", "--quiet", "--detach", tip, cwd=path)
    if checkout.returncode != 0:
        die(f"could not detach {path}; kept it")
    deleted = git.run_git("update-ref", "-d", f"refs/heads/{branch}", tip)
    if deleted.returncode == 0:
        return True
    reattach = git.run_git("checkout", "--quiet", branch, cwd=path)
    if reattach.returncode != 0:
        warn(f"{path} is left detached; reattach {branch} before retrying")
    detail = deleted.stderr.strip()
    die(f"could not delete {branch} ({detail}); kept {path}")


def restore_branch(path: Path, branch: str, tip: str) -> None:
    """Recreates the ref and its checkout after a refused removal."""
    restored = git.run_git("update-ref", f"refs/heads/{branch}", tip)
    if restored.returncode != 0:
        return
    checked_out = git.run_git("checkout", "--quiet", branch, cwd=path)
    if checked_out.returncode == 0:
        die(f"could not remove {path}; restored {branch} for retrying")


def target_matches(raw: str, resolved: str) -> set[tuple[str, str]]:
    """Collects every live or queued entry either spelling of the target names."""
    matches: set[tuple[str, str]] = set()
    for name in (raw, resolved):
        for entry in find_entry(name):
            matches.add((str(entry.path), entry.branch))
        for entry in find_queued_entry(name):
            matches.add((str(entry.path), entry.branch))
    return matches


def still_present(path: Path, branch: str) -> bool:
    """Reports whether the target survived the drain; refuses a leftover branch."""
    if str(path) in {str(entry.path) for entry in git.worktrees()}:
        return True
    if branch and git.ref_exists(f"refs/heads/{branch}"):
        die(
            f"the drain removed {path} but kept {branch}; inspect it, "
            "then delete that branch"
        )
    print(f"worktree-remove: {path} was removed by the drain")
    return False


def parse_arguments(arguments: list[str]) -> tuple[str, bool]:
    """Returns the target and whether confirmation is skipped."""
    target = ""
    no_confirm = False
    for argument in arguments:
        if argument == "--no-confirm":
            no_confirm = True
        elif argument.startswith("-"):
            raise UsageError
        elif target:
            raise UsageError
        else:
            target = argument
    return target, no_confirm


def choose_target(target: str, main: Path) -> tuple[Path, str] | None:
    """Resolves one target, drains queued worktrees, and returns the survivor."""
    # Keep the argument as typed: a directory can carry the name of another
    # worktree's branch, and the resolved path must not hide that match.
    raw_target = target
    resolved_target = resolve_target(target) if target else ""

    matches: set[tuple[str, str]] = set()
    if resolved_target:
        matches = target_matches(raw_target, resolved_target)
        if not matches:
            die(f"no worktree matches '{resolved_target}'")
        if len(matches) > 1:
            die(f"'{resolved_target}' matches more than one worktree")

    drain()

    if not resolved_target:
        return pick_worktree(main)

    # Bind to the match taken before the drain: a second match created by
    # the drain must not turn an ambiguous target into a removal.
    path_str, branch = next(iter(matches))
    path = Path(path_str)
    return None if not still_present(path, branch) else (path, branch)


def queue_self(path: Path, branch: str) -> int:
    """Queues the worktree that contains the running session."""
    if not branch:
        die(
            "detached HEAD; there is no branch to queue. Run this from another "
            "directory, or add --no-confirm to remove it now"
        )
    if branch.startswith("dropped/"):
        print(f"worktree-remove: {branch} is already queued")
        return 0
    tip = git.run_git("rev-parse", "HEAD", cwd=path).stdout.strip()
    write_marker(path, branch, tip)
    renamed = git.run_git("branch", "-m", branch, f"dropped/{branch}")
    if renamed.returncode != 0:
        die(f"could not rename {branch}")
    print(f"worktree-remove: queued {branch} as dropped/{branch}")
    print(
        "worktree-remove: this directory stays until the next worktree-add "
        "or worktree-remove removes it"
    )
    return 0


def remove_target(path: Path, branch: str, no_confirm: bool, main: Path) -> int:
    """Confirms and removes a worktree that does not contain this session."""
    if not no_confirm and not confirm(path, branch):
        return 0

    tip = ""
    if branch:
        tip = git.run_git("rev-parse", "HEAD", cwd=path).stdout.strip()

    remove_now(path, branch, tip)
    print(f"worktree-remove: removed {path}")
    # --no-confirm may have deleted the caller's directory; main always lives.
    os.chdir(main)
    if branch:
        print(f"worktree-remove: deleted {branch}")
    return 0


def run(arguments: list[str]) -> int:
    """Removes, queues or picks one worktree following the documented order."""
    target, no_confirm = parse_arguments(arguments)
    main = git.main_worktree()
    self_path = git.toplevel()

    picked = choose_target(target, main)
    if picked is None:
        return 0
    path, branch = picked

    if path == main:
        die("refusing to remove the main worktree")

    inside = str(self_path) == str(path) or str(self_path).startswith(f"{path}/")
    if inside and not no_confirm:
        return queue_self(path, branch)
    return remove_target(path, branch, no_confirm, main)


def main() -> int:
    """Runs the command and turns refusals into exit statuses."""
    try:
        return run(sys.argv[1:])
    except UsageError:
        print(USAGE, file=sys.stderr)
        return 2
    except (Failure, GitError) as error:
        print(f"worktree-remove: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
