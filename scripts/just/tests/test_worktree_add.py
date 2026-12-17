"""Unit tests for `dsh_just.worktree.add` local file linking."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from dsh_just.worktree import add


def _make_pair(tmp: str) -> tuple[Path, Path]:
    root = Path(tmp)
    main = root / "main"
    worktree = root / "wt"
    main.mkdir()
    worktree.mkdir()
    return main, worktree


class WorktreeAddTests(unittest.TestCase):
    def test_link_local_files_symlinks_existing_kata_configs_without_overwriting(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, worktree = _make_pair(tmp)

            kata_toml = main / ".kata.toml"
            kata_toml.write_text('[project]\nname = "dsh-adw"\n', encoding="utf-8")
            (worktree / ".kata.local.toml").write_text("existing\n", encoding="utf-8")
            (main / ".kata.local.toml").write_text("main\n", encoding="utf-8")

            with patch.object(add.git, "main_worktree", return_value=main):
                add.link_local_files(worktree)

            linked = worktree / ".kata.toml"
            self.assertTrue(linked.is_symlink())
            self.assertEqual(linked.resolve(), kata_toml.resolve())
            self.assertFalse((worktree / ".kata.local.toml").is_symlink())
            self.assertEqual(
                (worktree / ".kata.local.toml").read_text(encoding="utf-8"),
                "existing\n",
            )

    def test_link_local_files_skips_missing_sources(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, worktree = _make_pair(tmp)

            with patch.object(add.git, "main_worktree", return_value=main):
                add.link_local_files(worktree)

            self.assertFalse((worktree / ".kata.toml").exists())
            self.assertFalse((worktree / ".kata.local.toml").exists())


if __name__ == "__main__":
    unittest.main()
