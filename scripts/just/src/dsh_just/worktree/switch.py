"""Pick a worktree with fzf and start an interactive shell inside it."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from argparse import Namespace

from ..common.cli import exec_cmd
from . import gitutil as git


def cli(_arguments: Namespace) -> int:
    """Select a worktree with fzf and enter it (or print its path non-interactively)."""
    if shutil.which("fzf") is None:
        print("worktree::switch: fzf is required", file=sys.stderr)
        return 1
    try:
        entries = [str(entry.path) for entry in git.worktrees()]
    except git.GitError as error:
        print(f"worktree::switch: {error}", file=sys.stderr)
        return 1
    chosen = subprocess.run(
        ["fzf", "--prompt=Git worktree> ", "--height=40%", "--reverse"],
        input="\n".join(entries),
        text=True,
        stdout=subprocess.PIPE,
        check=False,
    )
    if chosen.returncode != 0:
        return 0
    directory = chosen.stdout.strip()
    if not directory:
        return 0
    if sys.stdin.isatty():
        os.chdir(directory)
        shell = os.environ.get("SHELL") or "sh"
        exec_cmd([shell, "-i"])
    print(directory)
    return 0
