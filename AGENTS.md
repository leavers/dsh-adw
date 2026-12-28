# dsh-adw

Linux-only GTK/libadwaita client for DeepSeek Harness.

## Overview

This file is the entry point for working in this repository. Read it before changing code, then load `.agents/local/AGENTS.md` (if present) and the nearest `AGENTS.md` for the directory you change.

## Documentation layout

This repository uses a tree of `AGENTS.md` files. Read this file first, then the nearest `AGENTS.md` for the directory you change. Each file describes only its own directory and points down; it does not repeat rules from its parent.

`.agents/local/AGENTS.md` is not tracked by Git. If it exists, it takes precedence over this file for the local machine: tool paths, model choices, worktree locations, and personal preferences. Read it before starting work.

## Project layout

```text
.
├── .agents/
│   ├── local/            # untracked local overrides and preferences; highest priority
│   └── skills/           # untracked personal skills
├── data/                 # desktop entry, metainfo, app icon, and GSettings schema
├── flatpak/              # manifest, npm lock, and generated offline npm sources;
│                         # see flatpak/AGENTS.md
├── .github/
│   └── workflows/        # PR checks, package smoke, E2E image, release gate, and tag release
├── po/
│   └── native/           # gettext template and Chinese catalog
├── scripts/
│   ├── ci/               # everything CI: packaging, the smoke runner, the checks
│   │   ├── build-deb.sh      # write the .deb out of an install tree
│   │   ├── build-rpm.sh      # write the .rpm out of an install tree
│   │   ├── build-pacman.sh   # write the .pkg.tar.zst out of an install tree
│   │   ├── ci-setup.sh       # install what one PR check needs on the runner
│   │   ├── common.sh         # version and architecture mapping shared by the three
│   │   ├── fedora.Dockerfile # the toolchain image the packaging check runs in
│   │   ├── smoke-images.jsonl # distribution images for package smoke runs
│   │   ├── smoke-prepare.sh  # interpreter and test dependencies for the suite
│   │   └── smoke.sh          # install each package on its distribution, run tests/ci/package
│   ├── just/             # modular justfile definitions and helper scripts (see scripts/just/AGENTS.md)
│   ├── i18n.sh           # extract and check native catalogs
│   └── install.sh        # install, uninstall, or purge a release archive under ~/.local
├── src/                  # Zig sources and Blueprint templates
├── tests/                # Python end-to-end tests
├── .gitignore
├── .githooks/            # pre-commit and pre-push Git hooks
├── AGENTS.md
├── README.md
├── LICENSE
├── build.zig
├── build.zig.zon
├── .code-health.toml     # explicit rule selection and repository thresholds
├── .code-health/rules/   # trusted local rule checkout or pinned CI snapshot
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
- The optional system tray is GTK4 only: a session-bus StatusNotifierItem and Canonical DBusMenu exported by `src/session/tray.zig`, shown by the GNOME appindicator extension. Never add a GTK3 tray backend.
- Keep the gobject dependency pinned to the version in `build.zig.zon`.
- The released binary supports libadwaita 1.8 and later. Do not use newer
  Adwaita or GTK symbols without raising the floor in `README.md` and
  `.github/workflows/package-smoke.yml`.
- Release archives are built in the Fedora container from
  `.github/workflows/release-verify.yml` (called by `release-gate.yml` and
  `release.yml`), never on the release runner host, so the binary keeps the
  glibc floor it reports.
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
  the same commit. `release-gate.yml` triggers the full verification pipeline
  (GNOME Shell E2E, Flatpak build + tests, ReleaseSafe `x86_64`/`aarch64`
  packages, `install.sh` tests, and distro smoke matrix) on PRs that bump
  `.version` or carry the `release` label. `release.yml` re-verifies the tag
  artifacts (skipping E2E/Flatpak only when the exact git tree already passed
  them on the merged PR) and creates a **Draft** GitHub Release for manual
  publication. A tag with `-alpha`, `-beta`, or `-rc` publishes a pre-release
  that does not become `latest`; any other tag, including `-post1`, becomes
  the latest.
- Do not edit `README.md` without the user's permission; it is user-facing.
- The signed compatibility matrix lives in `data/compact/matrix.json` (CI failure ledger in `compat/attempted.json`); keep its signature, public-key anchor, and built-in/Flatpak pins aligned (`python3 scripts/ci/compat_matrix.py verify-release`). See `data/compact/README.md`.
- The Flatpak image has its own rules: read [flatpak/AGENTS.md](flatpak/AGENTS.md) before changing the manifest, its npm sources, or any code that branches on `-Dflatpak=true`.
- Test UI, one-off checks included, in the isolated Wayland session under [tests/e2e](tests/e2e/). Avoid Xvfb, `xdotool`, and other X11 tooling: without a window manager, drag and tile behaviour cannot be observed. The exception is a manual usability check: `just app::run --target ubuntu` (or `fedora`) opens one window from a throwaway container on the host compositor; see `just app::run --help` for container isolation details.

## Workflow

Before finishing any code change, pass the project checks: `just check::format`, `just check::static`, `just i18n::check`, and `just check::health check`, plus `just test::e2e` when UI or runtime behavior changes.

Design documents and implementation plans default to `.agents/local/docs/plans/<yyyy-mm-dd>.<subject>.md`, which is not tracked. Move a plan to tracked docs only when the user asks.

## Commands

```sh
just app::build # compile and install into zig-out/
just app::run # build, then run the installed binary
just app::run --target flatpak # build the Flatpak image, install it, then run that
just app::run --target ubuntu # open one window from a throwaway Ubuntu container
just app::run --target fedora --image registry.fedoraproject.org/fedora:45 # another container image
just app::clean # remove .zig-cache, zig-out, zig-pkg, dist, and the Flatpak build trees
just package::build deb [rpm|pacman|all] # build packages into dist/<format>/, in a container when needed
just package::check deb # build, then assert the archives carry the right files
just package::smoke # install each package and render the built-in page; slow
just release::bump-dsh # bump built-in and Flatpak dsh pin from the signed matrix
just test::matrix # run dsh compatibility matrix integration tests
just format::all # format sources, scripts, YAML, the Dockerfiles, and justfiles; requires dockerfmt and pnpm
just check::format # verify formatting without modifying files
just check::health check # run the repository structure checker
just check::py # lint and type-check the helper packages
just check::static # run Python and Zig static checks
just i18n::update # refresh the gettext template after changing a string
just i18n::check # verify the gettext template and catalogs
just test::e2e # run GNOME E2E tests in a headless Wayland session
zig build test # run the URL unit test
zig fmt --check src build.zig
```

Run `just` to list all modules and recipes, and pass `--help` to any `just <module>::<recipe>` for usage and examples.

Enable the repository hooks once per clone with `git config core.hooksPath .githooks`.

`just check::health` authorizes Python code in `.code-health/rules`. Link a trusted rules checkout there and add `.code-health/rules` to `.worktreeinclude` for local development. Keep the engine revision in `pyproject.toml` and the rules revision in the health workflow compatible.

`just worktree::*` uses [worktree-helper](https://github.com/leavers/worktree-helper) pinned in the root `uv.lock`. `just worktree::add --shell feat/my-change` creates a worktree. The optional, ignored `.worktreeinclude` in the invoking checkout lists local files to inherit. Include `.worktreeinclude` itself to pass the rules on to nested worktrees.

`just worktree::remove feat/my-change` queues the directory and its local branch for deletion. `--yes` skips confirmation. A later `add`, `remove`, or `drain` can delete queued trees, including ignored files and unmerged commits. Use `--force` only for intentional immediate removal from outside the target.

## Documentation maintenance

Update the nearest `AGENTS.md` when a directory's responsibilities or rules change, and update this file when a rule changes for the whole project. Keep each file short and link to the detailed document instead of copying it.
