"""The New Tab split button's menu and its connection pages."""

from pathlib import Path

from common.desktop import Desktop, Node, press, wait_for
from common.target import AppTarget

from .helpers import PAGE, tabs


def press_node(desktop: Desktop, node: Node) -> None:
    """Invoke the first accessible action on a node."""
    assert desktop.get(node, "Action.DoAction", "i", 0)


def menu_items(desktop: Desktop, root: Node) -> list[Node]:
    """Return the open menu's rows in display order."""
    return [node for _, node, role, _ in desktop.tree(root) if role == "menu item"]


def open_menu(desktop: Desktop, root: Node) -> None:
    """Open the New Tab button's dropdown menu."""
    dropdown = desktop.find(root, "Open a Connection", "toggle button")
    assert dropdown is not None, "the dropdown part of the New Tab button"
    press_node(desktop, dropdown)
    # GTK 4.12-4.24.1 exposes menu-model rows without an AT-SPI name.
    wait_for(lambda: len(menu_items(desktop, root)) == 3, "the tab menu")


def activate_menu_item(desktop: Desktop, root: Node, name: str, index: int) -> None:
    """Activate a menu row by name, falling back to display order on old GTK."""
    node = desktop.find(root, name, "menu item") or menu_items(desktop, root)[index]
    assert desktop.get(node, "Action.DoAction", "i", 0), f"the {name} menu item"


def test_main_new_tab_button_copies_the_active_source(browser: Node, desktop: Desktop):
    """The main button still duplicates the active tab's dsh source."""
    button = desktop.find(browser, "New Tab (Ctrl+T)", "button")
    assert button is not None
    press_node(desktop, button)
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "a duplicated tab")


def test_dropdown_other_converts_in_place_without_leaving_an_extra_tab(
    browser: Node, desktop: Desktop
):
    """Other opens the shared connection chooser and connects inside that tab."""
    assert tabs(desktop, browser, PAGE) == 1
    open_menu(desktop, browser)
    activate_menu_item(desktop, browser, "Other", 2)
    wait_for(
        lambda: tabs(desktop, browser, "Connect to Dsh") == 1,
        "a Connect to Dsh tab",
    )
    assert tabs(desktop, browser) == 2

    wait_for(lambda: desktop.find(browser, "Use the Built-in dsh web"), "chooser")
    press(desktop, browser, "Use the Built-in dsh web")
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "the connected tab")
    assert tabs(desktop, browser) == 2, "the connect tab was replaced in place"


def test_dropdown_lists_recent_urls_as_custom_menu_rows(
    browser: Node, desktop: Desktop, tmp_path: Path
):
    """Recent URLs live in their own menu-model section with full-URL rows."""
    url = "http://127.0.0.1:9/"
    target = AppTarget.current()
    env = target.prepare_env(tmp_path)
    target.gsettings(
        env, "set", "io.github.leavers.dsh-adw", "recent-urls", f"['{url}']"
    )
    open_menu(desktop, browser)
    recent = wait_for(lambda: desktop.find(browser, url, "button"), "recent URL row")
    assert recent is not None
