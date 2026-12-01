"""Toggle the window with F11 and restore it again."""

from subprocess import Popen

from desktop import Desktop, Node, press, wait_for


def window_height(desktop: Desktop, root: Node):
    """Return the height of the app window in physical pixels."""
    node = next(
        (node for _, node, role, _ in desktop.tree(root) if role == "window"), None
    )
    return desktop.get(node, "Component.GetExtents", "u", 1)[3] if node else 0


def buttons(desktop: Desktop, root: Node):
    """Return the names of every button the accessibility tree exposes."""
    return {name for _, _, role, name in desktop.tree(root) if "button" in role}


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


def test_fullscreen_hides_the_header_and_swaps_the_close_button(
    desktop: Desktop, app: Popen[bytes]
):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    windowed = wait_for(lambda: window_height(desktop, root), "the window layout")
    assert "Close" in buttons(desktop, root), buttons(desktop, root)

    # The chrome menu only exists once the web view is up, and the popover it
    # opens is what the accessibility tree exposes by its zoom controls.
    press(desktop, root, "Use the Built-in dsh web")
    wait_for(lambda: buttons(desktop, root) >= {"Reload (F5)"}, "the chrome")

    # The popover pins the header open across the switch, so the fullscreen
    # buttons stay reachable while the header bar auto-hides.
    menu = wait_for(lambda: desktop.find(root, "Main Menu", "toggle button"), "menu")
    assert desktop.get(menu, "Action.DoAction", "i", 0), "Could not open the menu"
    wait_for(lambda: "Zoom In" in buttons(desktop, root), "the menu popover")
    # GTK keeps a model item's label inside the widget, so the Fullscreen row has
    # no name of its own; it is the menu's only toggle, and its AT-SPI click
    # action runs the same action the row does.
    toggle = wait_for(
        lambda: desktop.find(root, "", "menu item checkbox"), "the fullscreen item"
    )
    assert desktop.get(toggle, "Action.DoAction", "i", 0), "Could not toggle fullscreen"
    wait_for(
        lambda: window_height(desktop, root) > windowed, "the window to fill the screen"
    )
    wait_for(lambda: "Exit Fullscreen" in buttons(desktop, root), "the exit button")
    assert "Close" not in buttons(desktop, root), "The window controls stay visible"

    desktop.key(0xFF1B)  # Escape closes the popover and lets the header hide.
    wait_for(lambda: not buttons(desktop, root), "the header bar to hide")
    desktop.key(0xFFC8)  # F11 leaves fullscreen while the header is hidden.
    wait_for(lambda: "Close" in buttons(desktop, root), "the window controls to return")
    assert "Exit Fullscreen" not in buttons(desktop, root)
