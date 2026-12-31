"""The right-click menu edits the page's text through the shell."""

from subprocess import Popen
from time import sleep

import pytest
from common.desktop import (
    BUTTON_RIGHT,
    COMPOSER,
    Desktop,
    Node,
    open_workspace,
    press,
    wait_for,
    win_action,
)

pytestmark = [
    pytest.mark.domain_webview,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

MENU_ITEMS = 6
UNDO = 0
REDO = 1
COPY = 3


def open_composer(desktop: Desktop, root: Node) -> Node:
    """Type "copy" into a session's composer, with the text selected."""
    win_action(desktop, "open-builtin")
    open_workspace(desktop, root)
    press(desktop, root, COMPOSER, 0xFFE1)
    composer = wait_for(lambda: desktop.find(root, COMPOSER), "the composer")
    type_text(desktop, composer, "copy")
    desktop.chord(ord("a"))
    return composer


def type_text(desktop: Desktop, composer: Node, text: str):
    """Type into the composer and wait for the page to show it."""
    for char in text:
        desktop.key(ord(char))
    wait_for(lambda: text in contents(desktop, composer), f"{text!r} in the composer")


def contents(desktop: Desktop, composer: Node) -> str:
    return desktop.get(composer, "Text.GetText", "ii", 0, -1)


def right_click_composer(desktop: Desktop):
    """Right-click the composer: a session with no messages centres it in the
    page, and WebKit keeps the pre-session layout in its accessible tree, so the
    point is fixed for the test window."""
    desktop.point(700, 470)
    for pressed in (True, False):
        desktop.button(pressed, BUTTON_RIGHT)


def menu_items(desktop: Desktop, root: Node) -> list[Node]:
    """The rows of an open menu, top to bottom."""
    items = [node for _, node, kind, _ in desktop.tree(root) if kind == "menu item"]
    if len(items) != MENU_ITEMS:
        return []
    return sorted(
        items, key=lambda node: desktop.get(node, "Component.GetExtents", "u", 1)[1]
    )


def test_selection_copy_goes_through_the_menu(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    composer = open_composer(desktop, root)
    right_click_composer(desktop)
    wait_for(lambda: menu_items(desktop, root), "the context menu")
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not menu_items(desktop, root), "the menu to close")

    right_click_composer(desktop)
    # Undo, Redo, Cut, Copy, Paste, Select All.
    desktop.click(wait_for(lambda: menu_items(desktop, root), "the context menu")[COPY])
    sleep(0.5)
    desktop.chord(ord("a"))
    desktop.key(0xFF08)  # Backspace
    wait_for(lambda: "copy" not in contents(desktop, composer), "the composer to empty")
    desktop.chord(ord("v"))
    wait_for(lambda: "copy" in contents(desktop, composer), "the copied text to return")

    # Undo reaches the page's own history, the one Ctrl+Z walks.
    desktop.chord(ord("a"))
    desktop.key(0xFF08)  # Backspace
    wait_for(lambda: "copy" not in contents(desktop, composer), "the composer to empty")
    type_text(desktop, composer, "undo")
    right_click_composer(desktop)
    items = wait_for(lambda: menu_items(desktop, root), "the context menu")
    desktop.click(items[UNDO])
    wait_for(
        lambda: "undo" not in contents(desktop, composer), "the undo to reach the page"
    )
    right_click_composer(desktop)
    items = wait_for(lambda: menu_items(desktop, root), "the context menu")
    desktop.click(items[REDO])
    wait_for(
        lambda: "undo" in contents(desktop, composer), "the redo to reach the page"
    )

    # Nothing to offer below the composer, so no menu opens there.
    desktop.point(700, 650)
    for pressed in (True, False):
        desktop.button(pressed, BUTTON_RIGHT)
    sleep(1)
    assert not menu_items(desktop, root)
