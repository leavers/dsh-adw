"""Prove the installed app renders the built-in web page."""

from pathlib import Path
from subprocess import Popen
from time import monotonic

from a11y import app as application
from a11y import titled, wait_for
from conftest import BUDGET, TITLE
from jeepney.io.blocking import DBusConnection


def test_builtin_page_renders(
    bus: DBusConnection, instance: Popen[bytes], app_log: Path
):
    """The web view paints the built-in page within the budget."""
    started = monotonic()
    root = wait_for(lambda: application(bus, "dsh-adw"), "dsh-adw to register")
    # The title, not just any document: WebKit's error page and a wrong URL
    # both paint a document with text, and neither is the built-in page.
    try:
        wait_for(
            lambda: titled(bus, root, TITLE),
            "the built-in page to render",
            timeout=BUDGET,
        )
    except AssertionError:
        # The app log says why no page appeared, and it is the only evidence a
        # CI run leaves behind.
        print(app_log.read_text(errors="replace"))
        raise
    assert instance.poll() is None, "the app exited while rendering"
    print(f"page rendered in {monotonic() - started:.1f}s")
