"""A tab's context menu keeps the auto-hiding header bar on screen."""

from time import sleep

from common.desktop import Desktop, Node, wait_for

HIDE_HEADER = "Hide the Header Bar"
NEW_TAB = "New Tab (Ctrl+T)"


def menu_items(desktop: Desktop, root: Node) -> list[Node]:
    """The rows of an open menu, top to bottom."""
    items = [node for _, node, kind, _ in desktop.tree(root) if kind == "menu item"]
    return sorted(
        items, key=lambda node: desktop.get(node, "Component.GetExtents", "u", 1)[1]
    )


def extents(desktop: Desktop, node: Node) -> tuple[int, int, int, int]:
    """Return an element's position and size on the desktop."""
    x, y, width, height = desktop.get(node, "Component.GetExtents", "u", 1)
    return x, y, width, height


def test_tab_menu_keeps_a_hidden_header_revealed(desktop: Desktop, browser: Node):
    """The menu's own anchor must not move while the menu is open."""
    desktop.activate("preferences")
    wait_for(lambda: desktop.find(browser, HIDE_HEADER), "the hide-header row")
    assert desktop.do_action(browser, HIDE_HEADER), "Could not hide the header bar"
    desktop.key(0xFF1B)  # Escape closes the dialog, which returns the focus.

    left, top = desktop.origin()
    desktop.point(left + 640, top + 400)
    wait_for(lambda: not desktop.find(browser, NEW_TAB), "the header bar to hide")

    desktop.point(left + 640, top + 2)  # The top edge's hot zone reveals it.
    tab = wait_for(
        lambda: next(
            (node for _, node, role, _ in desktop.tree(browser) if role == "tab"), None
        ),
        "a tab",
    )
    desktop.right_click(tab)
    items = wait_for(lambda: menu_items(desktop, browser), "the tab context menu")
    before = [extents(desktop, item) for item in items]

    # Moving onto the menu leaves the window for the menu's own surface, which
    # must keep the header where it is: a hidden header slides the tab bar, the
    # menu's anchor, up and drags the menu along with it.
    x, y, width, height = before[0]
    desktop.point(x + width // 2, y + height // 2)
    sleep(1)
    assert desktop.find(browser, NEW_TAB), "the header bar hid under the menu"
    assert [extents(desktop, item) for item in menu_items(desktop, browser)] == before

    desktop.key(0xFF1B)  # Escape closes the menu.
    wait_for(lambda: not menu_items(desktop, browser), "the menu to close")
    desktop.point(left + 640, top + 401)
    wait_for(lambda: not desktop.find(browser, NEW_TAB), "the header bar to hide again")
