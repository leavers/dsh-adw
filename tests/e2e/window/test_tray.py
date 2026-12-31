"""The optional tray keeps the session alive and can restore or quit it."""

from subprocess import Popen

import pytest
from common.desktop import Desktop, Node, call, wait_for
from jeepney.wrappers import DBusErrorResponse

pytestmark = [
    pytest.mark.domain_window,
    pytest.mark.domain_tray,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

BUS = ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")
ITEM = "org.kde.StatusNotifierItem"
PROPERTIES = "org.freedesktop.DBus.Properties"


def item(desktop: Desktop):
    """Return the address of the exported tray item, or None."""
    names = call(desktop.session, BUS, "ListNames")[0]
    for name in names:
        if not name.startswith(":"):
            continue
        try:
            call(
                desktop.session,
                (name, "/StatusNotifierItem", PROPERTIES),
                "Get",
                "ss",
                ITEM,
                "Id",
            )
        except DBusErrorResponse, TimeoutError:
            continue
        return name, "/StatusNotifierItem", ITEM
    return None


def tray(desktop: Desktop):
    """Return the tray item address, waiting for it to appear."""
    address = wait_for(lambda: item(desktop), "the tray item")
    assert address is not None
    return address


def open_preferences(desktop: Desktop, root: Node):
    """Open Preferences from the menu without a native Ctrl+, accelerator."""
    desktop.activate("preferences")
    wait_for(
        lambda: desktop.find(root, "Show in the System Tray"), "preferences dialog"
    )


def toggle(desktop: Desktop, root: Node):
    """Flip the tray switch from the preferences dialog."""
    open_preferences(desktop, root)
    row = desktop.find(root, "Show in the System Tray", "check box") or desktop.find(
        root, "Show in the System Tray"
    )
    assert row is not None
    desktop.click(row)
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not desktop.find(root, "Fonts"), "the preferences dialog to close")


def test_closing_the_last_window_quits_when_the_tray_is_off(
    desktop: Desktop, app: Popen[bytes]
):
    """The default stays window-only: no tray object and a real exit."""
    wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    assert item(desktop) is None
    desktop.activate("close-current-view")
    wait_for(lambda: app.poll() is not None, "the app to exit")


def test_a_second_window_still_closes_for_real(desktop: Desktop, app: Popen[bytes]):
    """The tray only hides the last window; another one closes as before."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    toggle(desktop, root)
    tray(desktop)

    desktop.activate("new-window")
    wait_for(lambda: desktop.count(root, role="window") == 2, "a second window")
    desktop.activate("close", object_path="/io/github/leavers/dsh_adw/window/2")
    wait_for(lambda: desktop.count(root, role="window") == 1, "one window left")
    assert app.poll() is None
    first = desktop.find(root, "Use the Built-in dsh web")
    assert first, "the first window was hidden too"

    desktop.chord(ord("q"))  # Ctrl+Q exits for real, even with the tray on
    wait_for(lambda: app.poll() is not None, "the app to exit")
