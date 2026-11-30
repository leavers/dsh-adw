"""Toggle the window with F11 and restore it again."""

from subprocess import Popen

from desktop import Desktop, wait_for


def window_height(desktop: Desktop, root):
    """Return the height of the app window in physical pixels."""
    node = next(
        (node for _, node, role, _ in desktop.tree(root) if role == "window"), None
    )
    return desktop.get(node, "Component.GetExtents", "u", 1)[3] if node else 0


def test_fullscreen_toggles_the_window(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    windowed = wait_for(lambda: window_height(desktop, root), "the window layout")

    desktop.key(0xFFC8)  # F11
    wait_for(
        lambda: window_height(desktop, root) > windowed, "the window to fill the screen"
    )
    desktop.key(0xFFC8)
    wait_for(lambda: window_height(desktop, root) == windowed, "the window to restore")
