"""Tabs: the shortcuts, the context menu, and the window that outlives them."""

import subprocess
from subprocess import Popen
from time import sleep

import pytest
from desktop import COMPOSER, Desktop, Node, call, press, wait_for

BUTTON_LAYOUT = "org.gnome.desktop.wm.preferences"
F11 = 0xFFC8
CONTROL = 0xFFE3
SHIFT = 0xFFE5
PAGE = "DeepSeek Harness"


def activate(desktop: Desktop, name: str, *args: tuple[str, object]):
    """Activate a window action the way the header bar buttons do."""
    endpoint = (
        "io.github.leavers.dsh-adw",
        "/io/github/leavers/dsh_adw/window/1",
        "org.gtk.Actions",
    )
    call(desktop.session, endpoint, "Activate", "sava{sv}", name, list(args), {})


def set_button_layout(value: str):
    """Move the window buttons to one side through the session's GSettings."""
    subprocess.run(
        ["gsettings", "set", BUTTON_LAYOUT, "button-layout", value], check=True
    )


def chord(desktop: Desktop, keysym: int, *modifiers: int):
    """Press a key while holding every modifier, which `Desktop.chord` cannot."""
    for modifier in modifiers:
        desktop.notify("NotifyKeyboardKeysym", "ub", modifier, True)
    try:
        desktop.key(keysym)
    finally:
        for modifier in reversed(modifiers):
            desktop.notify("NotifyKeyboardKeysym", "ub", modifier, False)


def tabs(desktop: Desktop, root: Node, name: str | None = None) -> int:
    """Count the tabs the accessibility tree exposes."""
    return desktop.count(root, name, role="tab")


def window_title(desktop: Desktop, root: Node) -> str:
    """Return the title of the only window, which follows the selected tab."""
    for _, _, role, name in desktop.tree(root):
        if role == "window":
            return name
    return ""


def window_count(desktop: Desktop) -> int:
    """Count the dsh-adw windows Mutter reports.

    The accessibility tree keeps reporting a closed window's node, so the
    window list is the compositor's truth.
    """
    return int(
        desktop.eval(
            "(() => { const ws = global.workspace_manager.get_active_workspace();"
            " return ws.list_windows(); })()"
            ".filter(w => w && w.wm_class).length"
        )
    )


def drag(
    desktop: Desktop, source: tuple[int, int], target: tuple[int, int], steps: int = 12
):
    """Drag from one desktop point to another with the real pointer."""
    x, y = source
    tx, ty = target
    desktop.point(x, y)
    sleep(0.4)
    desktop.button(True)
    sleep(0.2)
    for step in range(1, steps + 1):
        desktop.point(x + (tx - x) * step // steps, y + (ty - y) * step // steps)
        sleep(0.05)
    sleep(0.3)
    desktop.button(False)
    sleep(1.5)


def tab_boxes(desktop: Desktop, root: Node) -> list[tuple[int, int]]:
    """Every tab's x and y in tree order, which is the tab order."""
    return [
        desktop.get(node, "Component.GetExtents", "u", 1)[:2]
        for _, node, role, _ in desktop.tree(root)
        if role == "tab"
    ]


def wheel(desktop: Desktop, steps: int, shift: bool = False):
    """Scroll the pointer wheel, optionally with Shift held."""
    if shift:
        desktop.notify("NotifyKeyboardKeysym", "ub", SHIFT, True)
    try:
        desktop.notify("NotifyPointerAxisDiscrete", "ui", 0, steps)
        sleep(0.6)
    finally:
        if shift:
            desktop.notify("NotifyKeyboardKeysym", "ub", SHIFT, False)


def connected(desktop: Desktop) -> Node:
    """Open the built-in dsh web and return the application node."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    press(desktop, root, "Use the Built-in dsh web")
    press(desktop, root, "Choose workspace")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    wait_for(lambda: desktop.count(root, COMPOSER) == 1, "the first tab")
    return root


@pytest.fixture
def browser(desktop: Desktop, app: Popen[bytes]):
    """Yield the application node of a window that shows the browser."""
    assert app.poll() is None
    yield connected(desktop)


def test_ctrl_t_opens_a_tab(browser: Node, desktop: Desktop):
    """Ctrl+T duplicates the current tab, so both tabs show the same page."""
    assert tabs(desktop, browser, PAGE) == 1
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "a duplicated tab")


def test_ctrl_w_closes_a_tab_and_keeps_the_window(browser: Node, desktop: Desktop):
    """Closing one of two tabs leaves the window and the other tab alone."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    desktop.chord(ord("w"))
    wait_for(lambda: tabs(desktop, browser) == 1, "the tab to close")
    assert desktop.count(browser, role="window") == 1, "the window closed too"


def test_closing_the_last_tab_closes_the_window(
    desktop: Desktop, app: Popen[bytes], browser: Node
):
    """The last tab takes the window with it."""
    assert app.poll() is None
    desktop.chord(ord("w"))
    wait_for(lambda: desktop.count(browser, role="window") == 0, "the window to close")
    wait_for(lambda: app.poll() is not None, "the process to exit")


def test_ctrl_shift_t_restores_the_closed_tab(browser: Node, desktop: Desktop):
    """The closed tab's URI comes back in a tab of its own."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    desktop.chord(ord("w"))
    wait_for(lambda: tabs(desktop, browser) == 1, "the tab to close")
    chord(desktop, ord("t"), CONTROL, SHIFT)
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "the restored tab")


def test_ctrl_tab_cycles_through_the_tabs(browser: Node, desktop: Desktop):
    """Ctrl+Tab and Ctrl+Shift+Tab move the selection, wrapping at either end."""
    activate(desktop, "load-uri", ("s", "data:text/html,<title>Second</title>"))
    wait_for(lambda: tabs(desktop, browser, "Second") == 1, "a tab titled Second")
    # The window title follows the selected tab, so it shows which tab is up.
    assert wait_for(
        lambda: window_title(desktop, browser) == "Second", "Second's title"
    )
    chord(desktop, 0xFF09, CONTROL)  # Ctrl+Tab wraps to the first tab.
    wait_for(lambda: window_title(desktop, browser) == PAGE, "the first tab's title")
    chord(desktop, 0xFF09, CONTROL, SHIFT)  # Ctrl+Shift+Tab wraps back.
    wait_for(lambda: window_title(desktop, browser) == "Second", "Second's title again")


def test_move_tab_to_new_window_opens_the_browser(browser: Node, desktop: Desktop):
    """The menu entry moves the tab into a window that needs no connection."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    activate(desktop, "tab-move-new-window")
    wait_for(lambda: desktop.count(browser, role="window") == 2, "a second window")
    # The moved tab keeps its page, so each window shows one tab of it.
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "one tab per window")
    assert desktop.count(browser, role="window") == 2, "the window count changed"


def test_tab_menu_moves_and_closes_tabs(browser: Node, desktop: Desktop):
    """The context menu's entries reorder and close tabs without a pointer."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")

    activate(desktop, "tab-move-left")
    activate(desktop, "tab-move-right")
    assert tabs(desktop, browser) == 2, "moving a tab must not change the count"

    activate(desktop, "close-other-tabs")
    wait_for(lambda: tabs(desktop, browser) == 1, "the other tab to close")
    assert desktop.count(browser, role="window") == 1, "the window closed too"


def shrink(desktop: Desktop, rect: tuple[int, int, int, int]):
    """Leave bare desktop around the window, which a tear-off needs."""
    x, y, width, height = rect
    desktop.eval(
        "(() => { const ws = global.workspace_manager.get_active_workspace();"
        f" return ws.list_windows().map(w => {{ w.unmaximize();"
        f" w.move_resize_frame(false, {x}, {y}, {width}, {height});"
        " return 'ok'; })[0]; })()"
    )
    sleep(1.5)


def test_dragging_a_tab_out_opens_a_new_window(browser: Node, desktop: Desktop):
    """Dragging a tab outside the window moves it into a window of its own."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    assert window_count(desktop) == 1, "only one window before the drag"

    shrink(desktop, (40, 60, 700, 420))
    left, top = desktop.origin()
    first_x, first_y = tab_boxes(desktop, browser)[0]
    # The window now covers (40,60)-(740,480), so this lands on bare desktop.
    drag(desktop, (left + first_x + 40, top + first_y + 17), (1100, 700), steps=20)

    wait_for(lambda: window_count(desktop) == 2, "a second window")
    # The moved tab keeps its page, so each window shows one tab of it.
    wait_for(lambda: tabs(desktop, browser, PAGE) == 2, "one tab per window")
    assert window_count(desktop) == 2, "the window count changed"


def test_dragging_a_tab_reorders_it(browser: Node, desktop: Desktop):
    """Dragging the second tab onto the first swaps their order."""
    desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 2, "a second tab")
    before = tab_boxes(desktop, browser)
    assert before[0][0] < before[1][0], "the tabs should sit side by side"

    left, top = desktop.origin()
    drag(
        desktop,
        (left + before[1][0] + 40, top + before[1][1] + 17),
        (left + before[0][0] + 20, top + before[0][1] + 17),
    )

    after = tab_boxes(desktop, browser)
    assert len(after) == 2, "reordering must not change the tab count"
    assert after[0][0] > after[1][0], f"the dragged tab should come first: {after}"


def test_shift_wheel_scrolls_the_overflow(browser: Node, desktop: Desktop):
    """With more tabs than fit, Shift+wheel scrolls the row without a scrollbar."""
    for _ in range(9):
        desktop.chord(ord("t"))
    wait_for(lambda: tabs(desktop, browser) == 10, "ten tabs")
    before = tab_boxes(desktop, browser)
    assert before[0][0] < 0, f"the row should overflow past the header: {before[0]}"

    left, top = desktop.origin()
    desktop.point(left + 300, top + 20)
    wheel(desktop, -1, shift=True)

    after = tab_boxes(desktop, browser)
    assert after[0][0] > before[0][0], (
        f"the row should scroll right: {before[0]} -> {after[0]}"
    )
    assert desktop.find(browser, "", "scroll bar") is None, "a scrollbar appeared"


def test_header_bar_still_drags_the_window(browser: Node, desktop: Desktop):
    """The space beside the tabs still drags the window. A tab does not: its
    own drag reorders it or tears it off."""
    left, top = desktop.origin()
    drag(desktop, (left + 700, top + 20), (left + 760, top + 120))
    moved_left, moved_top = desktop.origin()
    assert (moved_left, moved_top) != (left, top), "the window did not move"


def test_overview_button_opens_the_tab_grid(browser: Node, desktop: Desktop):
    """The header bar button shows the grid of open tabs."""
    assert tabs(desktop, browser) == 1
    activate(desktop, "open-tab-overview")
    wait_for(
        lambda: desktop.count(browser, "New Tab") >= 1,
        "the overview's own new-tab button",
    )


def test_the_tab_row_starts_at_the_left_edge_of_the_header(
    browser: Node, desktop: Desktop
):
    """The new-tab button sits at the window's left edge at any width.

    A centre-slot layout pushes the row right by the width of the window
    controls, so this asserts the button's offset from the window's left edge.
    The bound is the row's own seven-pixel padding: accessibility coordinates
    are row-relative here, so a flush row reads as zero and a centred one as
    tens of pixels.
    """
    button = desktop.find(browser, "New Tab (Ctrl+T)", "button")
    for width in (700, 1200):
        shrink(desktop, (0, 32, width, 700))
        x, _, _, _ = desktop.get(button, "Component.GetExtents", "u", 1)
        assert x <= 8, f"the tab row is not flush left at {width}px: new-tab x={x}"


def test_left_button_layout_gaps_the_row_and_moves_the_exit_button(
    browser: Node, desktop: Desktop
):
    """Buttons on the left: the new-tab button keeps one gap on both sides and
    fullscreen puts the exit button in the corner Close leaves.

    The decoration layout is the GSettings key GTK itself reads, so switching
    it here reproduces a left-button desktop without touching the compositor.
    """

    def extent(name: str, role: str):
        node = desktop.find(browser, name, role)
        return desktop.get(node, "Component.GetExtents", "u", 1)

    def height() -> int:
        window = next(
            (node for _, node, role, _ in desktop.tree(browser) if role == "window"),
            None,
        )
        return desktop.get(window, "Component.GetExtents", "u", 1)[3] if window else 0

    def gap_from_controls() -> int | None:
        controls = extent("Maximize", "button")
        new_tab = extent("New Tab (Ctrl+T)", "button")
        gap = new_tab[0] - (controls[0] + controls[2])
        return gap if gap == 6 else None

    def gap_to_tab() -> int | None:
        new_tab = extent("New Tab (Ctrl+T)", "button")
        tab = extent(PAGE, "tab")
        gap = tab[0] - (new_tab[0] + new_tab[2])
        return gap if 6 <= gap <= 12 else None

    try:
        set_button_layout("close,minimize,maximize:")
        wait_for(
            lambda: desktop.count(browser, "Maximize", role="button") == 1,
            "the left window controls",
        )
        close = wait_for(lambda: extent("Close", "button"), "the close button")
        wait_for(gap_from_controls, "one gap between the controls and New Tab")
        wait_for(gap_to_tab, "one gap between New Tab and the tab")

        windowed = height()
        desktop.key(F11)
        wait_for(lambda: height() > windowed, "the window to fill the screen")
        left, top = desktop.origin()
        desktop.point(left + 640, top + 400)
        desktop.point(left + 640, top + 2)
        wait_for(
            lambda: desktop.count(browser, "Exit Fullscreen") == 1, "the exit button"
        )
        exit_button = extent("Exit Fullscreen", "button")
        assert exit_button[0] == close[0], (
            f"the exit button starts at {exit_button[0]}, Close was at {close[0]}"
        )
        assert desktop.count(browser, "Close", role="button") == 0
    finally:
        desktop.key(F11)
        desktop.point(0, 700)
        set_button_layout("appmenu:close")
