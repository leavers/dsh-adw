set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Create a worktree and start an agent or a shell (--shell).
[unix]
add *args:
    @worktree-helper add "$@"

# Enter a worktree by branch or path, or choose one interactively.
[unix]
switch *args:
    @worktree-helper switch "$@"

# Queue a worktree and branch for deletion (--force deletes immediately from outside).
[unix]
remove *args:
    @worktree-helper remove "$@"

# Delete worktrees previously queued for removal by just worktree::remove.
[unix]
drain *args:
    @worktree-helper drain "$@"
