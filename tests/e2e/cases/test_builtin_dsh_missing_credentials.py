"""Exercise the built-in connection from the native setup page."""

from subprocess import Popen

from desktop import Desktop, wait_for


def press(desktop: Desktop, root: tuple[str, str], name: str, key: int = 0xFF0D):
    """Use Tab (keysym 0xFF09) to focus a named control.

    Press the requested key, which defaults to Return (keysym 0xFF0D).
    """
    wait_for(lambda: desktop.find(root, name), name)
    for _ in range(24):
        if any(
            desktop.get(node, "Accessible.GetState")[0] & (1 << 12)
            for _, node, _, label in desktop.tree(root)
            if label == name
        ):
            desktop.key(key)
            return
        desktop.key(0xFF09)
    raise AssertionError(f"Could not focus {name}")


def missing_credentials(desktop: Desktop, root: tuple[str, str]):
    """Match the submitted message and provider error in the chat transcript."""
    for _, node, _, _ in desktop.tree(root):
        if "org.a11y.atspi.Text" not in desktop.get(node, "Accessible.GetInterfaces"):
            continue
        text = desktop.get(node, "Text.GetText", "ii", 0, -1)
        lines = text.splitlines()
        if "Hello" in lines and "MISSING_CREDENTIAL" in lines:
            return "no API key for provider route" in text
    return False


def test_builtin_dsh_rejects_message_without_credentials(
    desktop: Desktop, app: Popen[bytes]
):
    """The real chat must report that credentials are missing after Send."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    press(desktop, root, "Use the Built-in dsh web")
    press(desktop, root, "Choose workspace")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    composer = "Describe what you want to build, / commands, @ files or sessions"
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
        lambda: missing_credentials(desktop, root),
        "Hello and the MISSING_CREDENTIAL error in the chat transcript",
    )
