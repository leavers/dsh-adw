set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Create a worktree from the current local branch without fetching, then start the agent in it.
[unix]
add *args:
    @uv run --locked --project scripts/just -m dsh_just worktree add "$@"

# Pick a worktree with fzf and enter it.
[unix]
switch *args:
    @uv run --locked --project scripts/just -m dsh_just worktree switch "$@"

# Mark a worktree and its local branch for deletion, or remove immediately from outside.
[unix]
remove *args:
    @uv run --locked --project scripts/just -m dsh_just worktree remove "$@"

# Delete worktrees previously queued for removal by just worktree::remove.
[unix]
drain *args:
    @uv run --locked --project scripts/just -m dsh_just worktree drain "$@"
