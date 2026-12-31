"""Native accelerators stay minimal while dsh shortcuts run through the bridge."""

import ast
import json
import os
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path
from subprocess import Popen
from time import sleep

import pytest
from common.desktop import COMPOSER, Desktop, Node, launch_app, press, wait_for
from common.dsh_runtime import resolve_host_runtime
from common.services.process import spawn
from common.target import AppTarget

pytestmark = [
    pytest.mark.domain_window,
    pytest.mark.domain_prefs,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

CONTROL = 0xFFE3
SHIFT = 0xFFE1
F1 = 0xFFBE
F11 = 0xFFC8
ESCAPE = 0xFF1B
TAB = 0xFF09
RETURN = 0xFF0D
SCHEMA = "io.github.leavers.dsh-adw"
WINDOW_OBJECT_PATH = "/io/github/leavers/dsh_adw/window/1"


@contextmanager
def dsh_server(stack: ExitStack, env: dict[str, str]) -> Iterator[str]:
    """Serve one real built-in dsh web runtime and yield its token URL."""
    runtime = resolve_host_runtime()
    entry_script = (
        runtime / "dsh" / "node_modules" / "@deepseek-ai" / "dsh" / "lib" / "bin.js"
    )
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

    yield wait_for(server_url, "dsh web server URL")


def dsh_env(tmp_path: Path) -> dict[str, str]:
    """Return an isolated environment for manual dsh connections."""
    return AppTarget.current().prepare_env(
        tmp_path,
        need_runtime=True,
        extra={
            "GSETTINGS_BACKEND": "keyfile",
            "DSH_HOME": str(tmp_path / ".dsh"),
            "DSH_TELEMETRY_DISABLED": "1",
        },
    )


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


def dismiss_onboarding(desktop: Desktop, root: Node) -> bool:
    """Close Preview Notice, Get started, or API-key setup modals when visible."""
    if desktop.do_action(root, "Continue"):
        sleep(0.2)
        return True
    for heading in ("Get started", "Add API Key"):
        node = desktop.find(root, heading)
        if node is not None and desktop.do_action(node, "Close"):
            sleep(0.2)
            return True
    return False


def preset_manual_url(env: dict[str, str], url: str) -> None:
    """Configure manual mode with `url` so a fresh process connects without clicking."""
    AppTarget.current().gsettings(env, "set", SCHEMA, "default-mode", "manual")
    AppTarget.current().gsettings(env, "set", SCHEMA, "manual-url", url)


def open_workspace_resilient(desktop: Desktop, root: Node) -> None:
    """Pick the `workspace` folder and open it, closing any API-key modal on the way."""
    wait_for(
        lambda: (
            not dismiss_onboarding(desktop, root)
            and desktop.do_action(root, "Choose workspace")
        ),
        "Choose workspace",
    )
    wait_for(lambda: desktop.find(root, "Open"), "workspace dialog")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    for _ in range(40):
        if desktop.find(root, COMPOSER) is not None and not dialog_open(root, desktop):
            dismiss_onboarding(desktop, root)
            if desktop.find(root, COMPOSER) is not None:
                break
        dismiss_onboarding(desktop, root)
        sleep(0.25)
    wait_for(lambda: desktop.find(root, COMPOSER), "workspace composer", timeout=30)
    focus_composer(desktop, root)


def connect_manual(desktop: Desktop, root: Node, url: str) -> None:
    """Connect to a manual dsh URL (or resume the auto-connected session)."""
    dismiss_onboarding(desktop, root)
    if desktop.find(root, COMPOSER) is not None:
        focus_composer(desktop, root)
        return

    def landed() -> bool:
        dismiss_onboarding(desktop, root)
        return (
            desktop.find(root, COMPOSER) is not None
            or desktop.find(root, "Choose workspace") is not None
            or desktop.find(root, "dsh web URL") is not None
        )

    wait_for(landed, "dsh page or connect form", timeout=45)
    if (
        desktop.find(root, COMPOSER) is None
        and desktop.find(root, "Choose workspace") is None
        and desktop.find(root, "dsh web URL") is not None
    ):
        entry = desktop.find(root, "dsh web URL")
        assert entry is not None
        desktop.click(entry)
        desktop.chord(ord("a"), CONTROL)
        desktop.key(0xFF08)  # Backspace clears the entry.
        desktop.type_text(url)
        desktop.key(RETURN)

    def reached() -> bool:
        dismiss_onboarding(desktop, root)
        return (
            desktop.find(root, COMPOSER) is not None
            or desktop.find(root, "Choose workspace") is not None
        )

    wait_for(reached, "workspace prompt or composer", timeout=45)
    if desktop.find(root, COMPOSER) is None:
        open_workspace_resilient(desktop, root)
    focus_composer(desktop, root)


def node_visible(desktop: Desktop, node: Node) -> bool:
    """Return whether an accessible node is visible with on-screen extents."""
    try:
        _, _, width, height = desktop.get(node, "Component.GetExtents", "u", 1)
    except Exception:
        return False
    return width > 0 and height > 0


def showing_action(desktop: Desktop, root: Node, label: str) -> Node | None:
    """Return a visible ACTION node named `label` (skips labels and background tabs)."""
    candidates = []
    for _, node, role, name in desktop.tree(root):
        if name != label or role == "label" or not node_visible(desktop, node):
            continue
        try:
            if "org.a11y.atspi.Action" in desktop.get(node, "Accessible.GetInterfaces"):
                candidates.append(node)
        except Exception:
            continue
    return candidates[0] if candidates else None


def focus_and_press(desktop: Desktop, root: Node, label: str) -> None:
    """Tab until a visible widget named `label` has keyboard focus, then press Enter."""

    def focused() -> bool:
        node = showing_action(desktop, root, label)
        if node is None:
            return False
        try:
            return bool(desktop.get(node, "Accessible.GetState")[0] & (1 << 12))
        except Exception:
            return False

    if not focused():
        for _ in range(30):
            desktop.key(TAB)
            if focused():
                break
    if not focused():
        raise AssertionError(f"could not focus {label}")
    desktop.key(RETURN)


def focus_composer(desktop: Desktop, root: Node) -> None:
    """Click the composer so region dispatch sees the page."""

    def found() -> Node | None:
        composer = desktop.find(root, COMPOSER)
        if composer is not None:
            return composer
        dismiss_onboarding(desktop, root)
        return None

    composer = wait_for(found, "composer focus target")
    desktop.click(composer)
    sleep(0.2)


def dialog_open(root: Node, desktop: Desktop) -> bool:
    """Return whether the shortcuts dialog's search input is visible."""
    node = desktop.find(root, "Search shortcuts")
    if node is None:
        return False
    return bool(desktop.get(node, "Accessible.GetState")[0] & (1 << 25))


def open_shortcuts_dialog(desktop: Desktop, root: Node) -> None:
    """Open the official keyboard shortcuts dialog with Ctrl+/ on the composer."""
    if not dialog_open(root, desktop):
        focus_composer(desktop, root)
        desktop.chord(ord("/"))
    wait_for(lambda: dialog_open(root, desktop), "shortcuts dialog")


def open_edit_recorder(desktop: Desktop, root: Node, label: str) -> Node:
    """Open the inline shortcut editor for `label` and focus its recorder."""
    open_shortcuts_dialog(desktop, root)
    label_full = f"Edit shortcut for {label}"

    def do_edit() -> bool:
        if showing_action(desktop, root, "Press a shortcut") is not None:
            return True
        focus_and_press(desktop, root, label_full)
        sleep(0.2)
        return showing_action(desktop, root, "Press a shortcut") is not None

    wait_for(do_edit, f"open Edit {label}")
    for _ in range(25):
        recorder = showing_action(desktop, root, "Press a shortcut")
        if recorder is not None:
            states = desktop.get(recorder, "Accessible.GetState")[0]
            if states & (1 << 12):  # FOCUSED
                return recorder
        desktop.key(TAB)
        sleep(0.1)
    raise AssertionError("recorder button never received keyboard focus")


def close_shortcuts_dialog(desktop: Desktop, root: Node, label: str) -> None:
    """Escape out of the inline editor and click Close to dismiss the dialog."""
    if showing_action(desktop, root, "Press a shortcut") is not None:
        desktop.key(ESCAPE)
        wait_for(
            lambda: (
                showing_action(desktop, root, f"Edit shortcut for {label}") is not None
            ),
            "inline shortcut editor to close",
        )
    focus_and_press(desktop, root, "Close keyboard shortcuts")
    wait_for(
        lambda: not dialog_open(root, desktop),
        "shortcuts reference dialog to close",
    )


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
    assert menu is not None, "main menu button missing"
    assert desktop.get(menu, "Action.DoAction", "i", 0)
    sleep(0.5)
    labels = {label for _, _, _, label in desktop.tree(root) if label}
    assert not any("Keyboard Shortcuts" in label for label in labels), labels
    desktop.key(ESCAPE)
    sleep(0.3)

    desktop.key(F1)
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
    focus_composer(desktop, root)
    open_edit_recorder(desktop, root, "Open keyboard shortcuts")
    desktop.chord(ord("J"), CONTROL, SHIFT)
    wait_for(
        lambda: stored_bindings(env).get("shortcuts.open", {}).get("code") == "KeyJ",
        "shortcut-bindings GSettings write",
    )
    close_shortcuts_dialog(desktop, root, "Open keyboard shortcuts")


def verify_rebound_and_ctrl_w_modal(desktop: Desktop, root: Node) -> None:
    """Verify the custom chord replaced Ctrl+/ and Ctrl+W closes a dsh modal."""
    focus_composer(desktop, root)
    desktop.chord(ord("/"))
    sleep(0.6)
    assert not showing_action(
        desktop, root, "Edit shortcut for Open keyboard shortcuts"
    )
    desktop.chord(ord("J"), CONTROL, SHIFT)
    wait_for(
        lambda: showing_action(
            desktop, root, "Edit shortcut for Open keyboard shortcuts"
        ),
        "custom Ctrl+Shift+J opens shortcuts",
    )
    desktop.key(ESCAPE)
    wait_for(
        lambda: not dialog_open(root, desktop),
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
    env = dsh_env(tmp_path)
    with ExitStack() as stack:
        url = stack.enter_context(dsh_server(stack, env))
        preset_manual_url(env, url)
        with launch_app(desktop, env, "shortcut-bridge") as first:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)
            rebind_open_shortcut(desktop, env, root)
            verify_rebound_and_ctrl_w_modal(desktop, root)
            assert first.poll() is None
            desktop.chord(ord("q"))
            wait_for(lambda: first.poll() is not None, "first app to quit cleanly")

        with launch_app(desktop, env, "shortcut-bridge-reload") as second:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)
            focus_composer(desktop, root)
            desktop.chord(ord("J"), CONTROL, SHIFT)
            wait_for(
                lambda: showing_action(
                    desktop, root, "Edit shortcut for Open keyboard shortcuts"
                ),
                "persisted Ctrl+Shift+J in fresh process",
                timeout=10,
            )
            assert second.poll() is None


def test_recording_pauses_native_accels_and_ctrl_w_closes_tab(
    desktop: Desktop, tmp_path: Path
):
    """F11/Ctrl+Q stay inert during recording; Ctrl+W closes the current tab."""
    env = dsh_env(tmp_path)
    with ExitStack() as stack:
        url = stack.enter_context(dsh_server(stack, env))
        with launch_app(desktop, env, "shortcut-recording") as proc:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)
            focus_composer(desktop, root)

            # Open a second GTK tab so Ctrl+W outside modals has a tab to close.
            desktop.activate("new-tab", object_path=WINDOW_OBJECT_PATH)
            wait_for(lambda: desktop.count(root, role="tab") == 2, "second GTK tab")
            # Switch back to the original connected tab (first tab in tree order).
            first_tab = next(
                node for _, node, role, _ in desktop.tree(root) if role == "tab"
            )
            desktop.click(first_tab)
            focus_composer(desktop, root)

            # Enter recording for session.new; F11 and Ctrl+Q must stay inert.
            open_edit_recorder(desktop, root, "New Session")
            sleep(0.4)  # Allow recording(true) IPC to reach the native bridge.
            height = window_height(desktop, root)
            desktop.key(F11)
            sleep(0.5)
            assert window_height(desktop, root) == height, "F11 fired while recording"
            desktop.chord(ord("q"))
            sleep(0.5)
            assert proc.poll() is None, "Ctrl+Q quit the app while recording"
            close_shortcuts_dialog(desktop, root, "New Session")

            # Once recording ends, native accelerators are restored.
            focus_composer(desktop, root)
            desktop.key(F11)
            wait_for(
                lambda: window_height(desktop, root) > height,
                "F11 restored after recording",
            )
            desktop.key(F11)
            wait_for(
                lambda: window_height(desktop, root) == height, "F11 windowed again"
            )

            # Ctrl+W with no modal closes the current GTK tab through the bridge.
            focus_composer(desktop, root)
            desktop.chord(ord("w"))
            wait_for(
                lambda: desktop.count(root, role="tab") == 1, "Ctrl+W closes one tab"
            )
            assert desktop.count(root, role="window") == 1, "window closed with 2 tabs"
            assert proc.poll() is None


def test_shortcut_edits_sync_across_open_tabs(desktop: Desktop, tmp_path: Path):
    """An override saved in one tab takes effect in an already-open sibling tab."""
    env = dsh_env(tmp_path)
    with ExitStack() as stack:
        url = stack.enter_context(dsh_server(stack, env))
        with launch_app(desktop, env, "shortcut-sync") as proc:
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            connect_manual(desktop, root, url)

            # Open a second tab through the real New Tab -> Open URL flow.
            desktop.activate("open-url", ("s", url), object_path=WINDOW_OBJECT_PATH)
            wait_for(lambda: desktop.count(root, role="tab") == 2, "second tab open")
            connect_manual(desktop, root, url)

            # Rebind shortcuts.open in the second tab.
            open_edit_recorder(desktop, root, "Open keyboard shortcuts")
            desktop.chord(ord("J"), CONTROL, SHIFT)
            wait_for(
                lambda: (
                    stored_bindings(env).get("shortcuts.open", {}).get("code") == "KeyJ"
                ),
                "shortcuts.open rebind persisted from tab 2",
            )
            close_shortcuts_dialog(desktop, root, "Open keyboard shortcuts")

            # Switch to the first (already-loaded) tab and use the new chord there.
            desktop.chord(TAB, CONTROL)
            sleep(0.3)
            focus_composer(desktop, root)
            desktop.chord(ord("J"), CONTROL, SHIFT)
            wait_for(
                lambda: showing_action(
                    desktop, root, "Edit shortcut for Open keyboard shortcuts"
                ),
                "tab 1 adopts tab 2's shortcut override via GSettings sync",
            )
            assert proc.poll() is None
