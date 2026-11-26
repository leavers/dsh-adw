"""Talk to the test compositor and its accessibility bus, never the host's."""

from time import monotonic, sleep

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import open_dbus_connection
from jeepney.wrappers import DBusErrorResponse, unwrap_msg

ACCESS = "org.a11y.atspi"
ACCESSIBLE = f"{ACCESS}.Accessible"
ROOT = (f"{ACCESS}.Registry", "/org/a11y/atspi/accessible/root")
DISPLAY = "org.gnome.Mutter.DisplayConfig"
REMOTE = "org.gnome.Mutter.RemoteDesktop"


def call(bus, endpoint, method, *payload):
    """Make a bounded D-Bus call and return its reply fields."""
    destination, path, interface = endpoint
    address = DBusAddress(path, bus_name=destination, interface=interface)
    signature, *args = payload or (None,)
    message = new_method_call(address, method, signature, tuple(args))
    return unwrap_msg(bus.send_and_get_reply(message, timeout=3))


def wait_for(check, description, timeout=25):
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


class Desktop:
    """Drive the private GNOME shell and inspect its AT-SPI tree."""

    def __init__(self, stack, shell):
        self.session = stack.enter_context(open_dbus_connection())

        def monitor():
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
        self.notify("Start")
        stack.callback(self.notify, "Stop")
        self.key(0xFF1B)  # Dismiss the startup overview before launching the app.
        (address,) = wait_for(
            lambda: call(
                self.session,
                ("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus"),
                "GetAddress",
            ),
            "the accessibility bus",
        )
        self.access = stack.enter_context(open_dbus_connection(address))

    def notify(self, method, signature=None, *args):
        """Send input to this Remote Desktop session only."""
        return call(
            self.session,
            (REMOTE, self.remote, f"{REMOTE}.Session"),
            method,
            signature,
            *args,
        )

    def key(self, keysym):
        """Press and release a keysym on the test desktop."""
        for pressed in (True, False):
            self.notify("NotifyKeyboardKeysym", "ub", keysym, pressed)

    def get(self, node, query, *args):
        """Query an accessibility object."""
        interface, method = query.split(".")
        return call(self.access, (*node, f"{ACCESS}.{interface}"), method, *args)[0]

    def name(self, node):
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

    def tree(self, root):
        """Walk live accessible objects and yield depth, address, role and name."""
        pending = [(0, root)]
        seen = set()
        while pending:
            depth, node = pending.pop()
            node = tuple(node)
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

    def find(self, root, name, role=None):
        """Find an element by its exact accessible name and optional role."""
        return next(
            (
                node
                for _, node, kind, label in self.tree(root)
                if label == name and (role is None or kind == role)
            ),
            None,
        )
