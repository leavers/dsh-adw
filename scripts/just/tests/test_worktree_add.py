"""Unit tests for `dsh_just.worktree.add` arguments and local file linking."""

from __future__ import annotations

import io
import tempfile
import unittest
from argparse import Namespace
from contextlib import redirect_stderr
from pathlib import Path
from unittest.mock import patch

from dsh_just.worktree import add, parse_add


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

    def test_worktree_path_maps_slash_and_honors_config(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main = Path(tmp) / "repo"
            main.mkdir()
            with (
                patch.object(add.git, "main_worktree", return_value=main),
                patch.object(
                    add.git,
                    "run_git",
                    return_value=add.subprocess.CompletedProcess(
                        ["git"], 0, "../.worktrees/custom\n", ""
                    ),
                ),
            ):
                self.assertEqual(
                    add.worktree_path("feat/sync-models"),
                    (
                        Path(tmp) / ".worktrees" / "custom" / "feat-sync-models"
                    ).resolve(),
                )

    def test_copy_local_dirs_preserves_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, worktree = _make_pair(tmp)
            shared = Path(tmp) / "shared-models.md"
            shared.write_text("# models\n", encoding="utf-8")
            refs = main / ".agents" / "local" / "references"
            refs.mkdir(parents=True)
            (refs / "models.md").symlink_to(shared)

            with patch.object(add.git, "main_worktree", return_value=main):
                add.copy_local_dirs(worktree)

            copied = worktree / ".agents" / "local" / "references" / "models.md"
            self.assertTrue(copied.is_symlink())
            self.assertEqual(copied.resolve(), shared.resolve())


class WorktreeAddArgumentTests(unittest.TestCase):
    def test_branch_name_is_one_argument(self) -> None:
        self.assertEqual(parse_add(["feat/x"]).subject, "feat/x")

    def test_separator_joins_the_prompt(self) -> None:
        """Everything after `--` becomes the single prompt argument."""
        parsed = parse_add(["--", "fix", "--login", "redirect"])
        self.assertEqual(parsed.subject, "fix --login redirect")

    def test_separator_keeps_a_dashed_prompt(self) -> None:
        parsed = parse_add(["--", "- fix login"])
        self.assertEqual(parsed.subject, "- fix login")

    def test_shell_skips_the_agent(self) -> None:
        self.assertTrue(parse_add(["feat/x", "--shell"]).shell)
        self.assertFalse(parse_add(["feat/x"]).shell)

    def test_unknown_flag_is_a_usage_error(self) -> None:
        with self.assertRaises(SystemExit):
            parse_add(["feat/x", "--nope"])

    def test_shell_and_go_contradict_each_other(self) -> None:
        arguments = Namespace(
            subject="fix/x", go=True, shell=True, harness="", model="", effort=""
        )
        stderr = io.StringIO()
        with redirect_stderr(stderr):
            self.assertEqual(add.run(arguments), 2)
        self.assertIn("--go and --shell contradict each other", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
