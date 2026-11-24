# just

Implementation of the worktree recipes in the root `justfile`.

## Usage

```bash
just worktree-add feat/my-change              # create a worktree from the branch name and start the agent
just worktree-add "fix the login page layout" # name a branch from natural language and start an agent
just worktree-add "fix the login page layout" --go # also send the text as the agent's first message
just worktree-remove feat/my-change            # confirm, then remove the worktree and local branch
just worktree-remove feat/my-change --no-confirm # remove without asking
```

- `worktree-add` creates a worktree from the current local branch and does not fetch. In an interactive terminal it enters the worktree and starts the agent CLI, whether the argument is a branch name or natural language. Without a terminal it prints the path or a `cd ... && <agent>` command. A branch name only adds `--go`'s text when the argument is a prompt.
- Running `worktree-remove` inside the target worktree queues the removal instead of deleting the current directory. The next add or remove drains the queue; `--no-confirm` removes it immediately.
- The agent CLI is configured in `.agents/local/.env` with `AGENT_HARNESS`, `AGENT_MODEL`, and `AGENT_EFFORT`. One command can override them with `--harness claude|codex|pi`, `--model`, and `--effort`.

Exit codes: `0` success, `1` refusal or failure, `2` usage error.
