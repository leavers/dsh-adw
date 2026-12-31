"""Toggle the window with F11 and restore it again."""

from subprocess import Popen

import pytest
from common.desktop import Desktop, Node, press, wait_for

pytestmark = [
    pytest.mark.domain_window,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]


def window_height(desktop: Desktop, root: Node):
    """Return the height of the app window in physical pixels."""
    node = next(
        (node for _, node, role, _ in desktop.tree(root) if role == "window"), None
    )
    return desktop.get(node, "Component.GetExtents", "u", 1)[3] if node else 0


def buttons(desktop: Desktop, root: Node):
    """Return the names of every button the accessibility tree exposes."""
    return {name for _, _, role, name in desktop.tree(root) if "button" in role}


def test_fullscreen_toggle_and_auto_hide_header(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    windowed = wait_for(lambda: window_height(desktop, root), "the window layout")
    assert "Close" in buttons(desktop, root), buttons(desktop, root)

    desktop.key(0xFFC8)  # F11 enters fullscreen and restores on a second press.
    wait_for(
        lambda: window_height(desktop, root) > windowed, "the window to fill the screen"
    )
    desktop.key(0xFFC8)
    wait_for(lambda: window_height(desktop, root) == windowed, "the window to restore")

    # The chrome menu only exists once the web view is up, and the popover it
    # opens is what the accessibility tree exposes by its zoom controls.
    press(desktop, root, "Use the Built-in dsh web")
    wait_for(lambda: buttons(desktop, root) >= {"New Tab"}, "the chrome")

    # The popover pins the header open across the switch, so the fullscreen
    # buttons stay reachable while the header bar auto-hides.
    menu = wait_for(lambda: desktop.find(root, "Main Menu", "toggle button"), "menu")
    assert desktop.get(menu, "Action.DoAction", "i", 0), "Could not open the menu"
    wait_for(lambda: "Zoom In" in buttons(desktop, root), "the menu popover")
    # GTK 4.12-4.24.1 exposes menu-model rows without an AT-SPI name; GTK
    # 4.24.2 restores it. Prefer the named toggle and fall back to the unnamed
    # one, which is the menu's only checkbox. Activating it closes the popover,
    # which releases the header bar to auto-hide.
    toggle = wait_for(
        lambda: (
            desktop.find(root, "Fullscreen", "menu item checkbox")
            or desktop.find(root, "", "menu item checkbox")
        ),
        "the fullscreen item",
    )
    assert desktop.get(toggle, "Action.DoAction", "i", 0), "Could not toggle fullscreen"
    wait_for(
        lambda: window_height(desktop, root) > windowed, "the window to fill the screen"
    )
    wait_for(lambda: not buttons(desktop, root), "the header bar to hide")

    # Moving the pointer into the header's hot zone reveals the bar, which
    # carries the exit button in place of the window controls.
    left, top = desktop.origin()
    desktop.point(left + 640, top + 2)
    wait_for(lambda: "Exit Fullscreen" in buttons(desktop, root), "the exit button")
    assert "Close" not in buttons(desktop, root), "The window controls stay visible"
    exit_button = desktop.find(root, "Exit Fullscreen", "button")
    menu = desktop.find(root, "Main Menu", "toggle button")
    exit_x, _, _, _ = desktop.get(exit_button, "Component.GetExtents", "u", 1)
    menu_x, _, _, _ = desktop.get(menu, "Component.GetExtents", "u", 1)
    assert exit_x > menu_x, f"the exit button is not last: {exit_x} vs {menu_x}"

    desktop.point(left + 640, top + 500)  # Leaving the edge hides it again.
    wait_for(lambda: not buttons(desktop, root), "the header bar to hide")
    desktop.key(0xFFC8)  # F11 leaves fullscreen while the header is hidden.
    wait_for(lambda: "Close" in buttons(desktop, root), "the window controls to return")
    assert "Exit Fullscreen" not in buttons(desktop, root)
