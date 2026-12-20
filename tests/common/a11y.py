"""Low-level D-Bus, AT-SPI, process spawning, and log redaction helpers."""

from __future__ import annotations

import os
import re
from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import ExitStack
from pathlib import Path
from subprocess import Popen, TimeoutExpired
from tempfile import TemporaryFile
from time import monotonic, sleep
from typing import IO, Any

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import DBusConnection, open_dbus_connection
from jeepney.wrappers import DBusErrorResponse, unwrap_msg

Endpoint = tuple[str, str, str]
Node = tuple[str, str]

ACCESS = "org.a11y.atspi"
ACCESSIBLE = f"{ACCESS}.Accessible"
ACTION = f"{ACCESS}.Action"
EDITABLE = f"{ACCESS}.EditableText"
TEXT = f"{ACCESS}.Text"
ROOT: Node = (f"{ACCESS}.Registry", "/org/a11y/atspi/accessible/root")
A11Y_BUS: Endpoint = ("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus")
DBUS_BUS: Endpoint = (
    "org.freedesktop.DBus",
    "/org/freedesktop/DBus",
    "org.freedesktop.DBus",
)
PROPERTIES = "org.freedesktop.DBus.Properties"
NULL_PATH = "/org/a11y/atspi/null"

APP_BUS = "io.github.leavers.dsh-adw"
APP_OBJ = "/io/github/leavers/dsh_adw"
WIN_OBJ = "/io/github/leavers/dsh_adw/window/1"

_ROLE_LABEL_ID = 79


def call(
    bus: DBusConnection, endpoint: Endpoint, method: str, *payload: Any
) -> tuple[Any, ...]:
    """Make a bounded D-Bus call and return its reply fields."""
    destination, path, interface = endpoint
    address = DBusAddress(path, bus_name=destination, interface=interface)
    signature, *args = payload or (None,)
    message = new_method_call(address, method, signature, tuple(args))
    return unwrap_msg(bus.send_and_get_reply(message, timeout=5))


def wait_for[T](
    check: Callable[[], T | None], description: str, timeout: float = 25
) -> T:
    """Wait for a truthy result, retrying while a service or widget is starting."""
    deadline = monotonic() + timeout
    last_error: Exception | None = None
    while monotonic() < deadline:
        try:
            if result := check():
                return result
        except (DBusErrorResponse, TimeoutError, OSError) as error:
            last_error = error
        sleep(0.1)
    raise AssertionError(f"Timed out waiting for {description}") from last_error


def redact(text: str) -> str:
    """Do not persist launch URLs, which can contain dsh session tokens."""
    return re.sub(r"https?://[^\s]+", "[URL]", text)


def log_tail(log: IO[bytes]) -> str:
    """Read recent output without moving the running child's write offset."""
    fd = log.fileno()
    offset = max(0, os.fstat(fd).st_size - 32_768)
    return redact(os.pread(fd, 32_768, offset).decode(errors="replace"))


def spawn(
    stack: ExitStack,
    name: str,
    args: Sequence[str | Path],
    env: Mapping[str, str],
) -> tuple[Popen[bytes], IO[bytes]]:
    """Start a child process, terminate it on exit, and write redacted log tail."""
    log = stack.enter_context(TemporaryFile())
    process = Popen([str(part) for part in args], env=dict(env), stdout=log, stderr=log)

    def stop() -> None:
        """Stop the child process and persist a redacted log tail if configured."""
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except TimeoutExpired:
                process.kill()
                process.wait()
        if log_root := os.environ.get("E2E_LOGS"):
            target_dir = Path(log_root)
            target_dir.mkdir(parents=True, exist_ok=True)
            (target_dir / f"{name}.log").write_text(log_tail(log))

    stack.callback(stop)
    return process, log


def get_a11y(access: DBusConnection, node: Node, query: str, *args: Any) -> Any:
    """Query one AT-SPI method on `node` and return its first reply field."""
    interface, method = query.split(".")
    return call(access, (*node, f"{ACCESS}.{interface}"), method, *args)[0]


def accessible_name(access: DBusConnection, node: Node) -> str:
    """Read the accessible `Name` property of `node`."""
    (value,) = call(access, (*node, PROPERTIES), "Get", "ss", ACCESSIBLE, "Name")
    return str(value[1])


def connect_a11y(session: DBusConnection, *, timeout: float = 25) -> DBusConnection:
    """Wait for the session's accessibility bus and return an open connection."""
    (address,) = wait_for(
        lambda: call(session, A11Y_BUS, "GetAddress"),
        "the accessibility bus",
        timeout=timeout,
    )
    return open_dbus_connection(address)


def find_app(access: DBusConnection, title: str = "dsh-adw") -> Node | None:
    """Return the registered application node named `title`, if present."""
    return next(
        (
            node
            for node in get_a11y(access, ROOT, "Accessible.GetChildren")
            if accessible_name(access, node) == title
        ),
        None,
    )


def find_node(
    access: DBusConnection, root: Node, name: str, role: str | None = None
) -> Node | None:
    """Find an accessible node under `root` by exact name and optional role."""
    return next(
        (
            node
            for _, node, kind, label in walk_tree(access, root)
            if label == name and (role is None or kind == role)
        ),
        None,
    )


def walk_tree(
    access: DBusConnection, root: Node
) -> Iterator[tuple[int, Node, str, str]]:
    """Yield `(depth, node, role_name, accessible_name)` over live descendants."""
    pending: list[tuple[int, Node]] = [(0, root)]
    seen: set[Node] = set()
    while pending:
        depth, raw_node = pending.pop()
        node: Node = (raw_node[0], raw_node[1])
        if node in seen or node[1] == NULL_PATH:
            continue
        seen.add(node)
        try:
            role = get_a11y(access, node, "Accessible.GetRoleName")
            label = accessible_name(access, node)
            children = get_a11y(access, node, "Accessible.GetChildren")
        except DBusErrorResponse, TimeoutError:
            continue
        yield depth, node, role, label
        pending.extend((depth + 1, child) for child in reversed(children))


def do_action(access: DBusConnection, root: Node, label: str) -> bool:
    """Trigger `Action.DoAction(0)` on an interactive node named `label`.

    WebKitGTK AT-SPI nodes hang on `Action.GetActions` and fail `GetNActions`,
    so this invokes `DoAction(0)` directly while preferring non-label roles.
    """
    candidates: list[tuple[bool, int, Node]] = []
    for _, node, role, name in walk_tree(access, root):
        if name != label:
            continue
        try:
            ifaces = get_a11y(access, node, "Accessible.GetInterfaces")
            if ACTION not in ifaces:
                continue
            role_id = int(get_a11y(access, node, "Accessible.GetRole"))
        except DBusErrorResponse, TimeoutError:
            continue
        candidates.append(
            (role != "label" and role_id != _ROLE_LABEL_ID, role_id, node)
        )
    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
    for _, _, node in candidates:
        try:
            if get_a11y(access, node, "Action.DoAction", "i", 0):
                return True
        except DBusErrorResponse, TimeoutError:
            continue
    return False


def set_entry_text(access: DBusConnection, root: Node, label: str, text: str) -> bool:
    """Focus a GTK `EditableText` control matching `label` and set its text."""
    for _, node, _, name in walk_tree(access, root):
        if label not in name:
            continue
        try:
            ifaces = get_a11y(access, node, "Accessible.GetInterfaces")
        except DBusErrorResponse, TimeoutError:
            continue
        if EDITABLE not in ifaces:
            continue
        if ACTION in ifaces:
            try:
                get_a11y(access, node, "Action.DoAction", "i", 0)
            except DBusErrorResponse, TimeoutError:
                pass
        return bool(get_a11y(access, node, "EditableText.SetTextContents", "s", text))
    return False


def activate_gtk_action(
    session: DBusConnection,
    name: str,
    *args: tuple[str, Any],
    object_path: str = WIN_OBJ,
) -> None:
    """Activate an exported `org.gtk.Actions` action on the session bus."""
    call(
        session,
        (APP_BUS, object_path, "org.gtk.Actions"),
        "Activate",
        "sava{sv}",
        name,
        list(args),
        {},
    )
