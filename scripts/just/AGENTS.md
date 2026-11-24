# just

## 1. Overview

This directory is the Python side of the worktree recipes in the root `justfile`. The package is still named `pageisle_worktree`; the name is historical and does not affect usage. The commands are `worktree-add`, `worktree-remove`, and `worktree-drain`. Usage examples are in [README.md](README.md).

## 2. Conventions

- Work only on local state. Do not decide whether a branch was merged, do not use the network, and do not change remote branches.
- Write drop markers to `<absolute-git-dir>/drop-pending` with `branch=` and `commit=` lines. Keep them out of `.gitignore` and out of the worktree.
- `worktree-drain` skips the caller's own worktree, worktrees without a marker, worktrees whose marker does not match the branch or HEAD, and dirty worktrees. On failure it warns and leaves the worktree in place. Delete the ref before the directory; restore the branch if directory removal fails.
- Exit codes: `0` success, `1` refusal or failure, `2` usage error.

## 3. Layout

- `src/pageisle_worktree/gitutil.py`: Git queries, `Worktree` parsing, and marker reads.
- `add.py` / `remove.py` / `drain.py`: the three entry points. `remove.py` holds most of the logic: target resolution, the y/N prompt, and the queue/delete order.
- `pyproject.toml` and `uv.lock`: the uv project. Run commands through `uv run --locked --project scripts/just ...` from the repository root.

## 4. Checks

This repository does not ship tests for the helper. Exercise a change in a throwaway Git repository with a local bare remote, then run `worktree-add` and `worktree-remove --no-confirm` against it. Do not point those commands at the real project while testing destructive paths.
