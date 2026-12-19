"""Shared helpers for GNOME E2E tab action and layout scenarios."""

import subprocess
from time import sleep

from common.desktop import (
    COMPOSER,
    Desktop,
    Node,
    call,
    open_workspace,
    press,
    wait_for,
)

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


def shrink(desktop: Desktop, rect: tuple[int, int, int, int]):
    """Move and resize the active window to `rect`."""
    x, y, width, height = rect
    desktop.eval(
        "(() => { const ws = global.workspace_manager.get_active_workspace();"
        f" return ws.list_windows().map(w => {{ w.unmaximize();"
        f" w.move_resize_frame(false, {x}, {y}, {width}, {height});"
        " return 'ok'; })[0]; })()"
    )
    sleep(1.5)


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
    open_workspace(desktop, root)
    wait_for(lambda: desktop.count(root, COMPOSER) == 1, "the first tab")
    return root
