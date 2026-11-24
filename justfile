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
