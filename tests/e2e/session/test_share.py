"""Share the connected dsh web over a LAN address and open it like a phone."""

import os
import re
import socket
from subprocess import Popen

import pytest
from common.desktop import Desktop, Node, call, wait_for

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.domain_qr_share,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]

LAN = "192.168.1.20"
TAILSCALE = "100.65.133.104"
# The sandbox has no default route, so the relay is told which addresses to
# offer; two of them keep the network chooser on screen.
os.environ["DSH_TEST_LAN_HOST"] = f"{LAN},{TAILSCALE}"


def press(desktop: Desktop, root: Node, name: str, key: int = 0xFF0D):
    """Focus a named control with Tab, then press `key` (Return by default)."""
    wait_for(lambda: desktop.find(root, name), name)
    for _ in range(24):
        focused = any(
            desktop.get(node, "Accessible.GetState")[0] & (1 << 12)
            for _, node, _, label in desktop.tree(root)
            if label == name
        )
        if focused:
            desktop.key(key)
            return
        desktop.key(0xFF09)
    raise AssertionError(f"Could not focus {name}")


def share_action(desktop: Desktop, name: str):
    """Activate one of the window actions the chrome menu is bound to."""
    endpoint = (
        "io.github.leavers.dsh-adw",
        "/io/github/leavers/dsh_adw/window/1",
        "org.gtk.Actions",
    )
    call(desktop.session, endpoint, "Activate", "sava{sv}", name, [], {})


def share_url(desktop: Desktop, root: Node):
    """Return the address the dialog shows, or an empty string."""
    for _, node, role, _ in desktop.tree(root):
        if role != "label":
            continue
        text = desktop.get(node, "Text.GetText", "ii", 0, -1)
        if text.startswith("http://"):
            return text
    return ""


def qr_bounds(desktop: Desktop, root: Node):
    """Return the size of the QR picture, or zeroes."""
    for _, node, role, _ in desktop.tree(root):
        if role != "image":
            continue
        _, _, width, height = desktop.get(node, "Component.GetExtents", "u", 1)
        if width > 100:
            return width, height
    return 0, 0


def exchange(port: int, path: str, headers: dict[str, str]):
    """Speak HTTP/1.0 to the relay and return the status line, headers and body."""
    with socket.create_connection(("127.0.0.1", port), timeout=5) as client:
        request = f"GET {path} HTTP/1.0\r\n" + "".join(
            f"{name}: {value}\r\n" for name, value in headers.items()
        )
        client.sendall((request + "\r\n").encode())
        reply = b""
        while chunk := client.recv(65536):
            reply += chunk
    head, _, body = reply.partition(b"\r\n\r\n")
    lines = head.decode(errors="replace").split("\r\n")
    fields = {}
    for line in lines[1:]:
        name, _, value = line.partition(":")
        fields[name.strip().lower()] = value.strip()
    return lines[0], fields, body


def assert_share_menu_item_checked(desktop: Desktop, root: Node) -> None:
    """Open the main menu and verify its share item carries a checkmark."""
    menu = wait_for(lambda: desktop.find(root, "Main Menu", "toggle button"), "menu")
    assert desktop.get(menu, "Action.DoAction", "i", 0), "Could not open the main menu"
    checked = wait_for(
        lambda: next(
            (
                node
                for _, node, role, _ in desktop.tree(root)
                if role == "menu item checkbox"
                and desktop.get(node, "Accessible.GetState")[0] & (1 << 4)
            ),
            None,
        ),
        "the checked share item",
    )
    assert checked is not None
    desktop.key(0xFF1B)
    wait_for(
        lambda: (
            not any(role.startswith("menu") for _, _, role, _ in desktop.tree(root))
        ),
        "the menu to close",
    )


def test_share_url_opens_dsh_web_through_the_relay(desktop: Desktop, app: Popen[bytes]):
    """The QR link survives a round trip and its cookie opens the web view."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    press(desktop, root, "Use the Built-in dsh web")
    # The window takes the page title once the web view has a document.
    wait_for(
        lambda: desktop.find(root, "DeepSeek Harness", "window"),
        "the built-in web",
        180,
    )

    share_action(desktop, "share")
    wait_for(lambda: desktop.find(root, "Start Sharing"), "the share dialog")
    assert not desktop.find(root, "Network"), "The chooser shows before sharing"
    press(desktop, root, "Start Sharing", 0x20)  # Space toggles the switch.

    url = wait_for(lambda: share_url(desktop, root), "the share URL")
    match = re.fullmatch(rf"http://{LAN}:(\d+)/\?token=([A-Za-z0-9_-]{{22}})", url)
    assert match, f"Unexpected share URL {url}"
    port, token = int(match[1]), match[2]
    assert 13180 <= port <= 65535, f"Port {port} is outside the relay range"

    width, height = wait_for(lambda: qr_bounds(desktop, root), "the QR picture")
    # The code keeps its rendered size, 41 modules plus the 4-module quiet zone at
    # 6 px each; a short dialog scrolls instead of shrinking it.
    assert width >= height >= 290, f"QR picture is {width}x{height}"

    # Two addresses mean a chooser; picking the other one repoints the link and
    # the code without restarting the relay.
    press(desktop, root, "Network", 0xFF0D)  # Return opens the chooser.
    wait_for(lambda: desktop.find(root, TAILSCALE), "the second network entry")
    desktop.key(0xFF54)  # Down moves the chooser's highlight.
    desktop.key(0xFF0D)  # Return accepts it.
    switched = wait_for(
        lambda: next(
            (text for text in [share_url(desktop, root)] if TAILSCALE in text), ""
        ),
        "the link to follow the chosen network",
    )
    assert f":{port}/?token={token}" in switched, switched

    # The suffix button puts the link on the clipboard without disturbing it.
    copy = wait_for(lambda: desktop.find(root, "Copy Link", "button"), "the copy")
    assert desktop.get(copy, "Action.DoAction", "i", 0), "Could not press Copy Link"
    # The dialog is still healthy afterwards: the click ran to completion.
    assert share_url(desktop, root) == switched
    assert app.poll() is None

    status, fields, _ = exchange(port, f"/?token={token}", {"Host": f"{LAN}:{port}"})
    assert " 303 " in status, status
    cookie = fields.get("set-cookie", "")
    assert cookie.startswith("dsh-share="), f"Expected a cookie, got {cookie}"
    pair = cookie.split(";")[0]

    # The relay rewrites the request for the loopback dsh web, whose own
    # authentication then accepts it: only the rewritten cookie gets a page.
    status, _, body = exchange(port, "/", {"Host": f"{LAN}:{port}", "Cookie": pair})
    assert " 200 " in status, status
    assert b"DeepSeek Harness" in body, body[:200]
    status, _, _ = exchange(port, "/", {"Host": f"{LAN}:{port}"})
    assert " 401 " in status, status
    status, _, _ = exchange(port, "/", {"Host": f"evil.example:{port}"})
    assert " 401 " in status, status

    # Closing the dialog keeps the relay running and the link on screen.
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not desktop.find(root, "Start Sharing"), "the dialog to close")
    # The main menu checkmark follows the share of the selected tab's origin.
    assert_share_menu_item_checked(desktop, root)
    share_action(desktop, "share")
    wait_for(lambda: share_url(desktop, root) == url, "the same link on reopening")
    status, _, _ = exchange(port, "/", {"Host": f"{LAN}:{port}", "Cookie": pair})
    assert " 200 " in status, status

    # Turning the switch off stops the relay and hides the link.
    press(desktop, root, "Start Sharing", 0x20)
    wait_for(lambda: not share_url(desktop, root), "the link to disappear")
    with socket.socket() as probe:
        probe.settimeout(0.5)
        assert probe.connect_ex(("127.0.0.1", port)) != 0, "The relay is still up"
