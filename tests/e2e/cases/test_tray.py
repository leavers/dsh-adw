"""The optional tray keeps the session alive and can restore or quit it."""

from subprocess import Popen

from desktop import Desktop, Node, call, wait_for
from jeepney.wrappers import DBusErrorResponse

BUS = ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")
ITEM = "org.kde.StatusNotifierItem"
MENU = "com.canonical.dbusmenu"
PROPERTIES = "org.freedesktop.DBus.Properties"
QUIT = 2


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


def labels(desktop: Desktop):
    """Return the menu labels in order."""
    _, root = call(
        desktop.session,
        (tray(desktop)[0], "/Menu", MENU),
        "GetLayout",
        "iias",
        0,
        -1,
        [],
    )
    # The reply is (revision, (id, properties, children)); a child is
    # (signature, (id, properties, children)) because `av` holds variants.
    return [child[1][1]["label"][1] for child in root[2]]


def click(desktop: Desktop, id: int):
    """Send a click event the way a panel applet does."""
    call(
        desktop.session,
        (tray(desktop)[0], "/Menu", MENU),
        "Event",
        "isvu",
        id,
        "clicked",
        ("s", ""),
        0,
    )


def toggle(desktop: Desktop, root: Node):
    """Flip the tray switch from the preferences dialog."""
    desktop.chord(0x2C)  # Ctrl+comma
    row = wait_for(lambda: desktop.find(root, "Show in the System Tray"), "the switch")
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
    desktop.chord(ord("w"))
    wait_for(lambda: app.poll() is not None, "the app to exit")


def test_the_switch_hides_restores_and_quits(desktop: Desktop, app: Popen[bytes]):
    """Turning the tray on hides the last window and keeps the app reachable."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    toggle(desktop, root)
    tray(desktop)
    assert labels(desktop) == ["Show Window", "Quit"]

    toggle(desktop, root)
    wait_for(lambda: item(desktop) is None, "the tray to disappear")

    toggle(desktop, root)
    tray(desktop)

    wait_for(desktop.app_active, "the window to regain focus")
    desktop.chord(ord("w"))
    wait_for(lambda: desktop.count(root, role="window") == 0, "the window to hide")
    assert app.poll() is None, "the hidden window must keep the app running"

    call(desktop.session, tray(desktop), "Activate", "ii", 0, 0)
    wait_for(lambda: desktop.count(root, role="window") == 1, "the window to return")

    click(desktop, QUIT)
    wait_for(lambda: app.poll() is not None, "the app to exit")


def test_a_second_window_still_closes_for_real(desktop: Desktop, app: Popen[bytes]):
    """The tray only hides the last window; another one closes as before."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    toggle(desktop, root)
    tray(desktop)

    desktop.chord(0x6E)  # Ctrl+N
    wait_for(lambda: desktop.count(root, role="window") == 2, "a second window")
    desktop.chord(ord("w"))
    wait_for(lambda: desktop.count(root, role="window") == 1, "one window left")
    assert app.poll() is None
    first = desktop.find(root, "Use the Built-in dsh web")
    assert first, "the first window was hidden too"

    desktop.chord(ord("q"))  # Ctrl+Q exits for real, even with the tray on
    wait_for(lambda: app.poll() is not None, "the app to exit")
