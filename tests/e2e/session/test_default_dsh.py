"""Default dsh web must still support plugins after a worktree is removed."""

import os
from contextlib import ExitStack, chdir
from pathlib import Path

import pytest
from common.compositors import BaseCompositor
from common.desktop import Desktop, launch_app, press, wait_for
from common.dsh_runtime import resolve_host_runtime
from common.services.process import log_tail, spawn

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]


@pytest.mark.parametrize("removed", [False, True])
def test_default_dsh_reuse(desktop: Desktop, tmp_path: Path, removed: bool) -> None:
    """Reuse a live server unless its working directory has been removed."""
    env = BaseCompositor.private_environment(tmp_path, Path(os.environ["E2E_PREFIX"]))
    env["DSH_HOME"] = str(tmp_path / ".dsh")
    env["PATH"] = f"{tmp_path}:{env['PATH']}"
    env["RUNTIME"] = str(resolve_host_runtime())
    dsh = tmp_path / "dsh"
    dsh.write_text(
        '#!/bin/sh\npwd -P >> "$HOME/launches"\nexec "$RUNTIME/node/bin/node" '
        '"$RUNTIME/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js" "$@"\n'
    )
    dsh.chmod(0o700)
    # A literal suffix in a live directory name must not trigger a restart.
    worktree = tmp_path / "worktree (deleted)"
    worktree.mkdir()
    with ExitStack() as stack:
        with chdir(worktree):
            old, log = spawn(stack, "old_dsh", [dsh, "web", "--no-open"], env)
        wait_for(lambda: "dsh web: " in log_tail(log), "original dsh web")
        if removed:
            worktree.rmdir()
        with launch_app(desktop, env, "default_dsh"):
            root = wait_for(desktop.application, "dsh-adw application")
            press(desktop, root, "Open the Default dsh web")
            wait_for(
                lambda: desktop.count(root, "DeepSeek Harness", "window") == 1,
                "the default dsh web page",
            )
            launches = (tmp_path / "launches").read_text().splitlines()
            expected = [worktree, tmp_path] if removed else [worktree]
            assert launches == list(map(str, expected))
            assert old.poll() is None
            desktop.chord(ord("q"))
            wait_for(lambda: not desktop.application(), "dsh-adw to exit cleanly")
