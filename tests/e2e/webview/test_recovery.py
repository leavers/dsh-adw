"""Window recovery controls must work independently of the web process."""

import os
import signal
from collections import Counter
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from subprocess import Popen
from threading import Event, Thread
from time import monotonic, sleep

import pytest
from common.desktop import Desktop, Node, launch_app, wait_for
from common.target import AppTarget, _descendant_pids
from e2e.tab_helpers import window_title
from jeepney.wrappers import DBusErrorResponse

pytestmark = [
    pytest.mark.domain_webview,
    pytest.mark.tier_edge,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

STALL = "Page is not responding"
CRASH = "Page crashed"
CAUSES = (STALL, CRASH, "Page exceeded the memory limit")
HTML = b"""<!doctype html><title>Task %d</title>
<button onclick="block(4300)">Brief stall</button>
<button onclick="block(15000)">Long stall</button>
<button onclick="block(24000)">Block</button>
<script>
async function block(ms) {
    await fetch('/message', {method: 'POST'});
    await fetch('/approval', {method: 'POST'});
    await fetch('/tool', {method: 'POST'});
    const until = performance.now() + ms;
    while (performance.now() < until) {}
    document.title = 'Responsive';
    try { await fetch('/offline'); }
    catch { document.title = 'Disconnected'; }
}
</script>"""


class Backend:
    def __init__(self, port: int):
        self.origin = f"http://127.0.0.1:{port}"
        self.requests = Counter[str]()
        self.stop = Event()
        self.steps = 0

    def run_task(self):
        while not self.stop.wait(0.1):
            self.steps += 1


class Page:
    def __init__(self, desktop: Desktop, process: Popen[bytes], backend: Backend):
        self.desktop = desktop
        self.process = process
        self.backend = backend
        self.root = wait_for(desktop.application, "application")

    def wait_title(self, title: str):
        wait_for(lambda: window_title(self.desktop, self.root) == title, title)

    def open_healthy_tab(self):
        self.desktop.activate(
            "load-uri", ("s", "data:text/html,<title>Healthy</title>")
        )
        self.wait_title("Healthy")

    def block(self, label: str):
        button = wait_for(lambda: self.desktop.find(self.root, label), label)
        self.desktop.narrate("Block the page while the server continues working.")
        assert self.desktop.get(button, "Action.DoAction", "i", 0)
        wait_for(lambda: self.backend.requests["/tool"], "tool invocation")
        # A real key event makes WebKit start its responsiveness timer.
        self.desktop.key(ord("x"))

    def controls(self) -> dict[str, Node]:
        # Never make a synchronous accessibility call into the stalled renderer.
        controls = {}
        pending = [self.root]
        while pending:
            node = pending.pop()
            if node[0] != self.root[0]:
                continue
            name = self.desktop.name(node)
            if any(cause in name for cause in CAUSES):
                controls["title"] = node
            if (
                name in ("Reload", "Dismiss")
                and self.desktop.get(node, "Accessible.GetRoleName") == "button"
            ):
                controls[name] = node
            pending.extend(self.desktop.get(node, "Accessible.GetChildren"))
        return controls

    def prompt(self, cause: str, timeout: float = 15):
        def visible():
            controls = self.controls()
            if {"title", "Reload", "Dismiss"} <= controls.keys():
                assert cause in self.desktop.name(controls["title"])
                return controls

        return wait_for(visible, cause, timeout)

    def no_prompt(self, seconds: float):
        end = monotonic() + seconds
        while monotonic() < end:
            assert "title" not in self.controls()
            sleep(0.15)
        assert "title" not in self.controls()

    def reload(self, controls: dict[str, Node]):
        self.desktop.narrate("Reload only the affected tab.")
        assert self.backend.requests["/"] == 1
        assert self.desktop.get(controls["Reload"], "Action.DoAction", "i", 0)
        self.wait_title("Task 2")
        wait_for(lambda: "title" not in self.controls(), "prompt to hide on reload")
        assert self.backend.requests["/"] == 2


@pytest.fixture
def page(desktop: Desktop, tmp_path: Path):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            backend.requests[self.path] += 1
            self.send_response(204)
            self.end_headers()
            if self.path == "/message":
                backend.run_task()

        def do_GET(self):
            backend.requests[self.path] += 1
            if self.path == "/offline":
                return  # Drop the connection before sending headers.
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(HTML % backend.requests[self.path])

    env = AppTarget.current().prepare_env(tmp_path)
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        backend = Backend(server.server_port)
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            with launch_app(desktop, env, "recovery") as process:
                tab = Page(desktop, process, backend)
                desktop.activate("load-uri", ("s", f"{backend.origin}/"))
                tab.wait_title("Task 1")
                yield tab
        finally:
            backend.stop.set()
            server.shutdown()


def test_short_stall_network_loss_and_running_task(page: Page):
    page.block("Brief stall")
    page.no_prompt(5)
    page.wait_title("Disconnected")
    steps = page.backend.steps
    page.no_prompt(5.5)
    assert page.backend.steps > steps > 0
    assert page.backend.requests["/"] == 1


def test_recovery_withdraws_prompt(page: Page):
    page.block("Long stall")
    page.no_prompt(4.5)
    page.prompt(STALL)
    page.wait_title("Disconnected")
    wait_for(lambda: "title" not in page.controls(), "recovery to clear the prompt")
    page.no_prompt(1)
    assert page.backend.requests["/"] == 1


def test_reload_preserves_background_task(page: Page):
    page.block("Long stall")
    controls = page.prompt(STALL)
    steps = page.backend.steps
    assert steps > 0
    wait_for(lambda: page.backend.steps > steps, "task progress during the stall")
    assert page.backend.requests["/offline"] == 0, "stall ended before reload"
    page.reload(controls)
    after = page.backend.steps
    wait_for(lambda: page.backend.steps > after, "task progress after reload")
    for path in ("/message", "/approval", "/tool"):
        assert page.backend.requests[path] == 1


def test_dismiss_survives_another_grace_period(page: Page, desktop: Desktop):
    page.block("Block")
    controls = page.prompt(STALL)
    desktop.narrate("Dismiss the warning and keep waiting for the same page.")
    assert desktop.get(controls["Dismiss"], "Action.DoAction", "i", 0)
    wait_for(lambda: "title" not in page.controls(), "prompt to hide")
    page.no_prompt(5.5)
    assert page.backend.requests["/"] == 1
    assert page.backend.requests["/offline"] == 0, "stall already ended"
    desktop.activate("reload")
    page.wait_title("Task 2")


def test_close_during_grace_period(page: Page, desktop: Desktop):
    page.open_healthy_tab()
    desktop.chord(0xFF09)
    page.wait_title("Task 1")
    page.block("Long stall")
    page.no_prompt(4.5)
    desktop.activate("close-current-view")
    page.wait_title("Healthy")
    page.no_prompt(6)


def crash_renderer(page: Page):
    wait_for(lambda: page.desktop.find(page.root, "Block"), "live web document")
    page.desktop.narrate("Crash the test page's renderer and recover without waiting.")
    process = page.process
    (pid,) = [
        pid
        for pid in _descendant_pids(process.pid)
        if Path(f"/proc/{pid}/exe").readlink().name == "WebKitWebProcess"
    ]
    # Pin the PID before rechecking ownership so reuse cannot redirect SIGKILL.
    fd = os.pidfd_open(pid)
    try:
        if (
            pid not in _descendant_pids(process.pid)
            or Path(f"/proc/{pid}/exe").readlink().name != "WebKitWebProcess"
            or process.poll() is not None
        ):
            pytest.fail("Lost the test application's renderer")
        signal.pidfd_send_signal(fd, signal.SIGKILL)
    finally:
        os.close(fd)
    return page.prompt(CRASH, 4)


def test_crash_prompts_immediately(page: Page, desktop: Desktop):
    crash_renderer(page)
    # WebKit reports responsive on hiding a stalled tab even while JS still blocks.
    # A crash stays latched and lets us verify restoration on selection.
    desktop.narrate("Check that the crash warning belongs only to its tab.")
    page.open_healthy_tab()
    page.no_prompt(1)
    assert window_title(desktop, page.root) == "Healthy"
    desktop.chord(0xFF09)
    page.reload(page.prompt(CRASH, 2))
    desktop.activate("close-current-view")
    page.wait_title("Healthy")
    page.no_prompt(1)


@pytest.mark.parametrize("action", ["Reload", "Dismiss"])
def test_stale_crash_button_cannot_affect_another_tab(
    page: Page, desktop: Desktop, action: str
):
    crash_renderer(page)
    desktop.activate("load-uri", ("s", f"{page.backend.origin}/other"))
    wait_for(lambda: page.backend.requests["/other"], "second page load")
    stale = crash_renderer(page)[action]

    # Crashes clear both titles. Only the visible tab panel exposes its child.
    visible_panels = [
        node
        for _, node, role, _ in desktop.tree(page.root)
        if role == "tab panel" and desktop.get(node, "Accessible.GetChildren")
    ]
    desktop.narrate("Return to the first crashed tab and try the other tab's button.")
    desktop.chord(0xFF09)
    wait_for(
        lambda: any(
            not desktop.get(node, "Accessible.GetChildren") for node in visible_panels
        ),
        "second tab to hide",
    )
    page.prompt(CRASH, 2)
    try:
        desktop.get(stale, "Action.DoAction", "i", 0)
    except DBusErrorResponse as error:
        # GTK may already have unregistered the old button.
        assert error.name in (
            "org.freedesktop.DBus.Error.UnknownMethod",
            "org.freedesktop.DBus.Error.UnknownObject",
        )
    sleep(1)  # Allow GTK's delayed button activation to run.
    assert page.backend.requests["/"] == 1
    assert page.backend.requests["/other"] == 1
    current = page.prompt(CRASH, 2)
    if action == "Reload":
        page.reload(current)
    else:
        assert desktop.get(current[action], "Action.DoAction", "i", 0)
        wait_for(lambda: "title" not in page.controls(), "prompt to hide on dismissal")
        assert page.backend.requests["/"] == 1
    desktop.chord(0xFF09)
    page.prompt(CRASH, 2)
    assert page.backend.requests["/other"] == 1
