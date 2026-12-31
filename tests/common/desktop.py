"""Talk to the active test compositor and its accessibility bus, never the host's."""

from __future__ import annotations

import json
import os
import sys
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path
from subprocess import Popen
from time import sleep
from typing import Any

from jeepney import MatchRule
from jeepney.io.blocking import open_dbus_connection
from jeepney.wrappers import DBusErrorResponse

from .a11y import (
    ACCESS,
    ACCESSIBLE,
    DBUS_BUS,
    PROPERTIES,
    ROOT,
    Node,
    accessible_name,
    activate_gtk_action,
    connect_a11y,
    do_action,
    find_app,
    find_node,
    get_a11y,
    set_entry_text,
    walk_tree,
)
from .compositors import BaseCompositor, GnomeShellCompositor, StartedCompositor
from .narration import (
    NarrationCue,
    build_overlay_script,
    clear_overlay_script,
    load_config,
    parse_hold,
)
from .services.dbus import Endpoint, call, wait_for
from .services.process import log_tail, redact, spawn
from .services.user_interrupt import (
    StepAbortedError,
    ViewerClosedError,
    ViewerWatchdog,
)
from .target import AppTarget

SHELL = "org.gnome.Shell"
SHELL_PROPERTIES: Endpoint = (SHELL, "/org/gnome/Shell", PROPERTIES)
DISPLAY_CONFIG: Endpoint = (
    "org.gnome.Mutter.DisplayConfig",
    "/org/gnome/Mutter/DisplayConfig",
    "org.gnome.Mutter.DisplayConfig",
)
REMOTE = "org.gnome.Mutter.RemoteDesktop"
SCREEN_CAST = "org.gnome.Mutter.ScreenCast"
SHELL_EVAL: Endpoint = (SHELL, "/org/gnome/Shell", SHELL)
BUTTON_RIGHT = 273
COMPOSER = "Describe what you want to build, / commands, @ files or sessions"


def press(desktop: Desktop, root: Node, name: str, key: int = 0xFF0D) -> None:
    """Focus a named control with Tab and press a key."""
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


def open_workspace(desktop: Desktop, root: Node) -> None:
    """Dismiss any first-run dsh onboarding prompts, then pick `workspace`."""

    def dismiss_onboarding() -> bool:
        """Close Preview Notice / Get started if either modal is visible."""
        if desktop.find(root, "Continue"):
            desktop.do_action(root, "Continue")
            return True
        if started := desktop.find(root, "Get started"):
            desktop.do_action(started, "Close")
            return True
        return False

    def ready() -> bool:
        """Dismiss Preview Notice / Get started until Choose workspace appears."""
        if dismiss_onboarding():
            return False
        return desktop.find(root, "Choose workspace") is not None

    wait_for(ready, "Choose workspace", timeout=30)
    wait_for(lambda: desktop.do_action(root, "Choose workspace"), "Choose workspace")
    press(desktop, root, "workspace")
    press(desktop, root, "Open")
    wait_for(
        lambda: not dismiss_onboarding() and desktop.find(root, COMPOSER) is not None,
        "workspace composer",
        timeout=30,
    )


def transcript(desktop: Desktop, root: Node) -> Iterator[str]:
    """Yield the text of every multi-line accessible node."""
    for _, node, _, _ in desktop.tree(root):
        try:
            if f"{ACCESS}.Text" in desktop.get(node, "Accessible.GetInterfaces"):
                yield desktop.get(node, "Text.GetText", "ii", 0, -1)
        except DBusErrorResponse, TimeoutError:
            continue


class Desktop:
    """Drive the private Wayland compositor and inspect its AT-SPI tree."""

    def __init__(
        self,
        stack: ExitStack,
        started: StartedCompositor,
        compositor: BaseCompositor | None = None,
    ) -> None:
        self.compositor = compositor or GnomeShellCompositor()
        self.capabilities = self.compositor.capabilities
        self.shell = started.process
        self.session = stack.enter_context(open_dbus_connection())
        self.remote: str | None = None
        self.stream: str | None = None
        self.pipewire_node_id: int | None = None
        self._narration = load_config()
        self._step_active = self._narration.step
        self._viewer_watchdog: ViewerWatchdog | None = None

        if "shell" in self.capabilities:
            self._wait_for_gnome_shell(started)
        if "input" in self.capabilities:
            self._init_remote_desktop(stack)
        if "shell" in self.capabilities:
            self.key(0xFF1B)  # Dismiss the startup overview before launching the app.
            self.eval(
                "(Main.layoutManager._coverPane"
                " && Main.layoutManager._startupAnimationComplete(), true)"
            )
            self.point(*self.eval("[global.stage.width / 2, global.stage.height / 2]"))

        self.access = stack.enter_context(connect_a11y(self.session))
        if started.viewer:
            self._viewer_watchdog = ViewerWatchdog(started.process)
            self._viewer_watchdog.start()
            stack.callback(self._viewer_watchdog.stop)

    @property
    def viewer_closed(self) -> bool:
        """Return True when the attached Devkit viewer exited unexpectedly."""
        watchdog = getattr(self, "_viewer_watchdog", None)
        return bool(watchdog is not None and watchdog.closed)

    def _wait_for_gnome_shell(self, started: StartedCompositor) -> None:
        """Wait for GNOME Shell DisplayConfig and surface Devkit errors early."""

        def monitor() -> Any:
            for line in started.log_tail().splitlines():
                _, found, detail = line.partition("Failed to launch devkit:")
                if found:
                    raise RuntimeError(
                        f"Mutter Devkit failed to start:{detail}\n"
                        "Install the Devkit package matching Mutter, or omit --show."
                    )
            if started.process.poll() is not None:
                raise RuntimeError(
                    f"GNOME Shell exited with status {started.process.returncode}"
                )
            return call(self.session, DISPLAY_CONFIG, "GetCurrentState")[2]

        wait_for(monitor, "a GNOME logical monitor")

    def _init_remote_desktop(self, stack: ExitStack) -> None:
        """Start Mutter RemoteDesktop (plus ScreenCast if `capture` is enabled)."""
        (self.remote,) = wait_for(
            lambda: call(
                self.session,
                (REMOTE, "/org/gnome/Mutter/RemoteDesktop", REMOTE),
                "CreateSession",
            ),
            "Mutter RemoteDesktop session",
        )
        if "capture" in self.capabilities:
            (session_id,) = call(
                self.session,
                (REMOTE, self.remote, PROPERTIES),
                "Get",
                "ss",
                f"{REMOTE}.Session",
                "SessionId",
            )
            (cast,) = call(
                self.session,
                (SCREEN_CAST, "/org/gnome/Mutter/ScreenCast", SCREEN_CAST),
                "CreateSession",
                "a{sv}",
                {"remote-desktop-session-id": session_id},
            )
            (self.stream,) = call(
                self.session,
                (SCREEN_CAST, cast, f"{SCREEN_CAST}.Session"),
                "RecordMonitor",
                "sa{sv}",
                "",
                {},
            )
        if "capture" in self.capabilities and "shell" not in self.capabilities:
            assert self.stream is not None
            rule = MatchRule(
                interface=f"{SCREEN_CAST}.Stream",
                member="PipeWireStreamAdded",
                path=self.stream,
            )
            call(self.session, DBUS_BUS, "AddMatch", "s", rule.serialise())
            with self.session.filter(rule) as queue:
                self.notify("Start")
                self.pipewire_node_id = int(
                    self.session.recv_until_filtered(queue, timeout=5).body[0]
                )
        else:
            self.notify("Start")

        def stop_remote() -> None:
            if self.viewer_closed or self.shell.poll() is not None:
                return
            try:
                self.notify("Stop")
            except DBusErrorResponse, OSError, TimeoutError:
                if self.viewer_closed or self.shell.poll() is not None:
                    return
                raise

        stack.callback(stop_remote)

    def _require(self, capability: str) -> None:
        """Ensure the active compositor supports `capability`."""
        if capability not in self.capabilities:
            raise RuntimeError(
                f"Compositor {self.compositor.name!r} lacks {capability!r} capability."
            )

    def app_active(self) -> bool:
        """Wait for the app window to report active state in AT-SPI."""
        watchdog = getattr(self, "_viewer_watchdog", None)
        if watchdog is not None:
            watchdog.check()
        if self.shell.poll() is not None:
            if watchdog is not None:
                raise ViewerClosedError(returncode=self.shell.returncode)
            raise RuntimeError(
                f"Compositor {self.compositor.name} exited with {self.shell.returncode}"
            )
        if "shell" in self.capabilities:
            call(
                self.session,
                SHELL_PROPERTIES,
                "Set",
                "ssv",
                SHELL,
                "OverviewActive",
                ("b", False),
            )
        root = self.application()
        if not root:
            return False
        windows = [node for _, node, role, _ in self.tree(root) if role == "window"]
        if not windows:
            return False
        if "shell" not in self.capabilities and "input" not in self.capabilities:
            # Compositors without RemoteDesktop/Shell may keep STATE_ACTIVE unset.
            return any(
                self.get(node, "Accessible.GetState")[0] & ((1 << 1) | (1 << 25))
                for node in windows
            )
        if any(self.get(node, "Accessible.GetState")[0] & (1 << 1) for node in windows):
            return True
        if "shell" not in self.capabilities and "input" in self.capabilities:
            # Bare Mutter does not assign keyboard focus until a seat event arrives.
            self.key(0xFFE1)
        return any(
            self.get(node, "Accessible.GetState")[0] & (1 << 1) for node in windows
        )

    def notify(self, method: str, signature: str | None = None, *args: Any) -> Any:
        """Send input to this Remote Desktop session only."""
        self._require("input")
        assert self.remote is not None
        return call(
            self.session,
            (REMOTE, self.remote, f"{REMOTE}.Session"),
            method,
            signature,
            *args,
        )

    def chord(self, keysym: int, *modifiers: int) -> None:
        """Press a key while holding Control (or the given modifiers)."""
        held = modifiers or (0xFFE3,)
        for modifier in held:
            self.notify("NotifyKeyboardKeysym", "ub", modifier, True)
        try:
            self.key(keysym)
        finally:
            for modifier in reversed(held):
                self.notify("NotifyKeyboardKeysym", "ub", modifier, False)

    def key(self, keysym: int) -> None:
        """Press and release a keysym on the test desktop."""
        for pressed in (True, False):
            self.notify("NotifyKeyboardKeysym", "ub", keysym, pressed)

    def type_text(self, text: str) -> None:
        """Type a plain string using RemoteDesktop keysyms."""
        for ch in text:
            if ch == "\n":
                self.key(0xFF0D)
            elif ch == "\t":
                self.key(0xFF09)
            else:
                self.key(ord(ch))

    def eval(self, script: str) -> Any:
        """Run a statement in GNOME Shell and return its JSON result."""
        self._require("shell")
        return json.loads(call(self.session, SHELL_EVAL, "Eval", "s", script)[1])

    def _target_rect(self, target: Node | None) -> tuple[int, int, int, int] | None:
        """Return the screen rectangle of `target`, or None when unavailable."""
        if target is None:
            return None
        try:
            left, top = self.origin()
            x, y, width, height = self.get(target, "Component.GetExtents", "u", 1)
            return (int(left + x), int(top + y), int(width), int(height))
        except (
            DBusErrorResponse,
            TimeoutError,
            ValueError,
            RuntimeError,
            AssertionError,
            OSError,
            TypeError,
            KeyError,
        ):
            return None

    def _read_step_command(self, text: str, expect: str | None) -> None:
        """Print the pending step and read n/Enter, c, or q from stdin."""
        print(f"[step] {text}", file=sys.stderr)
        if expect is not None:
            print(f"       expect: {expect}", file=sys.stderr)
        while True:
            print(
                "       [Enter/n] next, [c] continue, [q] quit: ",
                end="",
                file=sys.stderr,
                flush=True,
            )
            line = sys.stdin.readline()
            if line == "":
                raise StepAbortedError()
            command = line.strip().lower()
            if command in ("", "n"):
                return
            if command == "c":
                self._step_active = False
                return
            if command == "q":
                raise StepAbortedError()
            print(f"       unknown command {command!r}", file=sys.stderr)

    def narrate(self, text: str, cue: NarrationCue | None = None) -> None:
        """Show an overlay caption/frame and/or pause for a manual step."""
        config = self._narration
        if not config.narrate and not self._step_active:
            return
        cue = cue or NarrationCue()
        if config.narrate:
            self.eval(build_overlay_script(text, self._target_rect(cue.target)))
        stepped = False
        if self._step_active:
            self._read_step_command(text, cue.expect)
            stepped = True
        if config.narrate and not stepped:
            delay = parse_hold(cue.hold) if cue.hold is not None else config.hold
            if delay > 0:
                sleep(delay)

    def clear_narration(self) -> None:
        """Remove the narration overlay during fixture teardown if enabled."""
        config = getattr(self, "_narration", None)
        if config is None or not config.narrate or self.viewer_closed:
            return
        try:
            self.eval(clear_overlay_script())
        except Exception:
            pass

    def point(self, x: float, y: float) -> None:
        """Move the pointer to a point on the desktop."""
        self._require("capture")
        assert self.stream is not None
        for _ in range(2):
            self.notify(
                "NotifyPointerMotionAbsolute", "sdd", self.stream, float(x), float(y)
            )
            sleep(0.1)

    def button(self, pressed: bool, number: int = 272) -> None:
        """Press or release `number`, the left button unless told otherwise."""
        self._require("input")
        self.notify("NotifyPointerButton", "ib", number, pressed)

    def click(self, node: Node, number: int = 272) -> None:
        """Click the centre of an accessible object with the real pointer."""
        left, top = self.origin()
        x, y, width, height = self.get(node, "Component.GetExtents", "u", 1)
        self.point(left + x + width // 2, top + y + height // 2)
        sleep(0.2)
        self.button(True, number)
        self.button(False, number)

    def right_click(self, node: Node) -> None:
        """Open a context menu at the centre of an accessible object."""
        self.click(node, BUTTON_RIGHT)

    def origin(self) -> tuple[int, int]:
        """Return the top-left corner of the focused window on the desktop."""
        self._require("shell")
        return wait_for(
            lambda: self.eval(
                "[global.display.get_focus_window()"
                " .get_frame_rect().x,"
                " global.display.get_focus_window()"
                " .get_frame_rect().y]"
            ),
            "a focused window",
        )

    def screenshot(self, path: str | Path) -> str:
        """Save the test desktop to `path` via the active compositor."""
        self._require("capture")
        return self.compositor.screenshot(
            self.session, path, node_id=self.pipewire_node_id
        )

    def get(self, node: Node, query: str, *args: Any) -> Any:
        """Query an accessibility object."""
        return get_a11y(self.access, node, query, *args)

    def name(self, node: Node) -> str:
        """Read the accessible name, not a toolkit-specific widget ID."""
        return accessible_name(self.access, node)

    def tree(self, root: Node) -> Iterator[tuple[int, Node, str, str]]:
        """Walk live accessible objects and yield depth, address, role and name."""
        return walk_tree(self.access, root)

    def application(self) -> Node | None:
        """Find `dsh-adw` among the registered applications."""
        return find_app(self.access)

    def count(
        self, root: Node, name: str | None = None, role: str | None = None
    ) -> int:
        """Count elements by exact accessible name, role, or both."""
        return sum(
            1
            for _, _, kind, label in self.tree(root)
            if (name is None or label == name) and (role is None or kind == role)
        )

    def find(self, root: Node, name: str, role: str | None = None) -> Node | None:
        """Find an element by its exact accessible name and optional role."""
        return find_node(self.access, root, name, role)

    def do_action(self, root: Node, label: str) -> bool:
        """Invoke `Action.DoAction(0)` on an interactive widget named `label`."""
        return do_action(self.access, root, label)

    def set_entry_text(self, root: Node, label: str, text: str) -> bool:
        """Set text on a GTK `EditableText` control matching `label`."""
        return set_entry_text(self.access, root, label, text)

    def activate(
        self, name: str, *args: tuple[str, Any], object_path: str | None = None
    ) -> None:
        """Activate a GTK `org.gtk.Actions` action on the session bus."""
        if object_path is None:
            activate_gtk_action(self.session, name, *args)
        else:
            activate_gtk_action(self.session, name, *args, object_path=object_path)


def win_action(desktop: Desktop, action: str, window_id: int = 1) -> None:
    """Invoke a `win.*` action exported on the session bus by `GtkApplicationWindow`."""
    desktop.activate(
        action, object_path=f"/io/github/leavers/dsh_adw/window/{window_id}"
    )


@contextmanager
def launch_app(
    desktop: Desktop,
    env: dict[str, str],
    name: str,
    *args: str,
) -> Iterator[Popen[bytes]]:
    """Launch `dsh-adw`, wait for focus, assert zero GLib criticals, and save AT-SPI."""
    target = AppTarget.current()
    with ExitStack() as stack:
        process, log = spawn(stack, name, target.command(*args, env=env), env)
        stack.callback(target.stop_instance, process, env)
        interrupted = False
        try:
            wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
            yield process
        except KeyboardInterrupt:
            interrupted = True
            raise
        finally:
            if not interrupted and not desktop.viewer_closed:
                # A critical is a call GTK or GLib refused to honour, and the widget
                # it names keeps its wrong state without an error of its own, so the
                # tree below can look right while the window is broken.
                text = log_tail(log)
                assert "CRITICAL" not in text, (
                    f"the application logged a critical:\n{text}"
                )
                root = desktop.application()
                tree = "\n".join(
                    f"{'  ' * level}{role}: {label}"
                    for level, _, role, label in (desktop.tree(root) if root else ())
                )
                logs = Path(os.environ["E2E_LOGS"])
                (logs / f"{name}.tree").write_text(redact(tree[:32_768]))


__all__ = [
    "ACCESS",
    "ACCESSIBLE",
    "BUTTON_RIGHT",
    "COMPOSER",
    "Desktop",
    "Endpoint",
    "Node",
    "ROOT",
    "call",
    "launch_app",
    "press",
    "transcript",
    "wait_for",
    "win_action",
]
