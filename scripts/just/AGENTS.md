# just

## 1. Overview

This directory is the Python side of the root `justfile`. The `just` package has one subpackage per command group; today that is only `just.worktree`, which provides `worktree-add`, `worktree-remove`, and `worktree-drain`. Usage examples are in [README.md](README.md).

## 2. Conventions

- Work only on local state. Do not decide whether a branch was merged, do not use the network, and do not change remote branches.
- `worktree-add` copies `.agents/local`, `.agents/skills`, and `.pi` from the main worktree itself: gtr's copy patterns skip any path with a symlinked component, and these directories hold symlinks into a dotfiles checkout.
- Write drop markers to `<absolute-git-dir>/drop-pending` with `branch=` and `commit=` lines. Keep them out of `.gitignore` and out of the worktree.
- `worktree-drain` skips the caller's own worktree, worktrees without a marker, worktrees whose marker does not match the branch or HEAD, and dirty worktrees. On failure it warns and leaves the worktree in place. Delete the ref before the directory; restore the branch if directory removal fails.
- Exit codes: `0` success, `1` refusal or failure, `2` usage error.

## 3. Layout

- `src/just/__main__.py`: the `argparse` entry point. Define subcommands here and keep their implementations under `src/just/<group>/`.
- `src/just/worktree/gitutil.py`: Git queries, `Worktree` parsing, and marker reads.
- `src/just/worktree/add.py`, `src/just/worktree/remove.py`, and `src/just/worktree/drain.py`: worktree subcommand implementations.
- `pyproject.toml` and `uv.lock`: the uv project. Run subcommands through `uv run --locked --project scripts/just -m just <command>` from the repository root.

## 4. Checks

This repository does not ship tests for the helper. Exercise a change in a throwaway Git repository with a local bare remote, then run `worktree-add` and `worktree-remove --no-confirm` against it. Do not point those commands at the real project while testing destructive paths.
