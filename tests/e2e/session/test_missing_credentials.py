"""Exercise the built-in connection from the native setup page."""

from subprocess import Popen

import pytest
from common.desktop import (
    COMPOSER,
    Desktop,
    open_workspace,
    press,
    transcript,
    wait_for,
)

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.domain_connect,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]


def test_builtin_dsh_rejects_message_without_credentials(
    desktop: Desktop, app: Popen[bytes]
):
    """The real chat must report that credentials are missing after Send."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    press(desktop, root, "Use the Built-in dsh web")
    # The workspace picker can appear before the first-run dialog takes focus.
    wait_for(lambda: desktop.do_action(root, "Continue"), "preview notice")
    started = wait_for(lambda: desktop.find(root, "Get started"), "onboarding")
    assert desktop.do_action(started, "Close")
    wait_for(lambda: not desktop.find(root, "Get started"), "onboarding dismissal")
    open_workspace(desktop, root)
    composer = COMPOSER

    def composer_height():
        node = desktop.find(root, composer)
        return desktop.get(node, "Component.GetExtents", "u", 1)[3] if node else 0

    # Native Ctrl+=/Ctrl+0 belong to dsh's own font-size shortcuts now; browser
    # page zoom still runs through the GTK zoom actions.
    original_height = wait_for(composer_height, "the composer layout")
    desktop.activate("zoom-in", object_path="/io/github/leavers/dsh_adw/window/1")
    wait_for(lambda: composer_height() > original_height, "browser zoom in")
    desktop.activate("zoom-reset", object_path="/io/github/leavers/dsh_adw/window/1")
    wait_for(lambda: composer_height() == original_height, "browser zoom reset")

    for char in "Hello":
        desktop.key(ord(char))
    press(desktop, root, "Send message")
    wait_for(
        lambda: any(
            "Hello" in lines and "MISSING_CREDENTIAL" in lines
            for lines in map(str.splitlines, transcript(desktop, root))
        ),
        "Hello and the MISSING_CREDENTIAL error in the chat transcript",
    )
