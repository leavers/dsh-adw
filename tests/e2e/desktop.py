"""Talk to the test compositor and its accessibility bus, never the host's."""

import json
from collections.abc import Callable, Iterator
from contextlib import ExitStack
from pathlib import Path
from subprocess import Popen
from time import monotonic, sleep
from typing import Any

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import DBusConnection, open_dbus_connection
from jeepney.wrappers import DBusErrorResponse, unwrap_msg

Endpoint = tuple[str, str, str]
Node = tuple[str, str]

ACCESS = "org.a11y.atspi"
ACCESSIBLE = f"{ACCESS}.Accessible"
ROOT = (f"{ACCESS}.Registry", "/org/a11y/atspi/accessible/root")
SHELL = "org.gnome.Shell"
SHELL_PROPERTIES = (SHELL, "/org/gnome/Shell", "org.freedesktop.DBus.Properties")
DISPLAY = "org.gnome.Mutter.DisplayConfig"
REMOTE = "org.gnome.Mutter.RemoteDesktop"
SCREEN_CAST = "org.gnome.Mutter.ScreenCast"
SHELL_EVAL = (SHELL, "/org/gnome/Shell", SHELL)
BUTTON_RIGHT = 273
SCREENSHOT = (
    f"{SHELL}.Screenshot",
    "/org/gnome/Shell/Screenshot",
    f"{SHELL}.Screenshot",
)


def call(bus: DBusConnection, endpoint: Endpoint, method: str, *payload: Any):
    """Make a bounded D-Bus call and return its reply fields."""
    destination, path, interface = endpoint
    address = DBusAddress(path, bus_name=destination, interface=interface)
    signature, *args = payload or (None,)
    message = new_method_call(address, method, signature, tuple(args))
    return unwrap_msg(bus.send_and_get_reply(message, timeout=3))


def wait_for(check: Callable[[], Any], description: str, timeout: float = 25):
    """Wait for a result, retrying while a service or its object is starting."""
    deadline = monotonic() + timeout
    last_error = None
    while monotonic() < deadline:
        try:
            if result := check():
                return result
        except (DBusErrorResponse, TimeoutError) as error:
            last_error = error
        sleep(0.1)
    raise AssertionError(f"Timed out waiting for {description}") from last_error


COMPOSER = "Describe what you want to build, / commands, @ files or sessions"


def press(desktop: Desktop, root: Node, name: str, key: int = 0xFF0D):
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


def transcript(desktop: Desktop, root: Node) -> Iterator[str]:
    """Yield the text of every multi-line accessible node."""
    for _, node, _, _ in desktop.tree(root):
        if "org.a11y.atspi.Text" in desktop.get(node, "Accessible.GetInterfaces"):
            yield desktop.get(node, "Text.GetText", "ii", 0, -1)


class Desktop:
    """Drive the private GNOME shell and inspect its AT-SPI tree."""

    def __init__(
        self, stack: ExitStack, shell: Popen[bytes], shell_log: Callable[[], str]
    ):
        self.session = stack.enter_context(open_dbus_connection())

        def monitor():
            for line in shell_log().splitlines():
                _, found, detail = line.partition("Failed to launch devkit:")
                if found:
                    raise RuntimeError(
                        f"Mutter Devkit failed to start:{detail}\n"
                        "Install the Devkit package matching Mutter, or omit --show."
                    )
            if shell.poll() is not None:
                raise RuntimeError(f"GNOME Shell exited with status {shell.returncode}")
            return call(
                self.session,
                (DISPLAY, "/org/gnome/Mutter/DisplayConfig", DISPLAY),
                "GetCurrentState",
            )[2]

        wait_for(monitor, "a GNOME logical monitor")
        (self.remote,) = call(
            self.session,
            (REMOTE, "/org/gnome/Mutter/RemoteDesktop", REMOTE),
            "CreateSession",
        )
        # Absolute pointer motion is only accepted against a screen cast stream.
        (session,) = call(
            self.session,
            (REMOTE, self.remote, "org.freedesktop.DBus.Properties"),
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
            {"remote-desktop-session-id": session},
        )
        (self.stream,) = call(
            self.session,
            (SCREEN_CAST, cast, f"{SCREEN_CAST}.Session"),
            "RecordMonitor",
            "sa{sv}",
            "",
            {},
        )
        self.notify("Start")
        stack.callback(self.notify, "Stop")
        self.key(0xFF1B)  # Dismiss the startup overview before launching the app.
        # The headless Shell waits for a background frame that never loads, so
        # its startup animation never finishes and leaves a full-screen cover
        # pane above the windows that swallows every pointer press. Keyboard
        # input ignores it, which is why only pointer tests saw it.
        # Shell.Eval answers with JSON, so the statement has to end in a value.
        self.eval(
            "(Main.layoutManager._coverPane"
            " && Main.layoutManager._startupAnimationComplete(), true)"
        )
        # Spend the compositor's one bad motion on the middle of the screen: a
        # stale axis would otherwise land in the top-left hot corner and open
        # the overview, which swallows the next press.
        self.point(*self.eval("[global.stage.width / 2, global.stage.height / 2]"))
        (address,) = wait_for(
            lambda: call(
                self.session,
                ("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus"),
                "GetAddress",
            ),
            "the accessibility bus",
        )
        self.access = stack.enter_context(open_dbus_connection(address))

    def app_active(self):
        """Leave the overview and wait for the app to receive keyboard input."""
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
        return root and any(
            self.get(node, "Accessible.GetState")[0] & (1 << 1)
            for _, node, role, _ in self.tree(root)
            if role == "window"
        )

    def notify(self, method: str, signature: str | None = None, *args: Any):
        """Send input to this Remote Desktop session only."""
        return call(
            self.session,
            (REMOTE, self.remote, f"{REMOTE}.Session"),
            method,
            signature,
            *args,
        )

    def chord(self, keysym: int, modifier: int = 0xFFE3):
        """Press a key while holding Control, so app accelerators fire."""
        self.notify("NotifyKeyboardKeysym", "ub", modifier, True)
        try:
            self.key(keysym)
        finally:
            self.notify("NotifyKeyboardKeysym", "ub", modifier, False)

    def key(self, keysym: int):
        """Press and release a keysym on the test desktop."""
        for pressed in (True, False):
            self.notify("NotifyKeyboardKeysym", "ub", keysym, pressed)

    def eval(self, script: str):
        """Run a statement in the Shell and return its JSON result."""
        return json.loads(call(self.session, SHELL_EVAL, "Eval", "s", script)[1])

    def point(self, x: float, y: float):
        """Move the pointer to a point on the desktop."""
        # The compositor drops the first axis of a jump, so ask twice.
        for _ in range(2):
            self.notify(
                "NotifyPointerMotionAbsolute", "sdd", self.stream, float(x), float(y)
            )
            sleep(0.1)

    def button(self, pressed: bool, number: int = 272):
        """Press or release `number`, the left button unless told otherwise."""
        self.notify("NotifyPointerButton", "ib", number, pressed)

    def click(self, node: Node, number: int = 272):
        """Click the centre of an accessible object with the real pointer."""
        left, top = self.origin()
        x, y, width, height = self.get(node, "Component.GetExtents", "u", 1)
        self.point(left + x + width // 2, top + y + height // 2)
        sleep(0.2)  # Let the window take pointer focus before the press.
        self.button(True, number)
        self.button(False, number)

    def right_click(self, node: Node):
        """Open a context menu at the centre of an accessible object."""
        self.click(node, BUTTON_RIGHT)

    def origin(self):
        """Return the top-left corner of the focused window on the desktop."""
        # The accessibility tree only knows window-relative positions.
        return wait_for(
            lambda: self.eval(
                "[global.display.get_focus_window()"
                " .get_frame_rect().x,"
                " global.display.get_focus_window()"
                " .get_frame_rect().y]"
            ),
            "a focused window",
        )

    def screenshot(self, path: str | Path):
        """Save the test desktop to `path` through the Shell interface."""
        _, saved = call(
            self.session, SCREENSHOT, "Screenshot", "bbs", False, False, path
        )
        return saved

    def get(self, node: Node, query: str, *args: Any):
        """Query an accessibility object."""
        interface, method = query.split(".")
        return call(self.access, (*node, f"{ACCESS}.{interface}"), method, *args)[0]

    def name(self, node: Node):
        """Read the accessible name, not a toolkit-specific widget ID."""
        (value,) = call(
            self.access,
            (*node, "org.freedesktop.DBus.Properties"),
            "Get",
            "ss",
            ACCESSIBLE,
            "Name",
        )
        return value[1]

    def tree(self, root: Node) -> Iterator[tuple[int, Node, str, str]]:
        """Walk live accessible objects and yield depth, address, role and name."""
        pending: list[tuple[int, Node]] = [(0, root)]
        seen = set()
        while pending:
            depth, node = pending.pop()
            node = (node[0], node[1])
            if node in seen or node[1] == "/org/a11y/atspi/null":
                continue
            seen.add(node)
            try:
                role = self.get(node, "Accessible.GetRoleName")
                name = self.name(node)
                children = self.get(node, "Accessible.GetChildren")
            except DBusErrorResponse:
                continue  # Objects can disappear while the UI changes pages.
            yield depth, node, role, name
            pending.extend((depth + 1, child) for child in reversed(children))

    def application(self):
        """Find dsh-adw among the registered applications."""
        return next(
            (
                node
                for node in self.get(ROOT, "Accessible.GetChildren")
                if self.name(node) == "dsh-adw"
            ),
            None,
        )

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
        return next(
            (
                node
                for _, node, kind, label in self.tree(root)
                if label == name and (role is None or kind == role)
            ),
            None,
        )
