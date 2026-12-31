"""Fast CLI checks (`--version`, URL arg, `--choose`, `--new-window`)."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest
from common.a11y import wait_for
from common.desktop import Desktop, launch_app
from common.marks import compositor
from common.target import AppTarget

from . import helpers as ci

pytestmark = [
    compositor("weston"),
    pytest.mark.domain_cli,
    pytest.mark.focus_correctness,
    pytest.mark.suite_ci_weston_cli,
    pytest.mark.suite_flatpak,
]


@pytest.mark.tier_core
def test_cli_version(tmp_path: Path) -> None:
    """`--version` and `-V` print the semantic version string and exit 0."""
    env = ci.ci_env(tmp_path)
    target = AppTarget.current()
    for flag in ("--version", "-V"):
        result = subprocess.run(
            target.command(flag, env=env),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        assert re.fullmatch(r"dsh-adw \d+\.\d+\.\d+\S*", result.stdout.strip())


@pytest.mark.tier_core
def test_cli_positional_url_and_new_window(desktop: Desktop, tmp_path: Path) -> None:
    """A positional URL opens directly and `--new-window` opens a second window."""
    routes = {
        "/": (200, ci.dsh_html("CLI_FIRST")),
        "/second": (200, ci.dsh_html("CLI_SECOND")),
    }
    env = ci.ci_env(tmp_path)
    target = AppTarget.current()
    with (
        ci.start_html_server(routes) as base,
        launch_app(desktop, env, "cli_url", f"{base}/"),
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(lambda: ci.has_text(desktop, root, "CLI_FIRST"), "first page content")
        assert desktop.count(root, role="window") == 1

        subprocess.run(
            target.command("--new-window", f"{base}/second", env=env),
            env=env,
            check=True,
        )
        wait_for(lambda: desktop.count(root, role="window") == 2, "second window")
        wait_for(
            lambda: ci.has_text(desktop, root, "CLI_SECOND"),
            "second page content",
        )


@pytest.mark.tier_standard
def test_cli_choose_overrides_remembered_connection(
    desktop: Desktop, tmp_path: Path
) -> None:
    """`--choose` forces the connection chooser even when a URL is remembered."""
    routes = {"/": (200, ci.dsh_html("SHOULD_NOT_AUTO_OPEN"))}
    env = ci.ci_env(tmp_path)
    with ci.start_html_server(routes) as base:
        ci.gsettings(env, "set", "io.github.leavers.dsh-adw", "default-mode", "manual")
        ci.gsettings(env, "set", "io.github.leavers.dsh-adw", "manual-url", f"{base}/")
        ci.gsettings(
            env, "set", "io.github.leavers.dsh-adw", "remember-connection", "true"
        )
        with launch_app(desktop, env, "cli_choose", "--choose"):
            root = wait_for(desktop.application, "dsh-adw application")
            wait_for(
                lambda: desktop.find(root, "Use the Built-in dsh web"),
                "connection chooser row",
            )
            assert not ci.has_text(desktop, root, "SHOULD_NOT_AUTO_OPEN")
