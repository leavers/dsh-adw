"""Check the project boundary without running Git or an agent in this checkout."""

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


class WorktreeRecipes(unittest.TestCase):
    def test_forward_arguments_and_exit_status_from_repo_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            recipes = root / "scripts/just"
            recipes.mkdir(parents=True)
            (root / "justfile").write_text(
                "mod worktree 'scripts/just/worktree.just'\n"
            )
            shutil.copy(ROOT / "scripts/just/worktree.just", recipes)
            uv = root / "uv"
            uv.write_text('#!/bin/sh\nprintf \'%s\\0\' "$PWD" "$@"\nexit 23\n')
            uv.chmod(0o755)
            shadow = root / "worktree-helper"
            shadow.write_text("#!/bin/sh\nexit 99\n")
            shadow.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}"}
            for action, args in (
                ("add", ["--go", "--", "fix login", "--option", "*", ""]),
                ("switch", ["path with spaces"]),
                ("remove", ["--yes", "feat/example"]),
                ("drain", []),
            ):
                with self.subTest(action=action):
                    result = subprocess.run(
                        ["just", f"worktree::{action}", *args],
                        cwd=recipes,
                        env=env,
                        stdin=subprocess.DEVNULL,
                        capture_output=True,
                    )
                    self.assertEqual(result.returncode, 23, result.stderr)
                    self.assertEqual(
                        result.stdout.decode().split("\0"),
                        [
                            str(root),
                            "run",
                            "--locked",
                            "worktree-helper",
                            action,
                            *args,
                            "",
                        ],
                    )
