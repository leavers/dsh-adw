"""Tab window actions, cycling, menu actions, and overview grid."""

from subprocess import Popen

from common.desktop import Desktop, Node, wait_for, win_action

from .helpers import CONTROL, PAGE, SHIFT, activate, chord, tabs, window_title


def test_new_tab_action_opens_a_tab(browser: Node, desktop: Desktop):
    """win.new-tab duplicates the current tab, so both tabs show the page."""
    assert tabs(desktop, browser, PAGE) == 1
    win_action(desktop, "new-tab")
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "a duplicated tab")


def test_close_current_view_action_closes_a_tab(browser: Node, desktop: Desktop):
    """Closing one of two tabs leaves the window and the other tab alone."""
    win_action(desktop, "new-tab")
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    win_action(desktop, "close-current-view")
    wait_for(lambda: tabs(desktop, browser) == 1, "the tab to close")
    assert desktop.count(browser, role="window") == 1, "the window closed too"


def test_closing_the_last_tab_closes_the_window(
    desktop: Desktop, app: Popen[bytes], browser: Node
):
    """The last tab takes the window with it."""
    assert app.poll() is None
    win_action(desktop, "close-current-view")
    wait_for(lambda: desktop.count(browser, role="window") == 0, "the window to close")
    wait_for(lambda: app.poll() is not None, "the process to exit")


def test_restore_tab_action_restores_the_closed_tab(browser: Node, desktop: Desktop):
    """The closed tab's URI comes back in a tab of its own."""
    win_action(desktop, "new-tab")
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    win_action(desktop, "close-current-view")
    wait_for(lambda: tabs(desktop, browser) == 1, "the tab to close")
    win_action(desktop, "restore-tab")
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "the restored tab")


def test_ctrl_tab_cycles_through_the_tabs(browser: Node, desktop: Desktop):
    """Ctrl+Tab and Ctrl+Shift+Tab still cycle GTK tabs (handled by AdwTabView)."""
    activate(desktop, "load-uri", ("s", "data:text/html,<title>Second</title>"))
    wait_for(lambda: tabs(desktop, browser, "Second") == 1, "a tab titled Second")
    assert wait_for(
        lambda: window_title(desktop, browser) == "Second", "Second's title"
    )
    chord(desktop, 0xFF09, CONTROL)  # Ctrl+Tab wraps to the first tab.
    wait_for(lambda: window_title(desktop, browser) == PAGE, "the first tab's title")
    chord(desktop, 0xFF09, CONTROL, SHIFT)  # Ctrl+Shift+Tab wraps back.
    wait_for(lambda: window_title(desktop, browser) == "Second", "Second's title again")


def test_move_tab_to_new_window_opens_the_browser(browser: Node, desktop: Desktop):
    """The menu entry moves the tab into a window that needs no connection."""
    win_action(desktop, "new-tab")
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    activate(desktop, "tab-move-new-window")
    wait_for(lambda: desktop.count(browser, role="window") == 2, "a second window")
    # The moved tab keeps its page, so each window shows one tab of it.
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "one tab per window")
    assert desktop.count(browser, role="window") == 2, "the window count changed"


def test_tab_menu_moves_and_closes_tabs(browser: Node, desktop: Desktop):
    """The context menu's entries reorder and close tabs without a pointer."""
    win_action(desktop, "new-tab")
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")

    activate(desktop, "tab-move-left")
    activate(desktop, "tab-move-right")
    assert tabs(desktop, browser) == 2, "moving a tab must not change the count"

    activate(desktop, "close-other-tabs")
    wait_for(lambda: tabs(desktop, browser) == 1, "the other tab to close")
    assert desktop.count(browser, role="window") == 1, "the window closed too"


def test_overview_button_opens_the_tab_grid(browser: Node, desktop: Desktop):
    """The header bar button shows the grid of open tabs."""
    assert tabs(desktop, browser) == 1
    activate(desktop, "open-tab-overview")
    wait_for(
        lambda: desktop.count(browser, "New Tab") >= 1,
        "the overview's own new-tab button",
    )
