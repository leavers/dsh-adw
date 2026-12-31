"""Preferences and connection persistence tests."""

from __future__ import annotations

from pathlib import Path

import pytest
from common.a11y import APP_OBJ, wait_for
from common.desktop import Desktop, launch_app, win_action
from common.marks import compositor

from .helpers import (
    ci_env,
    dsh_html,
    gsettings,
    has_text,
    start_html_server,
)

pytestmark = [
    compositor("weston"),
    pytest.mark.domain_prefs,
    pytest.mark.focus_correctness,
    pytest.mark.suite_ci_weston_prefs,
    pytest.mark.suite_flatpak,
]


@pytest.mark.tier_core
def test_remember_connection_persists_across_restart(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Enabling `Set as Default` reconnects automatically on the next launch."""
    routes = {"/": (200, dsh_html("PERSISTED_CONNECT"))}
    env = ci_env(tmp_path)
    with start_html_server(routes) as base:
        with launch_app(desktop, env, "persist_first") as proc:
            root = wait_for(desktop.application, "dsh-adw application")
            wait_for(
                lambda: desktop.do_action(root, "Set as Default"),
                "Set as Default switch",
            )
            wait_for(
                lambda: desktop.set_entry_text(root, "dsh web URL", f"{base}/"),
                "dsh web URL entry",
            )
            wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")
            wait_for(
                lambda: has_text(desktop, root, "PERSISTED_CONNECT"),
                "connected page on first run",
            )
            desktop.activate("quit", object_path=APP_OBJ)
            wait_for(lambda: proc.poll() is not None, "first instance to quit")

        with launch_app(desktop, env, "persist_second"):
            root = wait_for(desktop.application, "dsh-adw application")
            wait_for(
                lambda: has_text(desktop, root, "PERSISTED_CONNECT"),
                "auto-connected page on restart",
            )


@pytest.mark.tier_standard
def test_preferences_custom_fonts_and_hide_header_bar(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Preferences switches toggle `use-custom-fonts` and `hide-header-bar`."""
    routes = {"/": (200, dsh_html("PREFS_TARGET"))}
    env = ci_env(tmp_path)
    with (
        start_html_server(routes) as base,
        launch_app(desktop, env, "prefs", f"{base}/"),
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(lambda: has_text(desktop, root, "PREFS_TARGET"), "web page loaded")

        win_action(desktop, "preferences")
        wait_for(
            lambda: desktop.find(root, "Use Custom Fonts"),
            "Preferences dialog",
        )
        assert desktop.do_action(root, "Use Custom Fonts")
        assert desktop.do_action(root, "Hide the Header Bar")

        wait_for(
            lambda: (
                gsettings(env, "get", "io.github.leavers.dsh-adw", "use-custom-fonts")
                == "true"
            ),
            "use-custom-fonts keyfile update",
        )
        wait_for(
            lambda: (
                gsettings(env, "get", "io.github.leavers.dsh-adw", "hide-header-bar")
                == "true"
            ),
            "hide-header-bar keyfile update",
        )
