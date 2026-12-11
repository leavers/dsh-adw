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
- [GTK review](.agents/docs/standards/gtk-review.md): UI, Blueprint, and Zig GObject review checklist and automation criteria.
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
├── data/                 # desktop entry, metainfo, app icon, and GSettings schema
├── flatpak/              # manifest, npm lock, and generated offline npm sources;
│                         # see flatpak/AGENTS.md
├── .github/
│   └── workflows/        # release on a version tag, PR checks, package smoke test, packaging image
├── ci/                  # everything CI: packaging, the smoke suite, the checks
│   ├── build-deb.sh      # write the .deb out of an install tree
│   ├── build-rpm.sh      # write the .rpm out of an install tree
│   ├── build-pacman.sh   # write the .pkg.tar.zst out of an install tree
│   ├── ci-setup.sh       # install what one PR check needs on the runner
│   ├── common.sh         # version and architecture mapping shared by the three
│   ├── fedora.Dockerfile # the toolchain image the packaging check runs in
│   ├── manual.md         # what to look at in `just try`, and its known limits
│   ├── manual-session.sh # open one window from a throwaway distribution container
│   ├── smoke/            # pytest suite: the installed app renders its web page
│   ├── smoke-prepare.sh  # interpreter and test dependencies for the suite
│   └── smoke.sh          # install each package on its distribution, run the suite
├── po/
│   └── native/           # gettext template and Chinese catalog
├── scripts/
│   ├── code-health/      # vendored repository structure checker
│   ├── just/             # Python worktree helper used by the justfile
│   ├── i18n.sh           # extract and check native catalogs
│   └── install.sh        # install, uninstall, or purge a release archive under ~/.local
├── src/                  # Zig sources and Blueprint templates
├── tests/                # Python end-to-end tests
├── .gitignore
├── .githooks/            # pre-commit and pre-push Git hooks
├── .worktreeinclude      # local files copied into a new worktree
├── AGENTS.md
├── README.md
├── LICENSE
├── build.zig
├── build.zig.zon
├── code-health.toml      # repository-specific code-health thresholds
├── justfile
├── package.json          # local-only dev dependencies and biome config
├── pnpm-lock.yaml
├── pnpm-workspace.yaml
├── pyproject.toml        # Python test tooling and dependencies
└── uv.lock
```

## Constraints

- Linux only. Do not add a `src/platform/` split or a non-Linux backend.
- Data lives in `$XDG_DATA_HOME/dsh-adw/data` and cache in `$XDG_CACHE_HOME/dsh-adw`.
- The optional system tray is GTK4 only: a session-bus StatusNotifierItem and Canonical DBusMenu exported by `src/tray.zig`, shown by the GNOME appindicator extension. Never add a GTK3 tray backend.
- Keep the gobject dependency pinned to the version in `build.zig.zon`.
- The released binary supports libadwaita 1.8 and later. Do not use newer
  Adwaita or GTK symbols without raising the floor in `README.md` and
  `.github/workflows/package-smoke.yml`.
- Release archives are built in the Fedora container from
  `.github/workflows/release.yml`, never on the release runner host, so the
  binary keeps the glibc floor it reports.
- Release builds pin `-Dcpu=baseline` and `-Doptimize=ReleaseSafe`: the runner
  CPU would otherwise leak AVX-512 into the binary, and a Debug build is not
  for users.
- `scripts/install.sh` picks between `DSH_ADW_LAYOUT=tree` (a self-contained
  tree) and `xdg` (a real binary in `bin/`, data under `share/`). Any code
  that derives the install prefix from `/proc/self/exe` must work for both, so
  the executable is never a symlink in the `xdg` layout.
- The same script removes an install: `--uninstall` deletes every file it
  wrote, `--purge` also deletes `$XDG_DATA_HOME/dsh-adw` and
  `$XDG_CACHE_HOME/dsh-adw`. Both honour `DSH_ADW_LAYOUT` and
  `DSH_ADW_PREFIX`, so they must stay in step with the install paths, and
  they never touch dconf: the settings are the user's.
- A release tag must match `.version` in `build.zig.zon`, and both change in
  the same commit. The release workflow fails when they disagree. A tag with
  `-alpha`, `-beta`, or `-rc` in it publishes a pre-release that does not
  become `latest`; any other tag, including `-post1`, becomes the latest.
- Do not edit `README.md` without the user's permission; it is user-facing.
- The Flatpak image has its own rules: read [flatpak/AGENTS.md](flatpak/AGENTS.md) before changing the manifest, its npm sources, or any code that branches on `-Dflatpak=true`.
- Test UI, one-off checks included, in the isolated Wayland session under [tests/e2e](tests/e2e/). Avoid Xvfb, `xdotool`, and other X11 tooling: without a window manager, drag and tile behaviour cannot be observed. The exception is a manual usability check: `just try` opens one window from a throwaway container on the host compositor, and [ci/manual.md](ci/manual.md) lists what to look at.

## Workflow

Read [development.md](.agents/docs/standards/development.md) before choosing a workflow. The development step is mandatory; investigation, design, review, and release depend on the task.

Design documents and implementation plans default to `.agents/local/docs/plans/<yyyy-mm-dd>.<subject>.md`, which is not tracked. Move a plan to tracked docs only when the user asks.

## Commands

```sh
just build # compile and install into zig-out/
just run # build, then run the installed binary
just run --target flatpak # build the Flatpak image, install it, then run that
just package deb [rpm|pacman|all] # build the packages into dist/<format>/, in a container when the host lacks the tool
just package-check deb # build, then assert the archives carry the right files
just package-smoke # install each package and render the built-in page; slow
just try # open one window from a throwaway Ubuntu container; see ci/manual.md
just try fedora --image registry.fedoraproject.org/fedora:45 # another image
just clean # remove .zig-cache, zig-out, zig-pkg, dist, and the Flatpak build trees
just format # format sources, scripts, YAML, the Dockerfiles, and the justfile; requires dockerfmt and pnpm
just format-check # verify the same files without modifying them
just code-health check # run the repository structure checker
just check-py # lint and type-check the helper packages
just static-check # run Python and Zig static checks
just i18n-update # refresh the gettext template after changing a string
just i18n-check # verify the gettext template and catalogs
zig build test # run the URL unit test
zig fmt --check src build.zig
```

Enable the repository hooks once per clone with `git config core.hooksPath .githooks`.

`just worktree-remove feat/my-change` queues a worktree and its local branch for deletion. Removal happens on a later run, so the current directory survives the command.

## Documentation maintenance

Update the nearest `AGENTS.md` when a directory's responsibilities or rules change. Update a standards file when the rule changes for the whole project. Keep each file short and link to the detailed document instead of copying it.
