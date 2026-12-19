"""Exercise the built-in connection from the native setup page."""

from subprocess import Popen

from common.desktop import (
    COMPOSER,
    Desktop,
    open_workspace,
    press,
    transcript,
    wait_for,
)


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
    press(desktop, root, composer, 0xFFE1)  # Focus the composer without typing.

    def composer_height():
        node = desktop.find(root, composer)
        return desktop.get(node, "Component.GetExtents", "u", 1)[3] if node else 0

    original_height = wait_for(composer_height, "the composer layout")
    for key, expected in (
        (ord("="), lambda height: height > original_height),
        (ord("0"), lambda height: height == original_height),
    ):
        desktop.notify("NotifyKeyboardKeysym", "ub", 0xFFE3, True)  # Control_L
        try:
            desktop.key(key)
        finally:
            desktop.notify("NotifyKeyboardKeysym", "ub", 0xFFE3, False)
        wait_for(lambda: expected(composer_height()), "browser zoom to change")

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
