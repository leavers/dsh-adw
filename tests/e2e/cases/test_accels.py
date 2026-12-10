"""Keyboard accelerators reach the window actions the chrome menu shows."""

from subprocess import Popen

from desktop import Desktop, wait_for


def test_ctrl_n_opens_a_window(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    desktop.chord(0x6E)  # Ctrl+N
    wait_for(lambda: desktop.count(root, role="window") == 2, "a second window")


def test_ctrl_comma_opens_preferences(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    desktop.chord(0x2C)  # Ctrl+comma
    wait_for(lambda: desktop.find(root, "Fonts"), "the preferences dialog")


def test_ctrl_question_opens_shortcuts(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    desktop.chord(0x3F)  # Ctrl+?
    wait_for(
        lambda: desktop.find(root, "Reload Bypassing Cache"), "the shortcuts dialog"
    )
    # The accelerators come from the actions, not from a list of our own.
    assert desktop.find(root, "Ctrl+N"), "the accelerator of win.new-window"
    desktop.key(0xFF1B)  # Escape
    wait_for(
        lambda: not desktop.find(root, "Reload Bypassing Cache"),
        "the dialog to close",
    )
