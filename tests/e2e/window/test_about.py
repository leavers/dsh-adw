"""Open the About dialog from the setup menu and with F1."""

import re
from pathlib import Path
from subprocess import Popen

import pytest
from common.desktop import Desktop, Node, transcript, wait_for
from common.dsh_runtime import app_version, runtime_versions
from common.target import AppTarget

pytestmark = [
    pytest.mark.domain_window,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

DIAGNOSTICS_HEADING = "dsh-adw diagnostics"
DSH_PATH_SUFFIX = "runtime/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"


def activate(desktop: Desktop, root: Node, role: str, *names: str):
    node = wait_for(
        lambda: next(
            (found for name in names if (found := desktop.find(root, name, role))),
            None,
        ),
        names[0],
    )
    assert desktop.get(node, "Action.DoAction", "i", 0), (
        f"Could not activate {names[0]}"
    )


def click_row(desktop: Desktop, root: Node, name: str) -> None:
    """Rows expose no accessible action; activate them with a real click."""
    node = wait_for(lambda: desktop.find(root, name, "list item"), name)
    desktop.click(node)


def test_about_from_menu_and_f1(desktop: Desktop, app: Popen[bytes], tmp_path: Path):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
    activate(desktop, root, "toggle button", "Main Menu")
    # GTK 4.12-4.24.1 exposes menu-model rows without an AT-SPI name; GTK
    # 4.24.2 restores it. About is the first item in this menu.
    activate(desktop, root, "menu item", "About dsh-adw", "")
    close(desktop, root)

    desktop.key(0xFFBE)  # F1
    wait_for(lambda: desktop.find(root, "Details", "list item"), "About dialog from F1")
    assert desktop.find(root, "Report an Issue", "link")
    text = open_diagnostics(desktop, root)
    verify_diagnostics(desktop, root, text, tmp_path)
    # libadwaita pops one navigation page per Escape before closing the dialog.
    desktop.key(0xFF1B)
    wait_for(
        lambda: (
            diagnostics_text(desktop, root) is None
            and desktop.find(root, "Debugging Information", "list item")
        ),
        "Troubleshooting page",
    )
    desktop.key(0xFF1B)
    close(desktop, root)


def diagnostics_text(desktop: Desktop, root: Node) -> str | None:
    """Return the diagnostics view, ignoring the connection page behind the dialog."""
    return next(
        (text for text in transcript(desktop, root) if DIAGNOSTICS_HEADING in text),
        None,
    )


def open_diagnostics(desktop: Desktop, root: Node) -> str:
    """Open the About dialog's troubleshooting page and return its text."""
    click_row(desktop, root, "Troubleshooting")
    click_row(desktop, root, "Debugging Information")
    return wait_for(lambda: diagnostics_text(desktop, root), "diagnostics text")


def verify_diagnostics(desktop: Desktop, root: Node, text: str, tmp_path: Path) -> None:
    """Check the sanitized report and the native copy and save controls."""
    # libadwaita 1.9 labels these buttons from its mnemonics.
    wait_for(lambda: desktop.find(root, "Copy Text", "button"), "Copy Text button")
    wait_for(lambda: desktop.find(root, "Save As…", "button"), "Save As… button")
    flatpak = AppTarget.current().is_flatpak
    assert DIAGNOSTICS_HEADING in text
    assert app_version() in text
    _, dsh_version = runtime_versions()
    assert dsh_version in text
    for label in ("GTK", "libadwaita", "WebKitGTK"):
        assert re.search(rf"\b{label}\b[^\n]*\d+\.\d+\.\d+", text), (
            f"Missing {label} version"
        )
    installation = "Flatpak" if flatpak else "Non-Flatpak"
    assert re.search(rf"(?<![\w-]){installation}(?![\w-])", text), (
        f"Missing {installation} installation form"
    )
    assert DSH_PATH_SUFFIX in text
    assert "/dsh-adw/data" in text
    if flatpak:
        assert re.search(r"/dsh-adw(?!/|-)", text), "Missing cache directory"
    else:
        assert str(tmp_path / "cache/dsh-adw") in text
    lowered = text.lower()
    for keyword in (
        "cookie",
        "authorization",
        "bearer",
        "token",
        "session",
        "password",
        "passwd",
        "secret",
        "credential",
        "api_key",
        "apikey",
        "api-key",
    ):
        assert keyword not in lowered, f"Diagnostics leaked {keyword!r}"


def close(desktop: Desktop, root: Node):
    """Dismiss the dialog and wait for it to leave the tree."""
    wait_for(lambda: desktop.find(root, "Credits", "list item"), "About dialog")
    desktop.key(0xFF1B)  # Escape
    wait_for(lambda: not desktop.find(root, "Credits"), "About dialog to close")
