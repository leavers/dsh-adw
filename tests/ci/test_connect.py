"""Manual URL connection and failure toast tests."""

from __future__ import annotations

import socket
from pathlib import Path

from common.a11y import wait_for
from common.desktop import Desktop, launch_app
from common.marks import compositor

from .helpers import ci_env, dsh_html, has_text, start_html_server

pytestmark = [compositor("weston")]


def _unused_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def test_manual_url_connect_success(desktop: Desktop, tmp_path: Path) -> None:
    """Entering a valid `dsh web` URL opens the page inside the window."""
    routes = {"/": (200, dsh_html("MANUAL_CONNECTED_OK"))}
    env = ci_env(tmp_path)
    with (
        start_html_server(routes) as base,
        launch_app(desktop, env, "manual_ok"),
    ):
        root = wait_for(desktop.application, "dsh-adw application")
        wait_for(
            lambda: desktop.set_entry_text(root, "dsh web URL", f"{base}/"),
            "dsh web URL entry",
        )
        wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")
        wait_for(
            lambda: has_text(desktop, root, "MANUAL_CONNECTED_OK"),
            "connected web view content",
        )


def test_manual_url_failure_toasts(desktop: Desktop, tmp_path: Path) -> None:
    """Non-dsh HTTP, auth-required 401, and offline addresses show distinct toasts."""
    routes = {
        "/plain": (200, "<html><title>Other App</title><body>hello</body></html>"),
        "/auth": (401, "<html><body>dsh web authentication required</body></html>"),
    }
    env = ci_env(tmp_path)
    dead_port = _unused_port()
    with (
        start_html_server(routes) as base,
        launch_app(desktop, env, "manual_failures"),
    ):
        root = wait_for(desktop.application, "dsh-adw application")

        cases = (
            (f"{base}/plain", "That address is not a dsh web server."),
            (
                f"{base}/auth",
                "This dsh web needs a token. "
                "Copy the URL with ?token= and paste it here.",
            ),
            (
                f"http://127.0.0.1:{dead_port}/",
                "That address could not be reached.",
            ),
        )
        for url, expected_toast in cases:
            wait_for(
                lambda target=url: desktop.set_entry_text(root, "dsh web URL", target),
                f"URL entry for {url}",
            )
            wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")
            wait_for(
                lambda msg=expected_toast: has_text(desktop, root, msg),
                f"toast {expected_toast!r}",
            )
