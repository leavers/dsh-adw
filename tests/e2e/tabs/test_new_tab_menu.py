"""The New Tab split button's menu and its connection pages."""

from pathlib import Path
from subprocess import Popen

import pytest
from common.a11y import APP_OBJ
from common.desktop import Desktop, Node, launch_app, press, wait_for, win_action
from common.narration import NarrationCue
from common.target import AppTarget
from e2e.tab_helpers import PAGE, tabs

pytestmark = [
    pytest.mark.domain_tabs,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]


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
    button = desktop.find(browser, "New Tab", "button")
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


def open_recent_menu(desktop: Desktop) -> Node:
    """Open the menu on a built-in tab without repeating workspace onboarding."""
    root = wait_for(desktop.application, "the restarted app")
    win_action(desktop, "open-builtin")
    wait_for(lambda: tabs(desktop, root, PAGE) == 1, "the built-in tab")
    open_menu(desktop, root)
    return root


def recent_remove_buttons(desktop: Desktop, root: Node) -> list[Node]:
    """Return the accessible remove buttons in recent URL order."""
    return [
        node
        for _, node, role, label in desktop.tree(root)
        if role == "button" and label == "Remove from recent"
    ]


def test_recent_url_row_delete_removes_only_target(
    browser: Node, desktop: Desktop, tmp_path: Path, app: Popen[bytes]
) -> None:
    """Remove a single URL in place, then remove the survivor after a restart."""
    assert tabs(desktop, browser) == 1
    desktop.activate("quit", object_path=APP_OBJ)
    wait_for(lambda: app.poll() is not None, "the initial app to quit")
    target = AppTarget.current()
    env = target.prepare_env(tmp_path, need_runtime=True)
    key = (target.app_id, "recent-urls")
    first, second = "http://127.0.0.1:9/", "http://127.0.0.1:10/"
    target.gsettings(env, "set", *key, str([first, second]))

    with launch_app(desktop, env, "recent_delete") as process:
        root = open_recent_menu(desktop)
        wait_for(lambda: desktop.find(root, first, "button"), "first recent URL")
        wait_for(lambda: desktop.find(root, second, "button"), "second recent URL")
        buttons = recent_remove_buttons(desktop, root)
        assert len(buttons) == 2
        desktop.narrate(
            "Remove the first recent connection",
            NarrationCue(target=buttons[0], expect="Only the second address remains"),
        )
        press_node(desktop, buttons[0])
        wait_for(lambda: not desktop.find(root, first, "button"), "first URL removed")
        assert desktop.find(root, second, "button")
        assert len(recent_remove_buttons(desktop, root)) == 1
        assert len(menu_items(desktop, root)) == 3
        assert tabs(desktop, root) == 1
        assert tabs(desktop, root, "Connect to Dsh") == 0
        wait_for(
            lambda: target.gsettings(env, "get", *key) == str([second]),
            "only the second URL saved",
        )
        desktop.activate("quit", object_path=APP_OBJ)
        wait_for(lambda: process.poll() is not None, "the app to quit before restart")

    with launch_app(desktop, env, "recent_delete_restart"):
        root = open_recent_menu(desktop)
        wait_for(lambda: desktop.find(root, second, "button"), "saved recent URL")
        assert not desktop.find(root, first, "button")
        assert desktop.find(root, "Recent")
        (remove,) = recent_remove_buttons(desktop, root)
        desktop.narrate(
            "Remove the last recent connection after restarting",
            NarrationCue(target=remove, expect="The Recent section disappears"),
        )
        press_node(desktop, remove)
        wait_for(lambda: not recent_remove_buttons(desktop, root), "no remove buttons")
        assert not desktop.find(root, second, "button")
        assert not desktop.find(root, "Recent")
        assert len(menu_items(desktop, root)) == 3
        assert tabs(desktop, root) == 1
        assert target.gsettings(env, "get", *key) == "@as []"

        desktop.key(0xFF1B)  # Escape closes the menu before reusing its custom IDs.
        wait_for(lambda: not menu_items(desktop, root), "the menu to close")
        target.gsettings(env, "set", *key, str([first]))
        open_menu(desktop, root)
        wait_for(lambda: desktop.find(root, first, "button"), "recreated recent URL")
        assert len(recent_remove_buttons(desktop, root)) == 1
