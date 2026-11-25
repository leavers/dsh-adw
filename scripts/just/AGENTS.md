# just

## Overview

This directory is the Python side of the root `justfile`. The `just` package has one subpackage per command group; today that is only `just.worktree`, which provides `worktree-add`, `worktree-remove`, and `worktree-drain`. Usage examples are in [README.md](README.md).

## Conventions

- Work only on local state. Do not decide whether a branch was merged, do not use the network, and do not change remote branches.
- Write drop markers to `<absolute-git-dir>/drop-pending` with `branch=` and `commit=` lines. Keep them out of `.gitignore` and out of the worktree.
- `worktree-drain` skips the caller's own worktree, worktrees without a marker, worktrees whose marker does not match the branch or HEAD, and dirty worktrees. On failure it warns and leaves the worktree in place. Delete the ref before the directory; restore the branch if directory removal fails.
- Exit codes: `0` success, `1` refusal or failure, `2` usage error.

## Layout

- `src/just/worktree/gitutil.py`: Git queries, `Worktree` parsing, and marker reads.
- `src/just/worktree/add.py` / `remove.py` / `drain.py`: the three entry points. `remove.py` holds most of the logic: target resolution, the y/N prompt, and the queue/delete order.
- Add a new command group as `src/just/<group>/` and point its entry in `[project.scripts]` at `just.<group>.<module>:main`.
- `pyproject.toml` and `uv.lock`: the uv project. Run commands through `uv run --locked --project scripts/just ...` from the repository root.

## Checks

This repository does not ship tests for the helper. Exercise a change in a throwaway Git repository with a local bare remote, then run `worktree-add` and `worktree-remove --no-confirm` against it. Do not point those commands at the real project while testing destructive paths.
