"""Recover a user-installed dsh web after its process exits unexpectedly."""

import os
import signal
from contextlib import suppress
from pathlib import Path

import pytest
from common.a11y import APP_OBJ, wait_for
from common.desktop import Desktop, launch_app
from common.dsh_runtime import resolve_host_runtime
from common.marks import compositor, requires
from common.target import AppTarget

from .helpers import ci_env, gsettings, joined_transcript


def interrupt_child(home: Path, pid: int, parent: int | None = None) -> None:
    """Verify ownership even if the app crashed and its CLI was reparented."""
    fd = os.pidfd_open(pid)
    try:
        proc = Path(f"/proc/{pid}")
        if b"HOME=" + os.fsencode(home) not in (proc / "environ").read_bytes().split(
            b"\0"
        ):
            return
        if parent is not None:
            assert f"PPid:\t{parent}" in (proc / "status").read_text().splitlines()
        signal.pidfd_send_signal(fd, signal.SIGKILL)
    finally:
        os.close(fd)


def cleanup_children(home: Path) -> None:
    """Run after the shutdown assertion, including when the application died early."""
    pids = home / "dsh-pids"
    if pids.exists():
        for pid in pids.read_text().splitlines():
            with suppress(ProcessLookupError, FileNotFoundError):
                interrupt_child(home, int(pid))


def reconnect(desktop: Desktop, home: Path, parent: int) -> None:
    """Use the original tab to open a workspace created during the outage."""
    pids = home / "dsh-pids"
    wait_for(
        pids.is_file,
        "user CLI launch (existing dsh web takes priority, try --sandbox bwrap)",
        timeout=10,
    )
    root = wait_for(desktop.application, "dsh-adw application")
    notice = wait_for(lambda: desktop.find(root, "Continue"), "initial dsh page")
    tab = wait_for(lambda: desktop.find(root, "DeepSeek Harness", "tab"), "dsh tab")
    first = int(pids.read_text())
    interrupt_child(home, first, parent)
    wait_for(lambda: desktop.find(root, "Reconnect", "button"), "outage", 5)
    assert int(pids.read_text()) == first
    (home / "after-outage").mkdir()
    assert desktop.do_action(root, "Reconnect")
    # The banner changes before WebKit replaces the old document.
    wait_for(
        lambda: (new := desktop.find(root, "Continue")) and new != notice,
        "replacement dsh page",
    )
    wait_for(lambda: not desktop.find(root, "Reconnect", "button"), "banner dismissal")
    assert desktop.do_action(root, "Continue")
    started = wait_for(lambda: desktop.find(root, "Get started"), "onboarding")
    assert desktop.do_action(started, "Close")
    for label in ("Choose workspace", "after-outage", "Open"):
        wait_for(lambda name=label: desktop.do_action(root, name), label)
    wait_for(lambda: not desktop.find(root, "Open"), "workspace picker to close")
    wait_for(
        lambda: "after-outage" in joined_transcript(desktop.access, root),
        "selected workspace in the new document",
    )
    assert [node for _, node, role, _ in desktop.tree(root) if role == "tab"] == [tab]


@compositor("mutter")
@requires("a11y")
@pytest.mark.skipif(
    AppTarget.current().is_flatpak,
    reason="host user-dsh CLI is structurally hidden inside the Flatpak sandbox",
)
def test_user_dsh_reconnect(
    desktop: Desktop, tmp_path: Path, request: pytest.FixtureRequest
) -> None:
    """Restart the real CLI once, then verify app shutdown reaps its replacement."""
    (tmp_path / ".dsh").mkdir()
    command = tmp_path / ".local/bin/dsh"
    command.parent.mkdir(parents=True)
    # The cached npm installation has no bin links. Record the PID before exec.
    command.write_text(
        '#!/bin/sh\necho "$$" >> "$HOME/dsh-pids"\n'
        'exec "$E2E_RUNTIME/node/bin/node" '
        '"$E2E_RUNTIME/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js" "$@"\n'
    )
    command.chmod(0o700)
    env = ci_env(tmp_path, {"E2E_RUNTIME": str(resolve_host_runtime())})
    env.pop("DSH_HOME", None)
    env.pop("DEEPSEEK_API_KEY", None)
    schema = "io.github.leavers.dsh-adw"
    gsettings(env, "set", schema, "user-dsh-path", str(command))
    gsettings(env, "set", schema, "default-mode", "user-dsh")
    request.addfinalizer(lambda: cleanup_children(tmp_path))
    with launch_app(desktop, env, "user_dsh") as app:
        try:
            reconnect(desktop, tmp_path, app.pid)
        finally:
            if app.poll() is None:
                desktop.activate("quit", object_path=APP_OBJ)
                app.wait(timeout=8)
        assert app.returncode == 0
        original, replacement = (tmp_path / "dsh-pids").read_text().splitlines()
        assert original != replacement
        assert not Path(f"/proc/{replacement}").exists()
