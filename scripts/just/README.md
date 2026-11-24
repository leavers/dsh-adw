# just

根 `justfile` 里 worktree 相关配方的实现。

## 用法

```bash
just worktree-add feat/my-change              # 按分支名建 worktree 并进入
just worktree-add "修复登录页的布局问题"      # 按自然语言命名分支并启动 agent
just worktree-add "修复登录页的布局问题" --go # 同时把这句作为 agent 的第一条消息
just worktree-remove feat/my-change       # 确认后删除 worktree 和本地分支
just worktree-remove feat/my-change --no-confirm   # 不提问，立即删除
```

- `worktree-add` 从当前本地分支建 worktree，不 fetch。在交互终端里，参数是分支名时进入 subshell，是自然语言时直接启动 agent CLI；非交互时只打印路径或 `cd ... && <agent>` 命令。
- 在当前 worktree 里执行 `worktree-remove` 不会立刻删掉自己，而是排队；下次 add/remove 前统一回收，也可以加 `--no-confirm` 当场删。
- agent CLI 在 `.agents/local/.env` 配置（`AGENT_HARNESS`、`AGENT_MODEL`、`AGENT_EFFORT`），单个命令可用 `--harness claude|codex|pi`、`--model`、`--effort` 覆盖。

退出码：0 成功，1 拒绝或失败，2 用法错误。
