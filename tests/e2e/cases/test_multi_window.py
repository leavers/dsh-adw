"""Two windows share one dsh web; closing one leaves the other working."""

import os
from pathlib import Path
from subprocess import Popen

import pytest
from desktop import COMPOSER, Desktop, Node, call, press, transcript, wait_for


def activate(desktop: Desktop, name: str):
    """Activate a window action the way the chrome menu does."""
    endpoint = (
        "io.github.leavers.dsh-adw",
        "/io/github/leavers/dsh_adw/window/1",
        "org.gtk.Actions",
    )
    call(desktop.session, endpoint, "Activate", "sava{sv}", name, [], {})


def test_new_window_action_asks_for_a_connection(desktop: Desktop, app: Popen[bytes]):
    """A second window ignores the startup choice and shows the connection page."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    activate(desktop, "new-window")
    wait_for(lambda: desktop.count(root, role="window") == 2, "a second window")
    wait_for(
        lambda: desktop.find(root, "Use the Built-in dsh web"),
        "the connection page of the second window",
    )


def answered(desktop: Desktop, root: Node):
    """Whether the chat shows the provider error, i.e. the server replied."""
    return any("MISSING_CREDENTIAL" in text for text in transcript(desktop, root))


def test_second_window_shares_the_server(
    monkeypatch: pytest.MonkeyPatch,
    desktop: Desktop,
    app: Popen[bytes],
    tmp_path: Path,
):
    """A new window reuses the running server, and closing it keeps that server."""
    # The connection choice must survive into the second process.
    monkeypatch.setenv("GSETTINGS_BACKEND", "keyfile")
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    press(desktop, root, "Use the Built-in dsh web")
    # Remember the choice so the next window connects to the same server.
    press(desktop, root, "Set as Default", 0x20)
    press(desktop, root, "Choose workspace")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    wait_for(lambda: desktop.count(root, COMPOSER) == 1, "the first window")

    prefix = Path(os.environ["E2E_PREFIX"])
    env = os.environ | {
        "HOME": str(tmp_path),
        "XDG_DATA_HOME": str(tmp_path / "data"),
        "XDG_CONFIG_HOME": str(tmp_path / "config"),
        "XDG_CACHE_HOME": str(tmp_path / "cache"),
        "GSETTINGS_SCHEMA_DIR": str(prefix / "share/glib-2.0/schemas"),
    }
    second = Popen([prefix / "bin/dsh-adw", "--new-window"], env=env)
    try:
        wait_for(lambda: desktop.count(root, role="window") == 2, "a second window")
        # The saved connection is built-in, so the new window reuses the running
        # server: it loads the same page instead of the connection list.
        wait_for(
            lambda: desktop.count(root, "DeepSeek Harness", "window") == 2,
            "both windows to load",
        )

        # The new window has focus: close it. No dialog may appear, because the
        # first window still holds the server.
        desktop.chord(ord("w"))
        wait_for(lambda: desktop.count(root, role="window") == 1, "one window left")
        assert app.poll() is None, "the first window died with the second one"
        assert desktop.count(root, COMPOSER) == 1, "page lost"

        press(desktop, root, COMPOSER, 0xFFE1)
        for char in "Hello":
            desktop.key(ord(char))
        press(desktop, root, "Send message")
        wait_for(
            lambda: answered(desktop, root),
            "the shared server to answer the remaining window",
        )
    finally:
        if second.poll() is None:
            second.kill()
