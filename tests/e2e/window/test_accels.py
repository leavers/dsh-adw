"""Native accelerators stay minimal while dsh shortcuts run through the bridge."""

import ast
import json
import os
from contextlib import ExitStack
from pathlib import Path
from subprocess import Popen
from time import sleep

from common.a11y import spawn
from common.desktop import COMPOSER, Desktop, Node, launch_app, open_workspace, wait_for
from common.dsh_runtime import resolve_host_runtime
from common.target import AppTarget

CONTROL = 0xFFE3
SHIFT = 0xFFE1
F11 = 0xFFC8
ESCAPE = 0xFF1B
RETURN = 0xFF0D
SCHEMA = "io.github.leavers.dsh-adw"


def window_height(desktop: Desktop, root: Node) -> int:
    """Return the window height so F11 can be told apart from a no-op."""
    node = next(
        (node for _, node, role, _ in desktop.tree(root) if role == "window"), None
    )
    assert node is not None
    return int(desktop.get(node, "Component.GetExtents", "u", 1)[3])


def stored_bindings(env: dict[str, str]) -> dict:
    """Read the persisted ShortcutDocument from the isolated GSettings keyfile."""
    raw = AppTarget.current().gsettings(env, "get", SCHEMA, "shortcut-bindings")
    unwrapped = ast.literal_eval(raw) if raw.startswith(("'", '"')) else ""
    document = json.loads(unwrapped) if unwrapped.strip() else {}
    return document.get("profiles", {}).get("desktop:linux", {})


def dismiss_onboarding(desktop: Desktop, root: Node) -> None:
    """Close preview and get-started overlays so dsh shortcut modals can open."""
    if desktop.do_action(root, "Continue"):
        return
    if desktop.find(root, "Get started") is None:
        return
    for _, node, _, label in desktop.tree(root):
        if label == "Close" and desktop.get(node, "Action.DoAction", "i", 0):
            break


def connect_manual(desktop: Desktop, root: Node, url: str) -> None:
    """Connect to an external dsh server via the manual URL row."""
    entry = wait_for(lambda: desktop.find(root, "dsh web URL"), "dsh web URL row")
    assert entry is not None
    desktop.click(entry)
    desktop.type_text(url)
    desktop.key(RETURN)

    def ready() -> bool:
        dismiss_onboarding(desktop, root)
        return (
            desktop.find(root, COMPOSER) is not None
            or desktop.find(root, "Choose workspace") is not None
        )

    wait_for(ready, "workspace prompt or composer", timeout=45)
    if not desktop.find(root, COMPOSER):
        open_workspace(desktop, root)
    wait_for(lambda: desktop.find(root, COMPOSER), "dsh composer", timeout=45)
    sleep(0.5)


def test_native_only_ctrl_q_f11_f1(desktop: Desktop, app: Popen[bytes]):
    """Ctrl+, and Ctrl+? no longer open GTK dialogs; F1, F11, and Ctrl+Q still work."""
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")

    desktop.chord(ord(","))
    desktop.chord(ord("?"))
    sleep(0.5)
    assert not desktop.find(root, "Fonts"), "Ctrl+, opened native Preferences"
    assert not desktop.find(root, "Keyboard Shortcuts"), (
        "Ctrl+? opened native shortcuts"
    )

    menu = desktop.find(root, "Main Menu", "toggle button")
    if menu is not None:
        assert desktop.get(menu, "Action.DoAction", "i", 0)
        sleep(0.5)
        labels = {label for _, _, _, label in desktop.tree(root) if label}
        assert not any("Keyboard Shortcuts" in label for label in labels), labels
        desktop.key(ESCAPE)
        sleep(0.3)

    desktop.key(0xFFBE)  # F1 opens About.
    wait_for(lambda: desktop.find(root, "Details", "list item"), "About from F1")
    desktop.key(ESCAPE)
    wait_for(lambda: not desktop.find(root, "Details", "list item"), "About to close")

    height = window_height(desktop, root)
    desktop.key(F11)
    wait_for(lambda: window_height(desktop, root) > height, "F11 fullscreen")
    desktop.key(F11)
    wait_for(lambda: window_height(desktop, root) == height, "F11 windowed")

    desktop.chord(ord("q"))
    wait_for(lambda: app.poll() is not None, "Ctrl+Q to quit")


def rebind_open_shortcut(desktop: Desktop, env: dict[str, str], root: Node) -> None:
    """Rebind shortcuts.open to Ctrl+Shift+J through dsh's own recorder."""
    desktop.chord(ord("/"))
    edit_entry = wait_for(
        lambda: desktop.find(root, "Edit shortcut for Open keyboard shortcuts"),
        "Edit shortcut for Open keyboard shortcuts",
    )
    assert edit_entry is not None
    assert desktop.get(edit_entry, "Action.DoAction", "i", 0)
    for _ in range(20):
        nodes = [
            n for _, n, _, label in desktop.tree(root) if label == "Press a shortcut"
        ]
        if nodes and desktop.get(nodes[0], "Accessible.GetState")[0] & (1 << 12):
            break
        desktop.key(0xFF09)
    desktop.chord(ord("J"), CONTROL, SHIFT)
    wait_for(
        lambda: stored_bindings(env).get("shortcuts.open", {}).get("code") == "KeyJ",
        "shortcut-bindings GSettings write",
    )
    desktop.key(ESCAPE)
    wait_for(
        lambda: not desktop.find(root, "Edit shortcut for Open keyboard shortcuts"),
        "shortcut recorder to close",
    )
    desktop.key(ESCAPE)
    wait_for(
        lambda: not desktop.find(root, "Open keyboard shortcuts"),
        "shortcuts dialog to close",
    )


def verify_rebound_and_ctrl_w(desktop: Desktop, root: Node) -> None:
    """Verify the custom chord replaced Ctrl+/ and Ctrl+W closes a dsh modal."""
    desktop.chord(ord("/"))
    sleep(0.6)
    assert not desktop.find(root, "Edit shortcut for Open keyboard shortcuts")
    desktop.chord(ord("J"), CONTROL, SHIFT)
    wait_for(
        lambda: desktop.find(root, "Edit shortcut for Open keyboard shortcuts"),
        "custom Ctrl+Shift+J opens shortcuts",
    )
    desktop.key(ESCAPE)
    wait_for(
        lambda: not desktop.find(root, "Open keyboard shortcuts"),
        "shortcuts dialog closed",
    )

    desktop.chord(ord(","))
    wait_for(
        lambda: desktop.find(root, "Open configuration file"), "dsh settings dialog"
    )
    desktop.chord(ord("w"))
    wait_for(
        lambda: not desktop.find(root, "Open configuration file"), "Ctrl+W closed modal"
    )
    assert desktop.count(root, role="window") == 1


def test_dsh_shortcuts_bridge_edit_and_persist(desktop: Desktop, tmp_path: Path):
    """Ctrl+/ edits persist to GSettings and Ctrl+W runs dsh's desktop page.close."""
    env = AppTarget.current().prepare_env(
        tmp_path,
        need_runtime=True,
        extra={
            "GSETTINGS_BACKEND": "keyfile",
            "DSH_HOME": str(tmp_path / ".dsh"),
            "DSH_TELEMETRY_DISABLED": "1",
        },
    )
    runtime = resolve_host_runtime()
    entry_script = (
        runtime / "dsh" / "node_modules" / "@deepseek-ai" / "dsh" / "lib" / "bin.js"
    )

    with ExitStack() as stack:
        _, log = spawn(
            stack,
            "shortcut-dsh-server",
            [
                runtime / "node" / "bin" / "node",
                entry_script,
                "web",
                "--no-open",
                "--port",
                "0",
            ],
            env,
        )

        def server_url() -> str:
            text = os.pread(log.fileno(), 32768, 0).decode(errors="replace")
            for line in text.splitlines():
                if "dsh web: " in line and "token=" in line:
                    return line.split("dsh web: ", 1)[1].strip()
            return ""

        url = wait_for(server_url, "dsh web server URL")
        with launch_app(desktop, env, "shortcut-bridge") as first:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)
            rebind_open_shortcut(desktop, env, root)
            verify_rebound_and_ctrl_w(desktop, root)
            assert first.poll() is None
            desktop.chord(ord("q"))
            wait_for(lambda: first.poll() is not None, "first app to quit cleanly")

        with launch_app(desktop, env, "shortcut-bridge-reload") as second:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)
            desktop.click(desktop.find(root, COMPOSER))
            sleep(0.3)
            desktop.chord(ord("J"), CONTROL, SHIFT)
            wait_for(
                lambda: desktop.find(root, "Edit shortcut for Open keyboard shortcuts"),
                "persisted Ctrl+Shift+J in fresh process",
                timeout=10,
            )
            assert second.poll() is None
