"""Slice 3 compatibility warnings: Default modal and manual URL Adw.Banner."""

import json
import time
from base64 import b64encode
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from textwrap import dedent
from threading import Thread

import pytest
from common.compositors import BaseCompositor
from common.desktop import Desktop, Node, launch_app, wait_for, win_action
from common.dsh_runtime import app_version
from common.narration import NarrationCue
from common.target import AppTarget
from runtime_fixture import ed25519_keypair, ed25519_sign

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.domain_update,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]

BASELINE = "0.2.2-rc.5"
UNVERIFIED = "0.9.9-alpha.1"
WARNING = (
    "This dsh version is not verified with this app version and may be incompatible"
)


def seed_matrix(home: Path, client_version: str) -> str:
    """Write a signed matrix cache into XDG_CACHE_HOME and return pubkey b64."""
    pub, holder = ed25519_keypair()
    now = int(time.time())
    doc = {
        "schema": 1,
        "updated_at": "2026-12-25T00:00:00Z",
        "transpose": True,
        "dsh": [BASELINE],
        "clients": {client_version: [".."]},
    }
    raw = json.dumps(doc).encode()
    try:
        sig = ed25519_sign(holder[0], raw)
    finally:
        holder[1](holder[0])
    cache = home / "cache/dsh-adw/compat-matrix"
    cache.mkdir(parents=True, exist_ok=True)
    (cache / "matrix.json").write_bytes(raw)
    (cache / "matrix.json.sig").write_text(b64encode(sig).decode() + "\n")
    (cache / "cached_at").write_text(f"{now}\n")
    return b64encode(pub).decode()


FAKE_DSH_TEMPLATE = dedent(
    """\
    #!{python}
    import sys
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    VER = {version!r}
    LOG = {log!r}

    class H(BaseHTTPRequestHandler):
        def do_GET(self):
            body = (
                '<title>DeepSeek Harness</title>'
                '<script>window.__DSH_BOOT__={{"release":{{"version":"'
                + VER + '"}}}};</script><h1>DeepSeek Harness</h1>'
            ).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    args = sys.argv[1:]
    if args and args[0] == 'web':
        with open(LOG, 'a') as fh:
            fh.write('spawn ' + ' '.join(args) + '\\n')
        port = int(args[args.index('--port') + 1]) if '--port' in args else 0
        srv = ThreadingHTTPServer(('127.0.0.1', port), H)
        print('dsh web: http://127.0.0.1:' + str(srv.server_address[1]), flush=True)
        srv.serve_forever()
    """
)


def write_fake_dsh(root: Path, version: str) -> tuple[Path, Path]:
    """Create a @deepseek-ai/dsh layout and executable returning (bin, spawn_log)."""
    import sys

    pkg = root / "node_modules/@deepseek-ai/dsh"
    (pkg / "lib").mkdir(parents=True)
    (pkg / "package.json").write_text(
        json.dumps({"name": "@deepseek-ai/dsh", "version": version})
    )
    log = root / "spawns.log"
    script = pkg / "lib/bin.js"
    script.write_text(
        FAKE_DSH_TEMPLATE.format(python=sys.executable, version=version, log=str(log))
    )
    script.chmod(0o755)
    bin_dir = root / "bin"
    bin_dir.mkdir(exist_ok=True)
    (bin_dir / "dsh").symlink_to(script)
    return bin_dir / "dsh", log


def isolated_env(tmp_path: Path, extra_path: Path | None = None) -> dict[str, str]:
    """Build a private XDG environment with `~/.dsh` pre-created."""
    env = BaseCompositor.private_environment(
        tmp_path, prefix=AppTarget.current().prefix
    )
    home = Path(env["HOME"])
    (home / ".dsh").mkdir(parents=True, exist_ok=True)
    if extra_path is not None:
        env["PATH"] = f"{extra_path}:{env['PATH']}"
    return env


def quit_app(desktop: Desktop) -> None:
    """Quit via app.quit and wait until the process and bus name are gone."""
    desktop.activate("quit", object_path="/io/github/leavers/dsh_adw")
    wait_for(lambda: not desktop.application(), "dsh-adw exits cleanly")


def spawn_count(log: Path) -> int:
    """Return recorded `dsh web` child launches."""
    return len(log.read_text().splitlines()) if log.exists() else 0


@pytest.mark.parametrize("choice", ["Continue", "Cancel"])
def test_default_dsh_compat_modal(
    desktop: Desktop, tmp_path: Path, choice: str
) -> None:
    """Interactive Default dsh unverified prompts; Cancel blocks, Continue runs once."""
    dsh_bin, log = write_fake_dsh(tmp_path / "pkg", UNVERIFIED)
    env = isolated_env(tmp_path, dsh_bin.parent)
    env["DSH_ADW_MATRIX_PUBKEY"] = seed_matrix(Path(env["HOME"]), app_version())

    with launch_app(desktop, env, f"default_compat_{choice}"):
        root = wait_for(desktop.application, "dsh-adw application")
        desktop.narrate(
            f"Open unverified Default dsh ({UNVERIFIED}) interactively",
            NarrationCue(expect="Modal dialog appears before any dsh process starts"),
        )
        win_action(desktop, "open-default")
        modal = wait_for(
            lambda: desktop.find(root, "Unverified dsh version"), "compat modal"
        )
        assert spawn_count(log) == 0, "dsh web spawned before user confirmed"
        desktop.narrate(
            f"Click {choice} on the unverified dsh dialog",
            NarrationCue(
                target=modal,
                expect=(
                    "dsh stays unstarted"
                    if choice == "Cancel"
                    else "dsh web starts exactly once"
                ),
            ),
        )
        desktop.do_action(root, choice)
        wait_for(
            lambda: desktop.find(root, "Unverified dsh version") is None,
            "compat modal closed",
        )
        if choice == "Cancel":
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                assert spawn_count(log) == 0
                time.sleep(0.1)
        else:
            wait_for(lambda: spawn_count(log) == 1, "fake dsh web spawned once")
            # Give the main loop time to deliver any erroneous second outcome.
            time.sleep(1.5)
            assert spawn_count(log) == 1
        quit_app(desktop)


def test_default_dsh_missing_row_fails_open(desktop: Desktop, tmp_path: Path) -> None:
    """A client absent from the matrix never shows the Default modal."""
    dsh_bin, log = write_fake_dsh(tmp_path / "pkg", UNVERIFIED)
    env = isolated_env(tmp_path, dsh_bin.parent)
    env["DSH_ADW_MATRIX_PUBKEY"] = seed_matrix(Path(env["HOME"]), "99.99.99")

    with launch_app(desktop, env, "default_compat_missing_row"):
        root = wait_for(desktop.application, "dsh-adw application")
        desktop.narrate(
            "Open unverified Default dsh when client row is absent from matrix",
            NarrationCue(expect="No modal appears; dsh starts directly"),
        )
        win_action(desktop, "open-default")
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            assert desktop.find(root, "Unverified dsh version") is None
            time.sleep(0.2)
        wait_for(lambda: spawn_count(log) == 1, "fake dsh web spawned without prompt")
        quit_app(desktop)


class BootHandler(BaseHTTPRequestHandler):
    """Serve a minimal dsh web page with a configurable __DSH_BOOT__ version."""

    compatible = False

    def do_GET(self):
        ver = BASELINE.encode() if BootHandler.compatible else UNVERIFIED.encode()
        body = (
            b"<title>DeepSeek Harness</title><script>window.__DSH_BOOT__="
            b'{"release":{"version":"' + ver + b'"}};</script><h1>DeepSeek Harness</h1>'
        )
        self.send_body(body)

    def send_body(self, body: bytes) -> None:
        """Never cache the page or its version across navigations."""
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object) -> None:
        pass


def open_manual_url(desktop: Desktop, root: Node, url: str) -> None:
    """Open `url` as a manual connection from the chooser or via load-uri."""
    if desktop.set_entry_text(root, "dsh web URL", url):
        wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")
    else:
        win_action(desktop, "open-other")
        wait_for(
            lambda: desktop.set_entry_text(root, "dsh web URL", url),
            "dsh web URL entry for new manual tab",
        )
        wait_for(lambda: desktop.do_action(root, "Connect"), "Connect button")


def assert_banner_hidden(
    desktop: Desktop, root: Node, title: str, seconds: float
) -> None:
    """Assert `title` stays hidden for `seconds` seconds."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        assert desktop.find(root, title) is None
        time.sleep(0.2)


def dismiss_manual_banner(desktop: Desktop, root: Node, title: str) -> None:
    """Invoke the banner's Dismiss action and wait for the title to disappear."""
    assert desktop.find(root, "Dismiss", "button") is not None
    assert desktop.do_action(root, "Dismiss")
    wait_for(lambda: desktop.find(root, title) is None, "banner dismissed")


def test_manual_url_compat_banner(desktop: Desktop, tmp_path: Path) -> None:
    """Manual URL shows a non-modal Adw.Banner; Dismiss hides it until navigation."""
    env = isolated_env(tmp_path)
    env["DSH_ADW_MATRIX_PUBKEY"] = seed_matrix(Path(env["HOME"]), app_version())
    BootHandler.compatible = False

    server = ThreadingHTTPServer(("127.0.0.1", 0), BootHandler)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    port = server.server_address[1]
    url = f"http://127.0.0.1:{port}/"
    banner_title = f"{WARNING} ({UNVERIFIED})"

    try:
        with launch_app(desktop, env, "manual_compat_banner"):
            root = wait_for(desktop.application, "dsh-adw application")
            desktop.narrate(
                f"Connect to manual URL serving unverified dsh {UNVERIFIED}",
                NarrationCue(expect="Non-modal Adw.Banner appears at the top"),
            )
            open_manual_url(desktop, root, url)
            banner = wait_for(
                lambda: desktop.find(root, banner_title), "compat banner shown"
            )
            desktop.narrate(
                "Dismiss the banner for this view",
                NarrationCue(
                    target=banner,
                    expect="Banner hides and stays hidden without navigation",
                ),
            )
            dismiss_manual_banner(desktop, root, banner_title)
            assert_banner_hidden(desktop, root, banner_title, 1.5)
            assert_banner_reset_on_navigation(desktop, root, url, banner_title)
            quit_app(desktop)
    finally:
        BootHandler.compatible = False
        server.shutdown()
        server.server_close()


def assert_banner_reset_on_navigation(
    desktop: Desktop, root: Node, url: str, banner_title: str
) -> None:
    """Fresh navigation re-arms banner; compatible reload clears it; back re-arms."""
    desktop.narrate(
        "Open a fresh navigation to the same manual URL",
        NarrationCue(expect="Banner reappears on the new navigation"),
    )
    win_action(desktop, "open-other")
    open_manual_url(desktop, root, url)
    wait_for(
        lambda: desktop.find(root, banner_title),
        "banner reappears after fresh navigation",
    )
    desktop.narrate(
        f"Switch server to compatible dsh {BASELINE} and reload",
        NarrationCue(expect="Banner disappears because version is allowed"),
    )
    BootHandler.compatible = True
    win_action(desktop, "reload")
    wait_for(
        lambda: desktop.find(root, banner_title) is None,
        "compatible reload clears banner",
    )
    BootHandler.compatible = False
    win_action(desktop, "reload")
    wait_for(
        lambda: desktop.find(root, banner_title),
        "navigation reset re-arms banner",
    )
