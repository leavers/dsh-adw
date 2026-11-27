"""Exercise the native Preferences dialog from the connection page."""

from subprocess import Popen

from desktop import Desktop, wait_for


def activate(desktop: Desktop, root, name, role=None):
    node = wait_for(lambda: desktop.find(root, name, role), name or role)
    assert desktop.get(node, "Action.DoAction", "i", 0), f"Could not activate {name}"


def test_connection_menu_preferences(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    activate(desktop, root, "View Menu", "toggle button")
    assert not desktop.find(root, "100%")
    # Some GTK versions expose model menu items without an AT-SPI name.
    item = wait_for(
        lambda: (
            desktop.find(root, "Preferences", "menu item")
            or desktop.find(root, "", "menu item")
        ),
        "Preferences item",
    )
    assert desktop.get(item, "Action.DoAction", "i", 0)
    activate(desktop, root, "Use Custom Fonts", "switch")
    wait_for(lambda: desktop.find(root, "Serif"), "serif font row")

    for name in (
        "Open a Fixed Address",
        "Open the Default dsh web",
        "Use the Built-in dsh web",
        "Ask Every Time",
    ):
        wait_for(lambda: desktop.find(root, name, "radio"), name)
    wait_for(desktop.app_active, "dsh-adw to receive keyboard input")
    desktop.key(0xFF1B)  # Escape closes the modal and returns to the setup page.
    wait_for(lambda: not desktop.find(root, "Use Custom Fonts"), "Preferences to close")
