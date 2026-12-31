"""Tab drag tear-off, reordering, overflow scroll, and header-bar geometry."""

import pytest
from common.desktop import Desktop, Node, wait_for, win_action
from e2e.tab_helpers import (
    F11,
    PAGE,
    drag,
    set_button_layout,
    shrink,
    tab_boxes,
    tabs,
    wheel,
    window_count,
)

pytestmark = [
    pytest.mark.domain_tabs,
    pytest.mark.domain_window,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]


def test_dragging_a_tab_out_opens_a_new_window(browser: Node, desktop: Desktop):
    """Dragging a tab outside the window moves it into a window of its own."""
    win_action(desktop, "new-tab")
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
    win_action(desktop, "new-tab")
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
        win_action(desktop, "new-tab")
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
    button = desktop.find(browser, "New Tab", "button")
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
        new_tab = extent("New Tab", "group")
        gap = new_tab[0] - (controls[0] + controls[2])
        return gap if gap == 6 else None

    def gap_to_tab() -> int | None:
        new_tab = extent("New Tab", "group")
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
