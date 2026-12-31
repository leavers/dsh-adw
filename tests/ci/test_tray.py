"""System tray D-Bus export, hide/restore, and quit tests under Weston."""

from __future__ import annotations

from pathlib import Path

import pytest
from common.a11y import wait_for
from common.desktop import Desktop, call, launch_app, win_action
from common.marks import compositor
from common.target import APP_ID

from .helpers import (
    ci_env,
    dsh_html,
    find_tray_item,
    gsettings,
    prepare_portals,
    start_html_server,
)

pytestmark = [
    compositor("weston"),
    pytest.mark.domain_tray,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_ci_weston_prefs,
]

MENU_IFACE = "com.canonical.dbusmenu"
QUIT_ITEM_ID = 2


def _exercise_tray(desktop: Desktop, env: dict[str, str]) -> None:
    """Enabling tray hides on close, restores on `Activate`, and exits on menu quit."""
    routes = {"/": (200, dsh_html("TRAY_PAGE"))}
    with (
        start_html_server(routes) as base,
        launch_app(desktop, env, "tray", f"{base}/") as proc,
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        assert find_tray_item(desktop) is None

        win_action(desktop, "preferences")
        wait_for(
            lambda: desktop.find(root, "Show in the System Tray"),
            "tray switch in preferences",
        )
        assert desktop.do_action(root, "Show in the System Tray")
        address = wait_for(lambda: find_tray_item(desktop), "exported tray item")

        _, layout = call(
            desktop.session,
            (address[0], "/Menu", MENU_IFACE),
            "GetLayout",
            "iias",
            0,
            -1,
            [],
        )
        assert [child[1][1]["label"][1] for child in layout[2]] == [
            "Show Window",
            "Quit",
        ]

        assert desktop.do_action(root, "Show in the System Tray")
        wait_for(lambda: find_tray_item(desktop) is None, "tray item to unregister")
        assert desktop.do_action(root, "Show in the System Tray")
        address = wait_for(lambda: find_tray_item(desktop), "re-exported tray item")

        win_action(desktop, "close")
        wait_for(
            lambda: not desktop.find(root, "Show in the System Tray"),
            "preferences dialog to close",
        )
        win_action(desktop, "close")
        wait_for(lambda: desktop.count(root, role="window") == 0, "window to hide")
        assert proc.poll() is None

        call(desktop.session, address, "Activate", "ii", 0, 0)
        wait_for(lambda: desktop.count(root, role="window") == 1, "window to restore")

        call(
            desktop.session,
            (address[0], "/Menu", MENU_IFACE),
            "Event",
            "isvu",
            QUIT_ITEM_ID,
            "clicked",
            ("s", ""),
            0,
        )
        wait_for(lambda: proc.poll() is not None, "app to quit via tray menu")


@pytest.mark.target_native
def test_tray_export_hide_restore_and_quit_native(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Native build enables tray directly without background-portal gating."""
    _exercise_tray(desktop, ci_env(tmp_path))


@pytest.mark.suite_flatpak
@pytest.mark.target_flatpak
def test_tray_export_hide_restore_and_quit_flatpak(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Flatpak build enables background-portal before testing tray lifecycle."""
    env = ci_env(tmp_path)
    prepare_portals(desktop, env)
    gsettings(env, "set", APP_ID, "background-portal", "true")
    _exercise_tray(desktop, env)
