"""Open the About dialog from the setup menu and with F1."""

from subprocess import Popen

from common.desktop import Desktop, Node, wait_for


def activate(desktop: Desktop, root: Node, role: str, *names: str):
    node = wait_for(
        lambda: next(
            (found for name in names if (found := desktop.find(root, name, role))),
            None,
        ),
        names[0],
    )
    assert desktop.get(node, "Action.DoAction", "i", 0), (
        f"Could not activate {names[0]}"
    )


def test_about_from_menu_and_f1(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    activate(desktop, root, "toggle button", "Main Menu")
    # GTK 4.12-4.24.1 exposes menu-model rows without an AT-SPI name; GTK
    # 4.24.2 restores it. About is the first item in this menu.
    activate(desktop, root, "menu item", "About dsh-adw", "")
    close(desktop, root)

    desktop.key(0xFFBE)  # F1
    wait_for(lambda: desktop.find(root, "Details", "list item"), "About dialog from F1")
    assert desktop.find(root, "Report an Issue", "link")
    close(desktop, root)


def close(desktop: Desktop, root: Node):
    """Dismiss the dialog and wait for it to leave the tree."""
    wait_for(lambda: desktop.find(root, "Credits", "list item"), "About dialog")
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not desktop.find(root, "Credits"), "About dialog to close")
