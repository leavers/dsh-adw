"""Prove the installed app renders the built-in web page."""

from __future__ import annotations

from time import monotonic

import pytest
from common.a11y import find_app, find_node, wait_for
from common.compositors import StartedCompositor
from jeepney.io.blocking import DBusConnection

pytestmark = [
    pytest.mark.domain_packaging,
    pytest.mark.domain_session,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_package,
]

TITLE = "DeepSeek Harness"
BUDGET = 30  # seconds for the page to render once the app is running


def test_builtin_page_renders(bus: DBusConnection, instance: StartedCompositor) -> None:
    """The web view paints the built-in page within the budget."""
    started = monotonic()
    root = wait_for(lambda: find_app(bus), "dsh-adw to register", timeout=BUDGET)
    # The title, not just any document: WebKit's error page and a wrong URL
    # both paint a document with text, and neither is the built-in page.
    try:
        wait_for(
            lambda: find_node(bus, root, TITLE),
            "the built-in page to render",
            timeout=BUDGET,
        )
    except AssertionError:
        # The app log says why no page appeared, and it is the only evidence a
        # CI run leaves behind.
        print(instance.log_tail())
        raise
    assert instance.process.poll() is None, "the app exited while rendering"
    print(f"page rendered in {monotonic() - started:.1f}s")
