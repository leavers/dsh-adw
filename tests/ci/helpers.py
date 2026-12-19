"""Shared helpers and fixtures for the fast headless CI test suite."""

from __future__ import annotations

import os
import subprocess
from collections.abc import Iterator
from contextlib import contextmanager
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from time import sleep

from common.a11y import (
    ACCESS,
    ROOT,
    accessible_name,
    do_action,
    get_a11y,
    wait_for,
    walk_tree,
)
from common.compositors import BaseCompositor
from common.desktop import COMPOSER, Desktop, Node, call, transcript
from common.dsh_runtime import resolve_host_runtime
from jeepney.io.blocking import DBusConnection


def app_prefix() -> Path:
    """Return the built application prefix installed for this test run."""
    return Path(os.environ["E2E_PREFIX"])


def ci_env(
    tmp_path: Path,
    extra_env: dict[str, str] | None = None,
    *,
    need_runtime: bool = False,
) -> dict[str, str]:
    """Build an isolated `dsh-adw` environment backed by a temporary home."""
    runtime = resolve_host_runtime() if need_runtime else None
    env = BaseCompositor.private_environment(tmp_path, app_prefix(), runtime=runtime)
    if extra_env:
        env.update(extra_env)
    return env


def gsettings(env: dict[str, str], *args: str) -> str:
    """Run `gsettings` against the isolated keyfile store in `env`."""
    result = subprocess.run(
        ["gsettings", *args],
        env=env,
        capture_output=True,
        text=True,
        check=True,
    )
    return result.stdout.strip()


def win_action(desktop: Desktop, action: str, window_id: int = 1) -> None:
    """Invoke a `win.*` action exported on the session bus by `GtkApplicationWindow`."""
    desktop.activate(
        action, object_path=f"/io/github/leavers/dsh_adw/window/{window_id}"
    )


def tree_texts(desktop: Desktop, root: Node) -> list[str]:
    """Collect accessible names and AT-SPI text payloads below `root`."""
    names = [label for _, _, _, label in desktop.tree(root) if label]
    return [*names, *transcript(desktop, root)]


def has_text(desktop: Desktop, root: Node, needle: str) -> bool:
    """Return whether `needle` appears in any accessible name or text node."""
    return any(needle in item for item in tree_texts(desktop, root))


class _RouteHandler(BaseHTTPRequestHandler):
    """Serve static `(status, html)` routes on loopback for CI probe tests."""

    routes: dict[str, tuple[int, str]]

    def __init__(
        self,
        routes: dict[str, tuple[int, str]],
        *args: object,
        **kwargs: object,
    ) -> None:
        self.routes = routes
        super().__init__(*args, **kwargs)  # type: ignore[arg-type]

    def do_GET(self) -> None:
        path = self.path.split("?", 1)[0]
        status, body = self.routes.get(path, (404, "Not found"))
        payload = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, format: str, *args: object) -> None:
        return


def dsh_html(body: str) -> str:
    """Wrap `body` in a minimal HTML page recognized as `dsh web` by probe."""
    return f"<html><title>DeepSeek Harness</title><body>{body}</body></html>"


@contextmanager
def start_html_server(routes: dict[str, tuple[int, str]]) -> Iterator[str]:
    """Serve static HTML routes on loopback for CLI and connection probe tests."""
    handler = partial(_RouteHandler, routes)
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        host, port = server.server_address[:2]
        host_str = host.decode() if isinstance(host, bytes) else host
        yield f"http://{host_str}:{port}"
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


def find_tray_item(desktop: Desktop) -> tuple[str, str, str] | None:
    """Return the exported `StatusNotifierItem` D-Bus address, if present."""
    from jeepney import DBusAddress, new_method_call
    from jeepney.wrappers import DBusErrorResponse, unwrap_msg

    bus = ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")
    item_iface = "org.kde.StatusNotifierItem"
    props_iface = "org.freedesktop.DBus.Properties"
    self_name = desktop.session.unique_name
    for name in call(desktop.session, bus, "ListNames")[0]:
        if not name.startswith(":") or name == self_name:
            continue
        try:
            address = DBusAddress(
                "/StatusNotifierItem", bus_name=name, interface=props_iface
            )
            message = new_method_call(address, "Get", "ss", (item_iface, "Id"))
            unwrap_msg(desktop.session.send_and_get_reply(message, timeout=0.5))
        except DBusErrorResponse, TimeoutError:
            continue
        return name, "/StatusNotifierItem", item_iface
    return None


def find_node_on(
    access: DBusConnection, root: Node, name: str, role: str | None = None
) -> Node | None:
    """Find an accessible node under `root` on an arbitrary AT-SPI bus."""
    return next(
        (
            node
            for _, node, kind, label in walk_tree(access, root)
            if label == name and (role is None or kind == role)
        ),
        None,
    )


def wait_dsh_app(access: DBusConnection) -> Node | None:
    """Return the `dsh-adw` application node on `access`, if registered."""
    return next(
        (
            node
            for node in get_a11y(access, ROOT, "Accessible.GetChildren")
            if accessible_name(access, node) == "dsh-adw"
        ),
        None,
    )


def joined_transcript(access: DBusConnection, root: Node) -> str:
    """Return all AT-SPI `Text` payloads under `root` joined by newlines."""
    from jeepney.wrappers import DBusErrorResponse

    parts: list[str] = []
    for _, node, _, _ in walk_tree(access, root):
        try:
            if f"{ACCESS}.Text" in get_a11y(access, node, "Accessible.GetInterfaces"):
                parts.append(get_a11y(access, node, "Text.GetText", "ii", 0, -1))
        except DBusErrorResponse, TimeoutError:
            continue
    return "\n".join(parts)


def open_builtin_workspace(desktop: Desktop, root: Node) -> Node:
    """Dismiss Preview Notice, pick `workspace` in-page, and wait for composer."""
    wait_for(lambda: desktop.do_action(root, "Continue"), "Preview Notice Continue")
    wait_for(
        lambda: desktop.do_action(root, "Choose workspace"),
        "Choose workspace button",
    )
    wait_for(
        lambda: desktop.do_action(root, "workspace"),
        "workspace directory entry",
    )
    wait_for(lambda: desktop.do_action(root, "Open"), "Open button")
    composer = wait_for(lambda: desktop.find(root, COMPOSER), "chat message composer")
    assert composer is not None
    return composer


REPLY_COMPOSER = "Message or run a task, / commands, @ files or sessions"
COMPOSER_LABELS = (COMPOSER, REPLY_COMPOSER)


def find_composer(access: DBusConnection, root: Node) -> Node | None:
    """Return the chat composer node for either a fresh or active session."""
    return next(
        (
            node
            for _, node, _, label in walk_tree(access, root)
            if label in COMPOSER_LABELS
        ),
        None,
    )


def focus_and_send_prompt(
    desktop: Desktop,
    access: DBusConnection,
    root: Node,
    text: str,
) -> None:
    """Focus the composer under `root`, verify `text` landed, then send."""
    composer = wait_for(
        lambda: find_composer(access, root),
        "chat message composer",
    )

    def composer_focused() -> bool:
        """Request focus on `composer` and report whether AT-SPI reflects it."""
        get_a11y(access, composer, "Component.GrabFocus")
        return bool(get_a11y(access, composer, "Accessible.GetState")[0] & (1 << 12))

    # Retry focus + typing because WebKit may drop keys sent right as focus settles.
    for attempt in range(3):
        wait_for(composer_focused, "composer focus")
        sleep(0.2)
        if attempt > 0:
            if "capture" in desktop.capabilities:
                desktop.click(composer)
                sleep(0.1)
            desktop.chord(ord("a"))
            desktop.key(0xFF08)  # BackSpace
            sleep(0.1)
        desktop.type_text(text)
        try:
            wait_for(
                lambda: text in joined_transcript(access, root),
                f"prompt text {text!r} in composer",
                timeout=5,
            )
            break
        except AssertionError:
            if attempt == 2:
                raise
    wait_for(
        lambda: do_action(access, root, "Send message"),
        "Send message button",
    )


def send_prompt(desktop: Desktop, root: Node, text: str) -> None:
    """Focus the composer, verify `text` landed, and click `Send message`."""
    focus_and_send_prompt(desktop, desktop.access, root, text)
