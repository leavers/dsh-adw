"""Prove the installed app renders the built-in web page."""

from subprocess import Popen
from time import monotonic

from a11y import app as application
from a11y import document, text, wait_for
from conftest import BUDGET
from jeepney.io.blocking import DBusConnection


def test_builtin_page_renders(bus: DBusConnection, instance: Popen[bytes]):
    """The web view paints the built-in page within the budget."""
    started = monotonic()
    root = wait_for(lambda: application(bus, "dsh-adw"), "dsh-adw to register")

    def painted():
        # WebKit publishes the document node as soon as it starts, so the text
        # is what separates a rendering page from a blank one.
        page = document(bus, root)
        return page if page and text(bus, page).strip() else None

    wait_for(painted, "the built-in page to render", timeout=BUDGET)
    assert instance.poll() is None, "the app exited while rendering"
    print(f"page rendered in {monotonic() - started:.1f}s")
