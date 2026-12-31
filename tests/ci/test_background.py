"""Non-Flatpak Background Apps switch gating."""

from __future__ import annotations

from pathlib import Path

import pytest
from common.a11y import wait_for
from common.desktop import Desktop, launch_app, win_action
from common.marks import compositor
from common.target import APP_ID

from .helpers import ci_env, dsh_html, gsettings, start_html_server

pytestmark = [
    compositor("weston"),
    pytest.mark.domain_background,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_ci_weston_prefs,
    pytest.mark.target_native,
]


def test_background_row_hidden_outside_flatpak(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Non-Flatpak builds hide the row and never hold background mode."""
    env = ci_env(tmp_path)
    with (
        start_html_server({"/": (200, dsh_html("BG_PAGE"))}) as base,
        launch_app(desktop, env, "background", f"{base}/") as proc,
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        win_action(desktop, "preferences")
        wait_for(
            lambda: desktop.find(root, "Show in the System Tray"),
            "tray switch in preferences",
        )
        assert desktop.find(root, "Run in the Background") is None
        tray = desktop.find(root, "Show in the System Tray")
        assert tray is not None
        sensitive = 1 << 24  # ATSPI_STATE_SENSITIVE
        assert desktop.get(tray, "Accessible.GetState")[0] & sensitive

        gsettings(env, "set", APP_ID, "background-portal", "true")
        wait_for(
            lambda: desktop.get(tray, "Accessible.GetState")[0] & sensitive,
            "tray switch remains sensitive when background-portal changes",
        )
        win_action(desktop, "close")
        wait_for(
            lambda: not desktop.find(root, "Show in the System Tray"),
            "preferences dialog to close",
        )
        win_action(desktop, "close")
        wait_for(
            lambda: desktop.count(root, role="window") == 0,
            "main window to close",
        )
        proc.wait(timeout=15)
