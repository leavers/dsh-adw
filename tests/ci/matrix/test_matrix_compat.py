"""End-to-end dsh compatibility matrix tests (marked for the matrix job)."""

from __future__ import annotations

import http.cookiejar
import json
import os
import re
import urllib.request
from pathlib import Path

from common.a11y import wait_for
from common.ci_guards import CI_CONFIG_ATTR, resolve_skip_reason
from common.desktop import Desktop, Node, launch_app, press
from common.marks import ci_config, compositor, duration_limit
from common.narration import NarrationCue
from pytest import fail

from ..helpers import ci_env, gsettings, has_text

pytestmark = [compositor("weston")]

WARNING_PREFIX = "This dsh version is not verified"
BAD_URL_TOASTS = ("That address is not a dsh web server.", "Token rejected.")


@ci_config(includes=["matrix"], reason="Runs only in the dsh compatibility matrix job.")
@duration_limit(600)
def test_matrix_release_pin_builtin(desktop: Desktop, tmp_path: Path) -> None:
    """Built-in pinned dsh starts and reaches its UI without a warning banner."""
    expected = os.environ.get("DSH_MATRIX_EXPECT_VERSION", "")
    if not expected:
        fail("DSH_MATRIX_EXPECT_VERSION must be set")
    env = ci_env(tmp_path, need_runtime=True)
    gsettings(env, "set", "io.github.leavers.dsh-adw", "default-mode", "builtin-dsh")
    with launch_app(desktop, env, "matrix_builtin"):
        root = wait_for(desktop.application, "dsh-adw application")
        desktop.narrate(
            f"Start built-in pinned dsh {expected}",
            NarrationCue(expect="Built-in dsh UI loads without compatibility banner"),
        )
        try:
            wait_for(lambda: _dsh_ui_ready(desktop, root), "auto builtin", timeout=20)
        except AssertionError:
            press(desktop, root, "Use the Built-in dsh web")
            wait_for(
                lambda: _dsh_ui_ready(desktop, root),
                "built-in dsh UI",
                timeout=120,
            )
        runtime_pkg = (
            Path(env["XDG_DATA_HOME"])
            / "dsh-adw/runtime/dsh/node_modules/@deepseek-ai/dsh/package.json"
        )
        installed = json.loads(runtime_pkg.read_text(encoding="utf-8"))["version"]
        assert installed == expected, f"running dsh {installed} != pin {expected}"
        assert not has_text(desktop, root, WARNING_PREFIX)


@ci_config(includes=["matrix"], reason="Runs only in the dsh compatibility matrix job.")
@duration_limit(600)
def test_matrix_candidate_manual_url(desktop: Desktop, tmp_path: Path) -> None:
    """Candidate `dsh web` loads over manual URL and reports its boot version."""
    url = os.environ.get("DSH_MATRIX_CANDIDATE_URL", "")
    expected = os.environ.get("DSH_MATRIX_EXPECT_VERSION", "")
    if not url or not expected:
        fail("DSH_MATRIX_CANDIDATE_URL and DSH_MATRIX_EXPECT_VERSION must be set")
    boot_version = _boot_version(url)
    assert boot_version == expected, f"__DSH_BOOT__ {boot_version} != {expected}"
    env = ci_env(tmp_path)
    with launch_app(desktop, env, "matrix_manual"):
        root = wait_for(desktop.application, "dsh-adw application")
        desktop.narrate(
            f"Connect manually to candidate dsh {expected} at {url}",
            NarrationCue(expect="Candidate dsh UI loads successfully"),
        )
        wait_for(
            lambda: desktop.set_entry_text(root, "dsh web URL", url),
            "dsh web URL entry",
        )
        wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")
        wait_for(lambda: _dsh_ui_ready(desktop, root), "candidate dsh UI", timeout=90)
        for toast in BAD_URL_TOASTS:
            assert not has_text(desktop, root, toast), f"unexpected toast: {toast}"


@ci_config(includes=["matrix"], reason="Verifies matrix-only CI guard metadata.")
def test_matrix_ci_config_guard() -> None:
    """The guard decorator is present and does not skip under GITHUB_JOB=matrix."""
    assert CI_CONFIG_ATTR in test_matrix_ci_config_guard.__dict__
    env = {"GITHUB_ACTIONS": "true", "GITHUB_JOB": "matrix"}
    assert resolve_skip_reason(test_matrix_ci_config_guard, None, environ=env) is None


def _boot_version(url: str) -> str | None:
    jar = http.cookiejar.CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    with opener.open(url, timeout=15) as response:
        html = response.read().decode("utf-8", errors="replace")
    match = re.search(r'"release"\s*:\s*\{[^}]*"version"\s*:\s*"([^"]+)"', html)
    return match.group(1) if match else None


def _dsh_ui_ready(desktop: Desktop, root: Node) -> bool:
    if desktop.find(root, "Continue"):
        desktop.do_action(root, "Continue")
        return False
    started = desktop.find(root, "Get started")
    if started is not None:
        desktop.do_action(started, "Close")
        return False
    return desktop.find(root, "Choose workspace") is not None
