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
├── data/                 # desktop entry, metainfo, app icon, and GSettings schema
├── flatpak/              # manifest, npm lock, and generated offline npm sources
├── .github/
│   └── workflows/        # release on a version tag, runtime compatibility
├── po/
│   └── native/           # gettext template and Chinese catalog
├── scripts/
│   ├── code-health/      # vendored repository structure checker
│   ├── just/             # Python worktree helper used by the justfile
│   ├── i18n.sh           # extract and check native catalogs
│   └── install.sh        # install a release archive into ~/.local/opt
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
├── pyproject.toml        # Python test tooling and dependencies
└── uv.lock
```

## Constraints

- Linux only. Do not add a `src/platform/` split or a non-Linux backend.
- Data lives in `$XDG_DATA_HOME/dsh-adw/data` and cache in `$XDG_CACHE_HOME/dsh-adw`.
- The optional system tray is GTK4 only: a session-bus StatusNotifierItem and Canonical DBusMenu exported by `src/tray.zig`, shown by the GNOME appindicator extension. Never add a GTK3 tray backend.
- Keep the gobject dependency pinned to the version in `build.zig.zon`.
- The released binary supports libadwaita 1.7 and later. Do not use newer
  Adwaita or GTK symbols without raising the floor in `README.md` and
  `.github/workflows/compat.yml`.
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
- A release tag must match `.version` in `build.zig.zon`, and both change in
  the same commit. The release workflow fails when they disagree. A tag with
  `-alpha`, `-beta`, or `-rc` in it publishes a pre-release that does not
  become `latest`; any other tag, including `-post1`, becomes the latest.
- Do not edit `README.md` without the user's permission; it is user-facing.
- `flatpak/io.github.leavers.dsh-adw.yml` builds a Flatpak bundle from `org.gnome.Platform//49`; every build and run dependency lives in the manifest. The image ships Node.js and dsh under `/app/lib/dsh-adw/runtime`, so the code must keep the download path working for the plain tarball. `-Dflatpak=true` is set only by that manifest and decides both facts at compile time: the sandbox hides the host `dsh`, and the image ships a runtime. `just static-check` compiles that branch. Inside the image a copy under the data directory wins over `/app`, which is how `dsh` upgrades without a new release.
- The manifest grants no filesystem access. "Open the Default dsh web" therefore needs `flatpak override --user --filesystem=~/.dsh io.github.leavers.dsh-adw` from the user; until then it stays greyed out with that command as its hint. Once granted, the image's own runtime runs against the host `~/.dsh` on a port from 13080–13179 — never 3080, which is `dsh web`'s own default and often taken. An already running server is reused by reading the URL back from the daemon log, because `/proc` inside the sandbox cannot see it. Never add this grant to `finish-args`. Nothing is submitted to Flathub yet.
- Regenerate `flatpak/node-sources.json` after changing the dsh version: `uv tool install flatpak-node-generator` then `flatpak-node-generator npm -o flatpak/node-sources.json flatpak/package-lock.json`. `flatpak/package.json` must keep a `name` field or the generator fails.
- Build the image with one command from `flatpak/`. The builder app only maps the system installation, so `FLATPAK_USER_DIR` must be exported inside the same shell as `flatpak-builder`, or it fails with `org.gnome.Sdk/x86_64/49 not installed`.

  ```sh
  flatpak run --command=sh org.flatpak.Builder -c "export FLATPAK_USER_DIR=~/.local/share/flatpak && cd $PWD && flatpak-builder --user --install --force-clean build-dir io.github.leavers.dsh-adw.yml"
  ```

  Delete `flatpak/build-dir` (about 1.4 GB) afterwards; `just format-check` walks the tree and stalls on it.
- Test UI, one-off checks included, in the isolated Wayland session under [tests/e2e](tests/e2e/). Avoid Xvfb, `xdotool`, and other X11 tooling: without a window manager, drag and tile behaviour cannot be observed.

## Workflow

Read [development.md](.agents/docs/standards/development.md) before choosing a workflow. The development step is mandatory; investigation, design, review, and release depend on the task.

Design documents and implementation plans default to `.agents/local/docs/plans/<yyyy-mm-dd>.<subject>.md`, which is not tracked. Move a plan to tracked docs only when the user asks.

## Commands

```sh
just build # compile and install into zig-out/
just run # build, then run the installed binary
just clean # remove .zig-cache, zig-out, and zig-pkg
just format # format sources, scripts, and the E2E Dockerfile; requires dockerfmt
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
