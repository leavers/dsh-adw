# just

根 justfile 的 worktree 配方入口，Python 包 `pageisle_worktree`，命令 `worktree-add` / `worktree-remove` / `worktree-drain`。用法见 [README.md](README.md)。

## 约定

- 只处理本地状态：不判断是否合入 `main`，不访问网络，不改远程分支。
- 标记写在 `<absolute-git-dir>/drop-pending`（`branch=`、`commit=`），不用 `.gitignore`，也不弄脏工作区。
- drain 跳过调用者自己的 worktree、无标记、标记与分支或 HEAD 不符、脏目录；失败只告警并保留现场。先删 ref 再删目录，删除失败时恢复分支。
- 退出码：0 成功、1 拒绝或失败、2 用法错误。

## 结构

- `src/pageisle_worktree/gitutil.py`：git 查询、`Worktree` 解析与标记读取。
- `add.py` / `remove.py` / `drain.py`：三个入口，`remove.py` 是主体（目标解析、y/N 确认、排队与删除顺序）。
- `tests/test_worktree.py`：S1–S26 验收，只在临时仓库内运行，无网络。

## 检查

```bash
just format-py   # all Python projects' ruff format
just check-py    # ruff format --check、ruff check、ty check src、unittest
```

测试直接用 `python -m pageisle_worktree.*` 调入口，不经过 just。
