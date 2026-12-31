"""Pinning tabs to the left and keeping them across Close Other Tabs."""

import pytest
from common.desktop import Desktop, Node, wait_for, win_action
from e2e.tab_helpers import CONTROL, PAGE, chord, tabs, window_title

from .test_connect_transfer import open_page

pytestmark = [
    pytest.mark.domain_tabs,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]


def tab_x(desktop: Desktop, node: Node) -> int:
    """Return a tab's left edge in window coordinates."""
    return desktop.get(node, "Component.GetExtents", "u", 1)[0]


def pinned_tab(desktop: Desktop, root: Node) -> Node | None:
    """Return a pinned tab, which libadwaita exposes without a title."""
    return next(
        (
            node
            for _, node, role, name in desktop.tree(root)
            if role == "tab" and not name
        ),
        None,
    )


def page_panels(desktop: Desktop, root: Node, title: str) -> int:
    """Count a page's tab panel, which keeps its title even when pinned."""
    return desktop.count(root, title, role="tab panel")


def open_tab(desktop: Desktop, root: Node, title: str) -> None:
    """Open a titled page as a new selected tab."""
    open_page(desktop, root, 1, title)


def assert_pinned_left(desktop: Desktop, root: Node, title: str) -> None:
    """Wait until the tab is pinned at the front and keep its page title."""

    def at_front() -> bool:
        pinned = pinned_tab(desktop, root)
        first = desktop.find(root, PAGE, "tab")
        return (
            pinned is not None
            and first is not None
            and tab_x(desktop, pinned) < tab_x(desktop, first)
        )

    wait_for(at_front, "the pinned tab at the front")
    wait_for(lambda: page_panels(desktop, root, title) == 1, f"the {title} panel")
    assert window_title(desktop, root) == title


def pin_menu_item(desktop: Desktop, root: Node) -> Node:
    """Find the Pin Tab row (menu-model rows may lack a name on old GTK)."""

    def find_item() -> Node | None:
        by_name = desktop.find(root, "Pin Tab")
        if by_name is not None:
            return by_name
        rows = [
            node
            for _, node, role, _ in desktop.tree(root)
            if role.startswith("menu item")
        ]
        return rows[5] if len(rows) == 8 else None

    return wait_for(find_item, "the Pin Tab menu item")


def close_from_first_tab(desktop: Desktop, root: Node, title: str) -> None:
    """Make an unpinned tab closable by Close Other Tabs from the first tab."""
    wait_for(lambda: tabs(desktop, root, title) == 1, f"the unpinned {title} tab")
    chord(desktop, 0xFF09, CONTROL)
    wait_for(lambda: window_title(desktop, root) == PAGE, "the first tab selected")
    win_action(desktop, "close-other-tabs")
    wait_for(lambda: tabs(desktop, root) == 1, "the unpinned tab to close")
    wait_for(lambda: page_panels(desktop, root, title) == 0, "the tab panel to close")


def test_pin_moves_a_tab_left_and_unpin_restores_close_other_tabs(
    browser: Node, desktop: Desktop
):
    """Pinning reorders the tab; unpinning lets Close Other Tabs close it again."""
    open_tab(desktop, browser, "Second")
    assert tabs(desktop, browser) == 2
    assert tab_x(
        desktop, wait_for(lambda: desktop.find(browser, PAGE, "tab"), PAGE)
    ) < tab_x(
        desktop, wait_for(lambda: desktop.find(browser, "Second", "tab"), "Second")
    )

    win_action(desktop, "pin-tab")
    assert_pinned_left(desktop, browser, "Second")

    win_action(desktop, "pin-tab")
    close_from_first_tab(desktop, browser, "Second")
    assert tabs(desktop, browser, PAGE) == 1


def test_tab_menu_pins_and_unpins_a_tab(browser: Node, desktop: Desktop):
    """The tab context menu's Pin Tab entry toggles pinning."""
    open_tab(desktop, browser, "Second")
    second = wait_for(lambda: desktop.find(browser, "Second", "tab"), "Second tab")
    desktop.right_click(second)
    item = pin_menu_item(desktop, browser)
    assert desktop.get(item, "Action.DoAction", "i", 0), "the Pin Tab menu item"
    assert_pinned_left(desktop, browser, "Second")

    pinned = wait_for(lambda: pinned_tab(desktop, browser), "the pinned tab")
    desktop.right_click(pinned)
    item = pin_menu_item(desktop, browser)
    assert desktop.get(item, "Action.DoAction", "i", 0), "the Pin Tab menu item"
    close_from_first_tab(desktop, browser, "Second")


def test_close_other_tabs_keeps_pinned_tabs_and_a_pinned_target(
    browser: Node, desktop: Desktop
):
    """Closing from a pinned tab keeps every pinned tab and closes the rest."""
    open_tab(desktop, browser, "Pinned")
    win_action(desktop, "pin-tab")
    open_tab(desktop, browser, "AlsoPinned")
    win_action(desktop, "pin-tab")
    open_tab(desktop, browser, "Target")
    open_tab(desktop, browser, "Extra")
    wait_for(lambda: tabs(desktop, browser) == 5, "five tabs")
    assert window_title(desktop, browser) == "Extra"

    chord(desktop, 0xFF09, CONTROL)
    wait_for(lambda: window_title(desktop, browser) == "Pinned", "the pinned tab")
    win_action(desktop, "close-other-tabs")
    wait_for(lambda: tabs(desktop, browser) == 2, "only pinned tabs remaining")
    assert page_panels(desktop, browser, "Pinned") == 1
    assert page_panels(desktop, browser, "AlsoPinned") == 1
    assert page_panels(desktop, browser, "Target") == 0
    assert page_panels(desktop, browser, "Extra") == 0
    assert page_panels(desktop, browser, PAGE) == 0


def test_close_other_tabs_keeps_pinned_tabs_and_an_unpinned_target(
    browser: Node, desktop: Desktop
):
    """Closing from an unpinned tab keeps that tab alongside every pinned tab."""
    open_tab(desktop, browser, "Pinned")
    win_action(desktop, "pin-tab")
    open_tab(desktop, browser, "Target")
    open_tab(desktop, browser, "Extra")
    wait_for(lambda: tabs(desktop, browser) == 4, "four tabs")
    assert window_title(desktop, browser) == "Extra"

    win_action(desktop, "close-other-tabs")
    wait_for(lambda: tabs(desktop, browser) == 2, "the unpinned tabs to close")
    assert page_panels(desktop, browser, "Pinned") == 1
    assert page_panels(desktop, browser, "Extra") == 1
    assert page_panels(desktop, browser, "Target") == 0
    assert page_panels(desktop, browser, PAGE) == 0
