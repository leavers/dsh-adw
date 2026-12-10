"""The right-click menu edits the page's text through the shell."""

from subprocess import Popen
from time import sleep

from desktop import BUTTON_RIGHT, COMPOSER, Desktop, Node, press, wait_for

MENU_ITEMS = 6
COPY = 3


def open_composer(desktop: Desktop, root: Node) -> Node:
    """Type "copy" into a session's composer, with the text selected."""
    press(desktop, root, "Use the Built-in dsh web")
    press(desktop, root, "Choose workspace")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    press(desktop, root, COMPOSER, 0xFFE1)
    composer = wait_for(lambda: desktop.find(root, COMPOSER), "the composer")
    for char in "copy":
        desktop.key(ord(char))
    desktop.chord(ord("a"))
    return composer


def text(desktop: Desktop, composer: Node) -> str:
    return desktop.get(composer, "Text.GetText", "ii", 0, -1)


def test_selection_copy_goes_through_the_menu(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    composer = open_composer(desktop, root)
    # A session with no messages centres the composer in the page, and WebKit
    # keeps the pre-session layout in its accessible tree, so the point is
    # fixed for the test window.
    desktop.point(700, 470)
    desktop.button(True, BUTTON_RIGHT)
    desktop.button(False, BUTTON_RIGHT)

    def menu_items() -> list[Node]:
        items = [node for _, node, kind, _ in desktop.tree(root) if kind == "menu item"]
        return items if len(items) == MENU_ITEMS else []

    wait_for(menu_items, "the context menu")
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not menu_items(), "the menu to close")
    desktop.button(True, BUTTON_RIGHT)
    desktop.button(False, BUTTON_RIGHT)
    items = wait_for(menu_items, "the context menu")
    items.sort(key=lambda node: desktop.get(node, "Component.GetExtents", "u", 1)[1])
    # Undo, Redo, Cut, Copy, Paste, Select All.
    desktop.click(items[COPY])
    sleep(0.5)
    desktop.chord(ord("a"))
    desktop.key(0xFF08)  # Backspace
    wait_for(lambda: "copy" not in text(desktop, composer), "the composer to empty")
    desktop.chord(ord("v"))
    wait_for(lambda: "copy" in text(desktop, composer), "the copied text to return")
    # Nothing to offer below the composer, so no menu opens there.
    desktop.point(700, 650)
    desktop.button(True, BUTTON_RIGHT)
    desktop.button(False, BUTTON_RIGHT)
    sleep(1)
    assert not menu_items()
