"""Read the app's accessibility tree, which is where its WebKit page lives.

Page nodes answer Text, EditableText and Action but have no window handle, and
injecting a pointer would need compositor support weston does not have, so
everything here stays on AT-SPI:

    session, bus = connect()
    root = app(bus, "dsh-adw")
    page = wait_for(lambda: document(bus, root), "the page to render")

A rendered page is the window taking the page title: ``src/window.zig`` copies
WebKit's title onto the window, so any document that is not the built-in page
leaves the title alone. ``document`` below is the weaker check the same file
offers for callers that only need "WebKit painted something".

The page shows a ``Continue`` button in a preview dialog on some first runs and
no dialog at all on others, so callers press it when it is there and skip it
when it is not.
"""

from collections.abc import Callable, Iterator
from time import monotonic, sleep
from typing import Any

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import DBusConnection, open_dbus_connection
from jeepney.wrappers import DBusErrorResponse, unwrap_msg

ACCESS = "org.a11y.atspi"
ACCESSIBLE = f"{ACCESS}.Accessible"
ACTION = f"{ACCESS}.Action"
DOCUMENT = f"{ACCESS}.Document"
TEXT = f"{ACCESS}.Text"
REGISTRY = (f"{ACCESS}.Registry", "/org/a11y/atspi/accessible/root")
A11Y_BUS = ("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus")
PROPERTIES = "org.freedesktop.DBus.Properties"
NULL = "/org/a11y/atspi/null"
Endpoint = tuple[str, str, str]
Node = tuple[str, str]


def call(bus: DBusConnection, endpoint: Endpoint, method: str, *payload: Any):
    """Make a bounded D-Bus call and return its reply fields."""
    destination, path, interface = endpoint
    address = DBusAddress(path, bus_name=destination, interface=interface)
    signature, *args = payload or (None,)
    message = new_method_call(address, method, signature, tuple(args))
    return unwrap_msg(bus.send_and_get_reply(message, timeout=10))


# code-health-duplication-start: the retry loop is six lines, and this suite
# runs where tests/e2e is not mounted, so it cannot import that copy.
def wait_for(check: Callable[[], Any], description: str, timeout: float = 60):
    """Retry until check returns something, tolerating a service still starting."""
    deadline = monotonic() + timeout
    last_error = None
    while monotonic() < deadline:
        try:
            if result := check():
                return result
        except (DBusErrorResponse, TimeoutError) as error:
            last_error = error
        sleep(0.05)
    raise AssertionError(f"Timed out waiting for {description}") from last_error


# code-health-duplication-end


def connect() -> tuple[DBusConnection, DBusConnection]:
    """Open the session bus and the accessibility bus the app registers on."""
    session = open_dbus_connection()
    (address,) = wait_for(lambda: call(session, A11Y_BUS, "GetAddress"), "the a11y bus")
    return session, open_dbus_connection(address)


def get(bus: DBusConnection, node: Node, query: str, *payload: Any):
    """Read one value of an accessibility interface on node."""
    interface, method = query.split(".")
    return call(bus, (*node, f"{ACCESS}.{interface}"), method, *payload)[0]


def name(bus: DBusConnection, node: Node) -> str:
    """The accessible name, which is the visible text for most widgets."""
    return call(bus, (*node, PROPERTIES), "Get", "ss", ACCESSIBLE, "Name")[0][1]


def interfaces(bus: DBusConnection, node: Node) -> list[str]:
    """The accessibility interfaces node implements."""
    return list(get(bus, node, "Accessible.GetInterfaces"))


def extents(bus: DBusConnection, node: Node) -> tuple[int, int, int, int]:
    """Screen position and size as (x, y, width, height)."""
    return get(bus, node, "Component.GetExtents", "u", 1)


def walk(bus: DBusConnection, root: Node) -> Iterator[Node]:
    """Yield root and every descendant, skipping the null placeholder."""
    seen: set[Node] = set()
    stack = [root]
    while stack:
        node = stack.pop()
        if node in seen or node[1] == NULL:
            continue
        seen.add(node)
        yield node
        stack.extend(get(bus, node, "Accessible.GetChildren"))


def app(bus: DBusConnection, title: str) -> Node | None:
    """The registered application node whose name is title."""
    children = get(bus, REGISTRY, "Accessible.GetChildren")
    return next((n for n in children if name(bus, n) == title), None)


def document(bus: DBusConnection, root: Node) -> Node | None:
    """The rendered page, which exists only once WebKit has painted it."""
    for node in walk(bus, root):
        if DOCUMENT in interfaces(bus, node) and extents(bus, node)[2] > 0:
            return node
    return None


def titled(bus: DBusConnection, root: Node, title: str) -> Node | None:
    """The node the page titled itself, i.e. the window once it has a document.

    ``src/window.zig`` copies the web view's title onto the window, so the
    window name is the page title and nothing else can produce it.
    """
    return next((node for node in walk(bus, root) if name(bus, node) == title), None)


def press(bus: DBusConnection, root: Node, label: str) -> bool:
    """Run the action of the named button, ignoring text sharing its name."""
    for node in walk(bus, root):
        if name(bus, node) != label or ACTION not in interfaces(bus, node):
            continue
        if not get(bus, node, "Action.GetActions"):
            continue
        call(bus, (*node, ACTION), "DoAction", "i", 0)
        return True
    return False


def text(bus: DBusConnection, root: Node) -> str:
    """Every readable string in the subtree, for assertions about content."""
    return "\n".join(
        get(bus, node, "Text.GetText", "ii", 0, -1)
        for node in walk(bus, root)
        if TEXT in interfaces(bus, node)
    )
