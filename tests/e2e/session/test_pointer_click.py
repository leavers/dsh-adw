"""Reach the chat page with the real pointer instead of Tab and Enter."""

from subprocess import Popen

from common.desktop import Desktop, wait_for


def test_pointer_click_opens_the_chat_page(desktop: Desktop, app: Popen[bytes]):
    """Clicking the built-in row must do what Tab plus Enter does."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    row = wait_for(lambda: desktop.find(root, "Use the Built-in dsh web"), "row")
    desktop.click(row)
    wait_for(
        lambda: (
            desktop.find(root, "Choose workspace")
            or desktop.find(root, "Continue")
            or desktop.find(root, "Get started")
        ),
        "the chat page to open after a real click",
    )
