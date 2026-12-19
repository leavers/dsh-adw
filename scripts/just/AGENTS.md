# scripts/just

## 1. Overview

Modular `just` definitions (`*.just`), the unified `dsh_just` `uv` Python helper project, and lightweight POSIX shell scripts for packaging in Fedora 43 CI.

## 2. Layout

- `pyproject.toml`, `uv.lock`, `.python-version`: the `dsh-just` `uv` project (`requires-python = ">=3.15"`, zero third-party runtime dependencies; `ruff` and `ty` in `dev`).
- `src/dsh_just/`: Python helper package backing `app`, `check`, `format`, `i18n`, `test`, and `worktree`.
  - `common/`: shared `argparse` builders, command runners (`cli.py`), and the formatter registry (`formatters.py`) shared by `format` and `check::format`.
  - `flatpak_session.sh`: private headless GNOME Shell session runner invoked by `just test::flatpak-smoke`.
  - `manual_session.sh`: container-side POSIX `sh` payload mounted by `just app::run ubuntu|fedora` inside minimal containers that lack Python and `uv`.
  - `worktree/`: worktree management (`add`, `switch`, `remove`, `drain`). `add` starts an agent by default and enters a subshell with `--shell`; arguments after `--` join into one value, so a task prompt may contain options.
- `package/`: pure POSIX `sh` scripts (`build.sh`, `check.sh`, `smoke.sh`) kept free of Python/`uv` for `scripts/ci/fedora.Dockerfile` and `.github/workflows/release.yml`.
- `*.just`: module files (`app.just`, `check.just`, `format.just`, `i18n.just`, `package.just`, `test.just`, `worktree.just`) delegating to `uv run --locked --project scripts/just -m dsh_just <module> <recipe>` (or `scripts/just/package/*.sh` for `package`).

## 3. Conventions

- Keep the root `justfile` limited to settings, `mod` declarations, and the default listing recipe.
- In every `*.just` module file, set `set working-directory := "../.."` along with `shell`, `positional-arguments`, `dotenv-load`, and `dotenv-filename := ".agents/local/.env"` so recipes run from the repository root.
- Every public recipe (`<module>::<recipe>`) must accept `*args`, support `-h` / `--help` with concise usage and examples via `argparse` (or `sh` in `package/`), never passing `--help` raw to underlying CLIs, and keep a single-line `# <summary>` comment directly above it for `just --list --list-submodules`.
- Keep `package/` free of `uv` or Python dependencies: `scripts/ci/fedora.Dockerfile` and `.github/workflows/release.yml` build and check packages inside Fedora 43 without `uv`.
- Keep imports under `src/dsh_just/` strictly acyclic (`common` imports only stdlib; modules import `common`).
- Worktree safety invariants: `worktree::add` branches from local HEAD without fetching; `worktree::remove` inside the target worktree renames the branch to `dropped/<name>` with a `drop-pending` marker instead of deleting the running directory, and `worktree::drain` cleans it later from outside.
- Format all `.just` files with `just format::just` (`just --fmt` does not recurse into submodules).
