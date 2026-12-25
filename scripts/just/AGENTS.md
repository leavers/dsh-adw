# scripts/just

## 1. Overview

Modular `just` definitions (`*.just`), the unified `dsh_just` `uv` Python helper project, and lightweight POSIX shell scripts for packaging in Fedora 43 CI.

## 2. Layout

- `pyproject.toml`, `uv.lock`, `.python-version`: the `dsh-just` `uv` project (`requires-python = ">=3.15"`, zero third-party runtime dependencies; `ruff` and `ty` in `dev`).
- `src/dsh_just/`: Python helper package backing `app`, `check`, `format`, `i18n`, `test`, and shared matrix runtime tests (`common/matrix_test.py`, called by `scripts/ci/compat_matrix.py`).
  - `common/`: shared `argparse` builders, command runners (`cli.py`), and the formatter registry (`formatters.py`) shared by `format` and `check::format`.
  - `flatpak_session.sh`: private headless GNOME Shell session runner invoked by `just test::flatpak-smoke`.
  - `manual_session.sh`: container-side POSIX `sh` payload mounted by `just app::run ubuntu|fedora` inside minimal containers that lack Python and `uv`.
- `package/`: pure POSIX `sh` scripts (`build.sh`, `check.sh`, `smoke.sh`) kept free of Python/`uv` for `scripts/ci/fedora.Dockerfile` and `.github/workflows/release.yml`.
- `*.just` modules call `uv run --locked --project scripts/just -m dsh_just <module> <recipe>` except for `package` (POSIX scripts), `worktree` (`uv run --locked worktree-helper` from the root project), and `release` (`release.just` calls `python3 scripts/ci/compat_matrix.py bump`).

## 3. Conventions

- Keep the root `justfile` limited to settings, `mod` declarations, and the default listing recipe.
- In every `*.just` module file, set `set working-directory := "../.."` along with `shell`, `positional-arguments`, `dotenv-load`, and `dotenv-filename := ".agents/local/.env"` so recipes run from the repository root.
- Every public recipe (`<module>::<recipe>`) must accept `*args`, support `-h` / `--help`, and keep a single-line `# <summary>` comment directly above it for `just --list --list-submodules`. The `worktree` module delegates help to `worktree-helper`. All other recipes provide concise usage and examples via `argparse` (or `sh` in `package/`) and handle help before invoking underlying tools.
- Keep `package/` free of `uv` or Python dependencies: `scripts/ci/fedora.Dockerfile` and `.github/workflows/release.yml` build and check packages inside Fedora 43 without `uv`.
- Keep imports under `src/dsh_just/` strictly acyclic (`common` imports only stdlib; modules import `common`).
- Keep `worktree.just` a direct pass-through, including `--` and quoted prompts. Keep `.worktreeinclude` local and untracked. Test changes to these recipes in a disposable Git repository because `add` and `remove` may process pending deletions.
- Format all `.just` files with `just format::just` (`just --fmt` does not recurse into submodules).
