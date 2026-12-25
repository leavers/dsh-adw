"""Flatpak Background portal lifecycle and GNOME `BackgroundApps` listing."""

from __future__ import annotations

import os
import shutil
from pathlib import Path

import pytest
from common.a11y import Node, call, wait_for
from common.desktop import Desktop, launch_app, win_action
from common.marks import compositor, requires
from common.target import APP_ID, AppTarget

from ..helpers import ci_env, dsh_html, find_tray_item, gsettings, start_html_server

pytestmark = [
    compositor("gnome-shell"),
    requires("shell"),
    pytest.mark.skipif(
        not AppTarget.current().is_flatpak,
        reason="Flatpak background portal runs only under DSH_ADW_TARGET=flatpak",
    ),
    pytest.mark.skipif(
        shutil.which("xdg-desktop-portal-gnome") is None
        and not any(
            Path(p).exists()
            for p in (
                "/usr/lib/xdg-desktop-portal-gnome",
                "/usr/libexec/xdg-desktop-portal-gnome",
            )
        ),
        reason="GNOME Background Apps needs xdg-desktop-portal-gnome",
    ),
]

PROPERTIES = "org.freedesktop.DBus.Properties"
BACKGROUND_MONITOR = (
    "org.freedesktop.background.Monitor",
    "/org/freedesktop/background/monitor",
)
PERMISSION_STORE = (
    "org.freedesktop.impl.portal.PermissionStore",
    "/org/freedesktop/impl/portal/PermissionStore",
    "org.freedesktop.impl.portal.PermissionStore",
)
APP_FREEDESKTOP = (
    APP_ID,
    "/io/github/leavers/dsh_adw",
    "org.freedesktop.Application",
)


def _background_apps(desktop: Desktop) -> list[dict]:
    """Return the monitor's current `BackgroundApps` list of dictionaries."""
    (variant,) = call(
        desktop.session,
        (BACKGROUND_MONITOR[0], BACKGROUND_MONITOR[1], PROPERTIES),
        "Get",
        "ss",
        "org.freedesktop.background.Monitor",
        "BackgroundApps",
    )
    entries = variant[1] if isinstance(variant, tuple) else variant
    return [
        {
            key: inner[1] if isinstance(inner, tuple) else inner
            for key, inner in entry.items()
        }
        for entry in entries
    ]


def _listed(desktop: Desktop) -> bool:
    return any(entry.get("app_id") == APP_ID for entry in _background_apps(desktop))


def _prepare_portals(desktop: Desktop, env: dict[str, str]) -> None:
    """Expose Flatpak state to portals and pre-grant background permission."""
    run_dir = Path(env["XDG_RUNTIME_DIR"])
    # xdg-desktop-portal runs `flatpak ps` to map the peer's PID to its Flatpak
    # instance; expose the host per-user instance state on the private runtime dir.
    flatpak_link = run_dir / ".flatpak"
    if not flatpak_link.exists() and not flatpak_link.is_symlink():
        host_info = Path(f"/run/user/{os.getuid()}") / ".flatpak"
        if host_info.is_dir():
            flatpak_link.symlink_to(host_info, target_is_directory=True)

    # Route D-Bus-activated portals to the GNOME backend and this test's
    # isolated HOME/XDG dirs before anything activates them on the private bus.
    call(
        desktop.session,
        ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus"),
        "UpdateActivationEnvironment",
        "a{ss}",
        {
            "XDG_CURRENT_DESKTOP": "GNOME",
            "XDG_SESSION_DESKTOP": "GNOME",
            "XDG_SESSION_TYPE": "wayland",
            "HOME": env["HOME"],
            "XDG_DATA_HOME": env["XDG_DATA_HOME"],
            "XDG_CONFIG_HOME": env["XDG_CONFIG_HOME"],
        },
    )
    _grant_background_permission(desktop, "yes")


def _grant_background_permission(desktop: Desktop, value: str) -> None:
    """Set the PermissionStore background permission to `[value]` or `no`."""
    call(
        desktop.session,
        PERMISSION_STORE,
        "SetPermission",
        "sbssas",
        "background",
        True,
        "background",
        APP_ID,
        [value],
    )


def _open_background_prefs(desktop: Desktop, root: object) -> None:
    """Open preferences and wait for the background switch row."""
    win_action(desktop, "preferences")
    wait_for(
        lambda: desktop.find(root, "Run in the Background"),
        "Run in the Background switch in preferences",
    )


def _close_background_prefs(desktop: Desktop, root: object) -> None:
    """Close the preferences window and wait until its rows disappear."""
    win_action(desktop, "close")
    wait_for(
        lambda: not desktop.find(root, "Run in the Background"),
        "preferences dialog to close",
    )


def _set_background_switch(
    desktop: Desktop, root: object, env: dict[str, str], enabled: bool
) -> None:
    """Toggle the preference switch, wait for GSettings, and close prefs."""
    _open_background_prefs(desktop, root)
    assert desktop.do_action(root, "Run in the Background")
    expected = "true" if enabled else "false"
    wait_for(
        lambda: gsettings(env, "get", APP_ID, "background-portal") == expected,
        f"background-portal GSettings value to become {expected}",
        timeout=20,
    )
    _close_background_prefs(desktop, root)


def _hide_main_window(desktop: Desktop, root: object, description: str) -> None:
    """Close the main window and wait until it disappears from a11y."""
    win_action(desktop, "close")
    wait_for(lambda: desktop.count(root, role="window") == 0, description)


def test_flatpak_background_portal_and_monitor(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Flatpak background switch holds the app, lists it, and restores it."""
    env = ci_env(tmp_path)
    _prepare_portals(desktop, env)

    with (
        start_html_server({"/": (200, dsh_html("BG_PAGE"))}) as base,
        launch_app(desktop, env, "background-fp", f"{base}/") as proc,
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        _set_background_switch(desktop, root, env, True)

        _hide_main_window(desktop, root, "main window to hide")
        assert proc.poll() is None, "app exited despite granted background mode"
        wait_for(
            lambda: _listed(desktop),
            "dsh-adw listed in BackgroundApps",
            timeout=35,
        )

        # Clicking the app in GNOME's Background Apps panel calls Activate.
        call(desktop.session, APP_FREEDESKTOP, "Activate", "a{sv}", {})
        wait_for(
            lambda: desktop.count(root, role="window") == 1,
            "hidden window restored by Activate",
        )

        _set_background_switch(desktop, root, env, False)
        wait_for(
            lambda: not _listed(desktop),
            "dsh-adw removed from BackgroundApps after disabling",
            timeout=35,
        )

        # Closing the last window with background mode off now quits.
        win_action(desktop, "close")
        proc.wait(timeout=15)


def _tray_sensitive(desktop: Desktop, root: Node) -> bool:
    """Return True when the tray row is present and AT-SPI marks it sensitive."""
    tray = desktop.find(root, "Show in the System Tray")
    return tray is not None and bool(
        desktop.get(tray, "Accessible.GetState")[0] & (1 << 24)  # ATSPI_STATE_SENSITIVE
    )


def test_flatpak_tray_greys_out_without_turning_off(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Tray row is greyed out while background is off, but keeps its value."""
    env = ci_env(tmp_path)
    _prepare_portals(desktop, env)

    with (
        start_html_server({"/": (200, dsh_html("BG_TRAY"))}) as base,
        launch_app(desktop, env, "background-tray", f"{base}/") as proc,
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        _open_background_prefs(desktop, root)
        assert desktop.find(root, "Show in the System Tray") is not None
        wait_for(
            lambda: not _tray_sensitive(desktop, root),
            "tray row greyed out while background is off",
        )

        assert desktop.do_action(root, "Run in the Background")
        wait_for(
            lambda: gsettings(env, "get", APP_ID, "background-portal") == "true",
            "background-portal enabled",
            timeout=20,
        )
        wait_for(
            lambda: _tray_sensitive(desktop, root),
            "tray row sensitive once background is on",
        )

        assert desktop.do_action(root, "Show in the System Tray")
        wait_for(
            lambda: gsettings(env, "get", APP_ID, "system-tray") == "true",
            "system-tray enabled",
        )
        address = wait_for(lambda: find_tray_item(desktop), "exported tray item")
        assert address is not None

        # Turning off Run in the Background greys out the tray row without
        # changing system-tray or unregistering the exported tray item.
        assert desktop.do_action(root, "Run in the Background")
        wait_for(
            lambda: gsettings(env, "get", APP_ID, "background-portal") == "false",
            "background-portal disabled",
            timeout=20,
        )
        assert gsettings(env, "get", APP_ID, "system-tray") == "true"
        wait_for(
            lambda: (
                desktop.find(root, "Show in the System Tray") is not None
                and not _tray_sensitive(desktop, root)
            ),
            "tray row still visible but greyed out after background is off",
        )
        assert find_tray_item(desktop) is not None, "tray item must stay exported"

        _close_background_prefs(desktop, root)
        # With the tray still active, closing the window hides it and the tray
        # restores it.
        win_action(desktop, "close")
        wait_for(lambda: desktop.count(root, role="window") == 0, "window to hide")
        assert proc.poll() is None, "app exited while tray is active"
        call(desktop.session, address, "Activate", "ii", 0, 0)
        wait_for(lambda: desktop.count(root, role="window") == 1, "window to restore")


def test_flatpak_background_revoke_and_denial(desktop: Desktop, tmp_path: Path) -> None:
    """Disabling while hidden restores the window; denial rolls back the switch."""
    env = ci_env(tmp_path)
    _prepare_portals(desktop, env)

    with (
        start_html_server({"/": (200, dsh_html("BG_REVOKE"))}) as base,
        launch_app(desktop, env, "background-revoke", f"{base}/") as proc,
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        _set_background_switch(desktop, root, env, True)
        _hide_main_window(
            desktop, root, "main window to hide while background mode is active"
        )
        wait_for(lambda: _listed(desktop), "app listed in BackgroundApps", timeout=35)

        # Turning the switch off externally while hidden must bring the main
        # window back when no tray keeps the hidden session reachable.
        gsettings(env, "set", APP_ID, "background-portal", "false")
        wait_for(
            lambda: desktop.count(root, role="window") == 1,
            "hidden window to reappear once background mode is disabled",
            timeout=15,
        )
        wait_for(
            lambda: not _listed(desktop),
            "BackgroundApps entry to clear on disable",
            timeout=35,
        )

        # Revoke portal permission, then request it: the switch must roll back
        # and the application must not enter background-active mode.
        _grant_background_permission(desktop, "no")
        _open_background_prefs(desktop, root)
        assert desktop.do_action(root, "Run in the Background")
        wait_for(
            lambda: gsettings(env, "get", APP_ID, "background-portal") == "false",
            "denied background-portal switch to roll back to false",
            timeout=20,
        )
        _close_background_prefs(desktop, root)
        win_action(desktop, "close")
        proc.wait(timeout=15)
