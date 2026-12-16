"""Unit tests for `dsh_just.worktree.remove` deferral and `--no-confirm` behavior."""

from __future__ import annotations

import unittest
from pathlib import Path
from unittest.mock import patch

from dsh_just.worktree import remove


class WorktreeRemoveTests(unittest.TestCase):
    def test_run_routes_inside_to_queue_and_outside_to_remove_target(self) -> None:
        main = Path("/repo")
        target = Path("/repo/.worktrees/feat-x")
        cases = (
            (target, False, True),
            (target, True, True),
            (main, False, False),
            (main, True, False),
        )

        for toplevel, no_confirm, expect_queue in cases:
            with self.subTest(toplevel=toplevel, no_confirm=no_confirm):
                with (
                    patch.object(remove.git, "main_worktree", return_value=main),
                    patch.object(remove.git, "toplevel", return_value=toplevel),
                    patch.object(
                        remove, "choose_target", return_value=(target, "feat/x")
                    ),
                    patch.object(remove, "queue_self", return_value=0) as queue_mock,
                    patch.object(
                        remove, "remove_target", return_value=0
                    ) as remove_mock,
                ):
                    rc = remove.run("feat/x", no_confirm=no_confirm)

                self.assertEqual(rc, 0)
                if expect_queue:
                    queue_mock.assert_called_once_with(target, "feat/x")
                    remove_mock.assert_not_called()
                else:
                    queue_mock.assert_not_called()
                    remove_mock.assert_called_once_with(
                        target, "feat/x", no_confirm, main
                    )

    def test_remove_target_skips_prompt_only_when_no_confirm(self) -> None:
        main = Path("/repo")
        target = Path("/repo/.worktrees/feat-x")

        with (
            patch.object(remove, "confirm", return_value=False) as confirm_mock,
            patch.object(remove, "remove_now") as remove_now_mock,
        ):
            rc = remove.remove_target(target, "feat/x", no_confirm=False, main=main)

        self.assertEqual(rc, 0)
        confirm_mock.assert_called_once_with(target, "feat/x")
        remove_now_mock.assert_not_called()

        with (
            patch.object(remove, "confirm") as confirm_mock,
            patch.object(remove.git, "run_git") as run_git_mock,
            patch.object(remove, "remove_now") as remove_now_mock,
            patch.object(remove.os, "chdir") as chdir_mock,
        ):
            run_git_mock.return_value.stdout = "deadbeef\n"
            rc = remove.remove_target(target, "feat/x", no_confirm=True, main=main)

        self.assertEqual(rc, 0)
        confirm_mock.assert_not_called()
        remove_now_mock.assert_called_once_with(target, "feat/x", "deadbeef")
        chdir_mock.assert_called_once_with(main)


if __name__ == "__main__":
    unittest.main()
