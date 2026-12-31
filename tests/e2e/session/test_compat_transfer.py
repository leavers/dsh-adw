"""A manual URL's compatibility warning follows its tab across windows."""

from collections.abc import Iterator
from dataclasses import dataclass, field
from http.server import ThreadingHTTPServer
from pathlib import Path
from threading import Event, Thread

import pytest
from common.desktop import Desktop, Node, launch_app, wait_for, win_action
from common.dsh_runtime import app_version
from common.narration import NarrationCue
from e2e.tab_helpers import activate, tabs, window_count
from test_compat_warnings import (
    BASELINE,
    UNVERIFIED,
    WARNING,
    BootHandler,
    dismiss_manual_banner,
    isolated_env,
    open_manual_url,
    quit_app,
    seed_matrix,
)

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.domain_tabs,
    pytest.mark.domain_update,
    pytest.mark.tier_edge,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]

BANNER = f"{WARNING} ({UNVERIFIED})"
RELOADED = "0.9.9-alpha.2"
# Pin the version to the document so a late read cannot impersonate a reload.
PAGE = b"""<title>DeepSeek Harness</title><script>
let reads = 0;
window.__DSH_BOOT__ = {release: {get version() {
    const xhr = new XMLHttpRequest();
    xhr.open('GET', '/version/%s/' + ++reads, false);
    xhr.send();
    const version = xhr.responseText;
    setTimeout(() => { document.title = 'dsh ' + version; }, 0);
    return version;
}}};
</script>"""


@dataclass
class Probe:
    version: str = UNVERIFIED
    release: Event = field(default_factory=Event)
    reads: list[str] = field(default_factory=list)

    def assert_read_once_per_document(self, *versions: str) -> None:
        assert self.reads == [f"/version/{version}/1" for version in versions]


@pytest.fixture
def manual_tab(
    desktop: Desktop, tmp_path: Path, state: str
) -> Iterator[tuple[Node, Probe]]:
    """Open a second tab and pause its compatibility probe until released."""
    probe = Probe()

    class Handler(BootHandler):
        def do_GET(self) -> None:
            if not self.path.startswith("/version/"):
                self.send_body(PAGE % probe.version.encode())
                return
            probe.reads.append(self.path)
            if not probe.release.wait(timeout=45):
                self.send_error(504)
                return
            self.send_body(self.path.split("/")[2].encode())

    env = isolated_env(tmp_path)
    env["DSH_ADW_MATRIX_PUBKEY"] = seed_matrix(Path(env["HOME"]), app_version())
    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        try:
            with launch_app(desktop, env, f"manual_compat_transfer_{state}"):
                root = wait_for(desktop.application, "dsh-adw application")
                activate(
                    desktop, "load-uri", ("s", "data:text/html,<title>Source</title>")
                )
                wait_for(lambda: tabs(desktop, root, "Source") == 1, "source tab")
                open_manual_url(
                    desktop, root, f"http://127.0.0.1:{server.server_port}/"
                )
                wait_for(lambda: probe.reads, "manual tab to read the boot version")
                try:
                    yield root, probe
                finally:
                    probe.release.set()
                quit_app(desktop)
        finally:
            server.shutdown()


@pytest.mark.parametrize("state", ["pending", "visible", "dismissed"])
def test_manual_compat_transfer(
    desktop: Desktop, manual_tab: tuple[Node, Probe], state: str
) -> None:
    """Moving preserves a pending, visible or dismissed warning until navigation."""
    root, probe = manual_tab
    if state != "pending":
        probe.release.set()
        wait_for(lambda: desktop.find(root, BANNER), "source compatibility banner")
        if state == "dismissed":
            dismiss_manual_banner(desktop, root, BANNER)

    desktop.narrate(
        f"Move the manual tab with its compatibility warning {state}",
        NarrationCue(expect="Only the moved tab can show an undismissed warning"),
    )
    win_action(desktop, "tab-move-new-window")
    wait_for(lambda: window_count(desktop) == 2, "a second window")
    probe.release.set()
    target = wait_for(
        lambda: desktop.find(root, f"dsh {UNVERIFIED}", "window"), "moved manual tab"
    )
    source = wait_for(lambda: desktop.find(root, "Source", "window"), "source window")
    wait_for(lambda: desktop.find(source, BANNER) is None, "source banner hidden")
    if state == "dismissed":
        assert desktop.find(target, BANNER) is None
    else:
        wait_for(lambda: desktop.find(target, BANNER), "warning in the new window")
    probe.assert_read_once_per_document(UNVERIFIED)

    if state == "dismissed":
        desktop.narrate(
            "Reload the moved tab", NarrationCue(expect="The warning returns")
        )
        probe.version = RELOADED
        win_action(desktop, "reload", window_id=2)
        new_banner = f"{WARNING} ({RELOADED})"
        wait_for(lambda: desktop.find(target, new_banner), "warning for reloaded page")
        probe.assert_read_once_per_document(UNVERIFIED, RELOADED)

        probe.version = BASELINE
        win_action(desktop, "reload", window_id=2)
        wait_for(lambda: desktop.name(target) == f"dsh {BASELINE}", "compatible probe")
        assert desktop.find(target, BANNER) is None
        assert desktop.find(target, new_banner) is None
        assert desktop.find(target, f"{WARNING} ({BASELINE})") is None
        probe.assert_read_once_per_document(UNVERIFIED, RELOADED, BASELINE)
