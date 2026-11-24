set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"

forward := '"$@"'

# List root commands.
[default]
default:
    @just --list

# Build the native binary into zig-out/bin.
build:
    zig build

# Example: just worktree-add feat/my-change
# Example: just worktree-add "修复登录页的布局问题"
# Create a worktree from the current local branch without fetching, then enter it.
[unix]
worktree-add *args:
    uv run --locked --project scripts/just worktree-add {{ forward }}

# Pick a worktree with fzf and enter it.
[unix]
worktree-switch:
    #!/bin/sh
    set -eu
    command -v fzf >/dev/null || { echo "worktree-switch needs fzf" >&2; exit 1; }
    dir=$(git worktree list --porcelain | sed -n 's/^worktree //p' | fzf --prompt='Git worktree> ' --height=40% --reverse) || exit 0
    [ -n "$dir" ] || exit 0
    if [ -t 0 ]; then
        cd "$dir"
        exec "${SHELL:-sh}" -i
    fi
    printf '%s\n' "$dir"

# Example: just worktree-remove feat/my-change
# Remove a worktree and its local branch after one y/N confirmation.
[unix]
worktree-remove *args:
    uv run --locked --project scripts/just worktree-remove {{ forward }}

# Format Zig, Blueprint, Python, TOML, and shell sources.
[linux]
[parallel]
format: format-zig format-blp format-py format-toml format-sh

# Format all Zig sources.
format-zig:
    zig fmt --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude scripts/just/.venv .

# Format GTK Blueprint UI files.
format-blp:
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format --fix

# Format the worktree helper's Python sources.
format-py:
    uv run --locked --directory scripts/just ruff format

# Format the worktree helper's Python project file.
format-toml:
    tombi format --offline scripts/just/pyproject.toml

# Format the i18n extraction script.
format-sh:
    shfmt -w -i 2 -ci scripts/i18n.sh

# Extract messages and merge them into the native catalogs.
i18n-update:
    sh scripts/i18n.sh update

# Verify the template and catalogs are current and well formed.
i18n-check:
    sh scripts/i18n.sh check
