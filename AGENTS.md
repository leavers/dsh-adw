# dsh-adw

Linux-only GTK/libadwaita client for DeepSeek Harness.

## Communication

Before any exchange with the user, read [communication.md](.agents/docs/standards/communication.md).

## Overview

This file is the entry point for working in this repository. Read it before changing code, then load the nearest `AGENTS.md` and the standards that apply to the task.

## Documentation layout

This repository uses a tree of `AGENTS.md` files. Read this file first, then the nearest `AGENTS.md` for the directory you change. Each file describes only its own directory and points down; it does not repeat rules from its parent.

`.agents/local/AGENTS.md` is not tracked by Git. If it exists, it takes precedence over this file for the local machine: tool paths, model choices, worktree locations, and personal preferences. Read it before applying the generic rules below.

The tracked standards in `.agents/docs/standards/` apply to every task:

- [Development](.agents/docs/standards/development.md): the default workflow and when to skip steps.
- [Documentation](.agents/docs/standards/doc.md): rules for README, AGENTS, and design docs.
- [Investigation](.agents/docs/standards/investigation.md): how to research a question before designing.
- [Review](.agents/docs/standards/review.md): how to review a fixed snapshot.
- [Spec](.agents/docs/standards/spec.md): when and how to write a design document.
- [AGENTS conventions](.agents/docs/standards/doc-conventions/agents.md): how this file and the files below it are structured.
- [README conventions](.agents/docs/standards/doc-conventions/readme.md): what belongs in the user-facing README.
- [Task brief template](.agents/docs/standards/templates/agent-brief.md), [review request template](.agents/docs/standards/templates/review-request.md), and [spec template](.agents/docs/standards/templates/spec.en.md).

## Project layout

```text
.
├── .agents/
│   ├── docs/standards/   # tracked rules for the team
│   └── local/            # untracked local overrides; highest priority
├── data/                 # desktop entry and app icon installed by the build
├── po/
│   └── native/           # gettext template and Chinese catalog
├── scripts/
│   ├── code-health/      # vendored repository structure checker
│   ├── just/             # Python worktree helper used by the justfile
│   └── i18n.sh           # extract and check native catalogs
├── src/                  # Zig sources and Blueprint templates
├── .gitignore
├── .githooks/            # pre-commit and pre-push Git hooks
├── .worktreeinclude      # local files copied into a new worktree
├── AGENTS.md
├── README.md
├── build.zig
├── build.zig.zon
├── code-health.toml      # repository-specific code-health thresholds
└── justfile
```

The local git config key `gtr.worktrees.dir` points `git gtr` at `../.worktrees/dsh-adw`; set it once per clone with `git config --local gtr.worktrees.dir ../.worktrees/dsh-adw`. `.worktreeinclude` lists the local files copied into a new worktree. [src/AGENTS.md](src/AGENTS.md) lists the source files and the coding rules for them.

## Constraints

- Linux only. Do not add a `src/platform/` split or a non-Linux backend.
- Data lives in `$XDG_DATA_HOME/dsh-adw/data` and cache in `$XDG_CACHE_HOME/dsh-adw`.
- The tray is out of scope. The planned GTK4 StatusNotifierItem work is tracked in the task database.
- Keep the gobject dependency pinned to the version in `build.zig.zon`.
- Do not edit `README.md` without the user's permission; it is user-facing.

## Workflow

Read [development.md](.agents/docs/standards/development.md) before choosing a workflow. The development step is mandatory; investigation, design, review, and release depend on the task.

Design documents and implementation plans default to `.agents/local/docs/plans/<yyyy-mm-dd>.<subject>.md`, which is not tracked. Move a plan to tracked docs only when the user asks.

## Commands

```sh
just build # compile and install into zig-out/
just run # build, then run the installed binary
just clean # remove .zig-cache, zig-out, and zig-pkg
just format # format Zig, Blueprint, Python, TOML, and shell files
just format-check # verify formatting without modifying files
just code-health check # run the repository structure checker
just check-py # lint and type-check the helper packages
just static-check # run Python and Zig static checks
just i18n-update # refresh the gettext template after changing a string
just i18n-check # verify the gettext template and catalogs
zig build test # run the URL unit test
zig fmt --check src build.zig
```

Enable the repository hooks once per clone with `git config core.hooksPath .githooks`.

`just worktree-add`, `just worktree-switch`, and `just worktree-remove` manage worktrees under `../.worktrees/dsh-adw`.

## Documentation maintenance

Update the nearest `AGENTS.md` when a directory's responsibilities or rules change. Update a standards file when the rule changes for the whole project. Keep each file short and link to the detailed document instead of copying it.
