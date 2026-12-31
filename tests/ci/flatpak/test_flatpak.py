"""Flatpak-specific tests for bundled runtime, pnpm, and host `~/.dsh` mode."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest
from common.a11y import wait_for
from common.desktop import Desktop, launch_app
from common.dsh_runtime import runtime_versions
from common.marks import compositor
from common.target import APP_ID

from ..helpers import ci_env, gsettings, has_text

pytestmark = [
    pytest.mark.domain_packaging,
    pytest.mark.domain_connect,
    pytest.mark.focus_correctness,
    pytest.mark.suite_flatpak,
    pytest.mark.target_flatpak,
]


@pytest.mark.tier_core
def test_flatpak_bundled_runtime_and_pnpm(tmp_path: Path) -> None:
    """The Flatpak image ships pinned Node.js, `@deepseek-ai/dsh`, and `pnpm`."""
    expected_node, expected_dsh = runtime_versions()
    env = ci_env(tmp_path)
    node = "/app/lib/dsh-adw/runtime/node/bin/node"
    dsh_pkg = "/app/lib/dsh-adw/runtime/dsh/node_modules/@deepseek-ai/dsh/package.json"
    script = (
        f"{node} --version && "
        f"{node} -p 'require(\"{dsh_pkg}\").version' && "
        "/app/bin/pnpm --version"
    )
    result = subprocess.run(
        ["flatpak", "run", "--command=sh", APP_ID, "-c", script],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    lines = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    assert len(lines) == 3, result.stdout
    expected_node_major = expected_node.split(".", 1)[0]
    assert lines[0].startswith(f"{expected_node_major}."), (
        f"expected Flatpak SDK Node {expected_node_major}.x, got {lines[0]!r}"
    )
    assert lines[1] == expected_dsh
    assert re.fullmatch(r"\d+\.\d+\.\d+\S*", lines[2])


def _has_dsh_dom(desktop: Desktop, root: tuple[str, str]) -> bool:
    """Return True once the bundled dsh web UI has rendered DOM content."""
    return any(
        has_text(desktop, root, token)
        for token in ("Choose workspace", "Continue", "Get started")
    )


@compositor("weston")
@pytest.mark.tier_core
def test_flatpak_builtin_renders_without_external_runtime(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Built-in mode boots from `/app/lib/dsh-adw/runtime` and renders the page."""
    env = ci_env(tmp_path)
    gsettings(env, "set", APP_ID, "default-mode", "builtin-dsh")
    with launch_app(desktop, env, "flatpak_builtin"):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(
            lambda: _has_dsh_dom(desktop, root),
            "built-in dsh page inside Flatpak",
            timeout=30,
        )


@compositor("weston")
@pytest.mark.tier_standard
def test_flatpak_user_dsh_uses_host_dsh_dir(desktop: Desktop, tmp_path: Path) -> None:
    """When `~/.dsh` exists, Flatpak `user-dsh` runs the bundled Node against it."""
    (tmp_path / ".dsh").mkdir()
    env = ci_env(tmp_path)
    gsettings(env, "set", APP_ID, "default-mode", "user-dsh")
    with launch_app(desktop, env, "flatpak_user_dsh"):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(
            lambda: _has_dsh_dom(desktop, root),
            "user-dsh page using ~/.dsh inside Flatpak",
            timeout=30,
        )
        log = tmp_path / ".var/app" / APP_ID / "cache/dsh-adw/default-dsh.log"
        assert log.is_file(), f"expected Flatpak user-dsh log at {log}"
        text = log.read_text(encoding="utf-8").strip()
        assert text.isdigit() and int(text) >= 13080, text


@compositor("weston")
@pytest.mark.tier_edge
def test_flatpak_user_dsh_degrades_without_dsh_dir(
    desktop: Desktop, tmp_path: Path
) -> None:
    """When `~/.dsh` is absent, Flatpak stays on the init page instead of crashing."""
    env = ci_env(tmp_path)
    gsettings(env, "set", APP_ID, "default-mode", "user-dsh")
    with launch_app(desktop, env, "flatpak_no_dsh"):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(
            lambda: has_text(desktop, root, "Built-in"),
            "init page after missing ~/.dsh in Flatpak",
            timeout=15,
        )
