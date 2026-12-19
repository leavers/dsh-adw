"""WebKit permission prompts, 4-button UX, AV unification, init signal, and settings."""

import os
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from subprocess import Popen, TimeoutExpired
from tempfile import TemporaryFile
from threading import Thread

import pytest
from common.desktop import Desktop, Node, call, wait_for

PAGE_TITLE = "Permission Test"
HTML = f"""<!doctype html>
<html>
  <head><title>{PAGE_TITLE}</title></head>
  <body>
    <button id="ask" type="button" autofocus>Ask Notifications</button>
    <button id="mic" type="button">Ask Mic</button>
    <button id="cam" type="button">Ask Cam</button>
    <button id="av" type="button">Ask Mic and Cam</button>
    <script>
      let count = 0;
      document.getElementById("ask").addEventListener("click", async () => {{
        count += 1;
        document.title = count + ":clicked";
        try {{
          const result = await Notification.requestPermission();
          const query = await navigator.permissions.query({{ name: "notifications" }});
          document.title = count + ":" + result + ":" + query.state;
        }} catch (err) {{
          document.title = count + ":err:" + err.name + ":" + err.message;
        }}
      }});
      async function askMedia(kind, opts) {{
        count += 1;
        try {{
          const stream = await navigator.mediaDevices.getUserMedia(opts);
          stream.getTracks().forEach((t) => t.stop());
          document.title = count + ":" + kind + ":ok";
        }} catch (err) {{
          document.title = count + ":" + kind + ":err:" + err.name;
        }}
      }}
      document.getElementById("mic").addEventListener(
        "click",
        () => askMedia("mic", {{ audio: true }}),
      );
      document.getElementById("cam").addEventListener(
        "click",
        () => askMedia("cam", {{ video: true }}),
      );
      document.getElementById("av").addEventListener(
        "click",
        () => askMedia("av", {{ audio: true, video: true }}),
      );
    </script>
  </body>
</html>
""".encode()

INIT_HTML = b"""<!doctype html>
<html>
  <head><title>Init Check</title></head>
  <body>
    <script>
      (async () => {
        const tag = new URLSearchParams(location.search).get("tag") || "init";
        const q = await navigator.permissions.query({ name: "notifications" });
        document.title = tag + ":" + Notification.permission + ":" + q.state;
      })();
    </script>
  </body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    """Serves a minimal HTML page that requests notification and media permissions."""

    def do_GET(self):
        body = INIT_HTML if self.path.startswith("/init") else HTML
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format: str, *args: object):
        return


@contextmanager
def http_server():
    """Serve the permission test page on a loopback ephemeral port."""
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_address[1]}"
    finally:
        server.shutdown()
        server.server_close()


@pytest.fixture
def mock_media(monkeypatch: pytest.MonkeyPatch):
    """Enable WebKit mock capture devices for deterministic media E2E checks."""
    monkeypatch.setenv("DSH_TEST_MOCK_MEDIA", "1")


def activate(desktop: Desktop, name: str, *args: tuple[str, object]):
    """Activate a window action over D-Bus."""
    endpoint = (
        "io.github.leavers.dsh-adw",
        "/io/github/leavers/dsh_adw/window/1",
        "org.gtk.Actions",
    )
    call(desktop.session, endpoint, "Activate", "sava{sv}", name, list(args), {})


def click_button(desktop: Desktop, root: Node, name: str):
    """Wait for a GTK button and trigger its primary AT-SPI action."""
    node = wait_for(lambda: desktop.find(root, name, "button"), f"button {name!r}")
    assert desktop.get(node, "Action.DoAction", "i", 0), f"Could not click {name!r}"


def open_preferences_with(
    desktop: Desktop, root: Node, expected_labels: tuple[str, ...]
):
    """Open Preferences and wait until every `expected_labels` row is visible."""
    activate(desktop, "preferences")
    for label in expected_labels:
        wait_for(lambda text=label: desktop.find(root, text), f"saved {label!r}")


def clear_and_close_preferences(desktop: Desktop, root: Node, button_name: str):
    """Trigger `button_name` in open Preferences, verify empty state, and close."""
    click_button(desktop, root, button_name)
    wait_for(
        lambda: desktop.find(root, "No saved site permissions"),
        "empty permissions state",
    )
    desktop.key(0xFF1B)
    wait_for(
        lambda: not desktop.find(root, "No saved site permissions"),
        "Preferences dialog to close",
    )


def choose_notification_prompt(
    desktop: Desktop, root: Node, ask_btn: Node, choice: str
) -> bool:
    """Prompt for notifications, pick `choice`, and report 4th-button visibility."""
    desktop.get(ask_btn, "Action.DoAction", "i", 0)
    wait_for(
        lambda: desktop.find(root, "Allow notifications?"),
        "notifications prompt",
    )
    had_fourth = desktop.find(root, "Deny and Do Not Ask Again", "button") is not None
    assert desktop.find(root, "Allow Once", "button")
    assert desktop.find(root, "Always Allow", "button")
    assert desktop.find(root, "Deny", "button")
    click_button(desktop, root, choice)
    return had_fourth


@contextmanager
def open_permission_page(desktop: Desktop, app: Popen[bytes]):
    """Start the permission test server and navigate `dsh-adw` to it."""
    with http_server() as origin:
        root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
        assert app.poll() is None
        activate(desktop, "load-uri", ("s", f"{origin}/"))
        wait_for(lambda: desktop.find(root, PAGE_TITLE, "tab"), "permission test tab")
        yield origin, root


@contextmanager
def launch_app_in_state(desktop: Desktop, state_dir: Path):
    """Run one `dsh-adw` instance against an existing `state_dir` XDG root."""
    data = state_dir / "data" / "dsh-adw"
    data.mkdir(parents=True, exist_ok=True)
    (state_dir / "workspace").mkdir(exist_ok=True)
    runtime_link = data / "runtime"
    if not runtime_link.exists():
        runtime_link.symlink_to(os.environ["E2E_RUNTIME"], target_is_directory=True)
    prefix = Path(os.environ["E2E_PREFIX"])
    env = os.environ | {
        "HOME": str(state_dir),
        "XDG_DATA_HOME": str(data.parent),
        "XDG_CONFIG_HOME": str(state_dir / "config"),
        "XDG_CACHE_HOME": str(state_dir / "cache"),
        "GSETTINGS_SCHEMA_DIR": str(prefix / "share/glib-2.0/schemas"),
    }
    with TemporaryFile() as log:
        process = Popen([prefix / "bin/dsh-adw"], env=env, stdout=log, stderr=log)
        try:
            wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            assert process.poll() is None
            yield root
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except TimeoutExpired:
                    process.kill()
                    process.wait()
            wait_for(lambda: not desktop.application(), "dsh-adw to exit cleanly")
            log.seek(0)
            output = log.read().decode(errors="replace")
            assert "CRITICAL" not in output, f"app logged critical:\n{output}"


def test_notification_4_button_dialog_and_preferences(
    desktop: Desktop, app: Popen[bytes]
):
    with open_permission_page(desktop, app) as (origin, root):
        ask_btn = wait_for(
            lambda: desktop.find(root, "Ask Notifications"),
            "Ask Notifications button",
        )

        # 1. First ask omits permanent deny; Return confirms default "Allow Once".
        desktop.get(ask_btn, "Action.DoAction", "i", 0)
        wait_for(lambda: desktop.find(root, "Allow notifications?"), "first prompt")
        assert not desktop.find(root, "Deny and Do Not Ask Again", "button")
        desktop.key(0xFF0D)
        wait_for(
            lambda: desktop.find(root, "1:granted:prompt", "tab"),
            "granted once without persisted state",
        )

        # 2. Second ask still shows 3 choices; soft Deny keeps query at prompt.
        assert not choose_notification_prompt(desktop, root, ask_btn, "Deny")
        wait_for(
            lambda: desktop.find(root, "2:denied:prompt", "tab"),
            "soft deny leaves permissions query as prompt",
        )

        # 3. Third ask after prior Deny adds "Deny and Do Not Ask Again" beside "Deny".
        assert choose_notification_prompt(desktop, root, ask_btn, "Always Allow")
        wait_for(
            lambda: desktop.find(root, "3:granted:granted", "tab"),
            "granted status after always allow",
        )

        # 4. Subsequent request skips the dialog cleanly.
        desktop.get(ask_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "4:granted:granted", "tab"),
            "saved always allow without prompt",
        )
        assert not desktop.find(root, "Allow Once", "button")

        # 5. Revoke in Preferences, then verify Deny -> Deny and Do Not Ask Again.
        open_preferences_with(desktop, root, (origin, "Notifications — Allowed"))
        clear_and_close_preferences(desktop, root, "Revoke Permission")

        assert not choose_notification_prompt(desktop, root, ask_btn, "Deny")
        wait_for(
            lambda: desktop.find(root, "5:denied:prompt", "tab"),
            "soft deny after revoke",
        )

        assert choose_notification_prompt(
            desktop, root, ask_btn, "Deny and Do Not Ask Again"
        )
        wait_for(
            lambda: desktop.find(root, "6:denied:denied", "tab"),
            "permanent deny updates query to denied",
        )

        desktop.get(ask_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "7:denied:denied", "tab"),
            "permanent deny auto-rejects without prompt",
        )
        assert not desktop.find(root, "Deny", "button")


def test_notification_init_persisted_across_restart(desktop: Desktop, tmp_path: Path):
    with http_server() as origin_allow, http_server() as origin_deny:
        with launch_app_in_state(desktop, tmp_path) as root:
            activate(desktop, "load-uri", ("s", f"{origin_allow}/"))
            wait_for(lambda: desktop.find(root, PAGE_TITLE, "tab"), "allow origin tab")
            ask_allow = wait_for(
                lambda: desktop.find(root, "Ask Notifications"), "allow button"
            )
            desktop.get(ask_allow, "Action.DoAction", "i", 0)
            wait_for(
                lambda: desktop.find(root, "Always Allow", "button"),
                "always allow choice",
            )
            click_button(desktop, root, "Always Allow")
            wait_for(
                lambda: desktop.find(root, "1:granted:granted", "tab"),
                "allow origin granted",
            )

            activate(desktop, "load-uri", ("s", f"{origin_deny}/"))
            wait_for(lambda: desktop.find(root, PAGE_TITLE, "tab"), "deny origin tab")
            ask_deny = wait_for(
                lambda: desktop.find(root, "Ask Notifications"), "deny button"
            )
            desktop.get(ask_deny, "Action.DoAction", "i", 0)
            wait_for(lambda: desktop.find(root, "Deny", "button"), "first deny choice")
            click_button(desktop, root, "Deny")
            wait_for(
                lambda: desktop.find(root, "1:denied:prompt", "tab"),
                "deny origin soft deny",
            )
            desktop.get(ask_deny, "Action.DoAction", "i", 0)
            wait_for(
                lambda: desktop.find(root, "Deny and Do Not Ask Again", "button"),
                "permanent deny choice",
            )
            click_button(desktop, root, "Deny and Do Not Ask Again")
            wait_for(
                lambda: desktop.find(root, "2:denied:denied", "tab"),
                "deny origin permanent deny",
            )

        ini_path = tmp_path / "data" / "dsh-adw" / "data" / "permissions.ini"
        ini_text = ini_path.read_text()
        assert "deny-forever" in ini_text, f"missing deny-forever in:\n{ini_text}"

        with launch_app_in_state(desktop, tmp_path) as root:
            activate(desktop, "load-uri", ("s", f"{origin_allow}/init?tag=allow"))
            allow_tab = wait_for(
                lambda: next(
                    (
                        label
                        for _, _, kind, label in desktop.tree(root)
                        if kind == "tab" and label.startswith("allow:")
                    ),
                    None,
                ),
                "allow init tab",
            )
            assert allow_tab == "allow:granted:granted", (
                f"got {allow_tab!r} from:\n{ini_text}"
            )

            # Confirm origin_deny still rejects without showing a prompt after restart.
            activate(desktop, "load-uri", ("s", f"{origin_deny}/"))
            wait_for(
                lambda: desktop.find(root, PAGE_TITLE, "tab"),
                "deny origin page after restart",
            )
            ask_deny2 = wait_for(
                lambda: desktop.find(root, "Ask Notifications"),
                "Ask Notifications after restart",
            )
            desktop.get(ask_deny2, "Action.DoAction", "i", 0)
            wait_for(
                lambda: desktop.find(root, "1:denied:denied", "tab"),
                "persisted permanent deny auto-rejects across restart",
            )
            assert not desktop.find(root, "Deny", "button")


def test_media_av_unification_and_preferences_clear(
    mock_media: None, desktop: Desktop, app: Popen[bytes]
):
    with open_permission_page(desktop, app) as (_, root):
        av_btn = wait_for(
            lambda: desktop.find(root, "Ask Mic and Cam"),
            "Ask Mic and Cam button",
        )
        desktop.get(av_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "Allow camera and microphone access?"),
            "combined camera and microphone prompt",
        )
        click_button(desktop, root, "Always Allow")
        wait_for(
            lambda: desktop.find(root, "1:av:ok", "tab"),
            "combined av allow result",
        )

        # Preferences groups matching mic+cam into one row and revokes both together.
        open_preferences_with(desktop, root, ("Camera and Microphone — Allowed",))
        assert not desktop.find(root, "Microphone — Allowed")
        assert not desktop.find(root, "Camera — Allowed")
        clear_and_close_preferences(desktop, root, "Revoke Permission")

        # Reload so WebKit's per-document media cache does not skip the prompt check.
        activate(desktop, "reload")
        wait_for(
            lambda: desktop.find(root, PAGE_TITLE, "tab"),
            "permission test tab to reload after revoke",
        )

        # Neither mic nor cam remained allowed after combined revoke.
        mic_btn = wait_for(lambda: desktop.find(root, "Ask Mic"), "Ask Mic button")
        desktop.get(mic_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "Allow microphone access?"),
            "microphone prompts again after combined revoke",
        )
        click_button(desktop, root, "Always Allow")
        wait_for(lambda: desktop.find(root, "1:mic:ok", "tab"), "mic allow result")

        cam_btn = wait_for(lambda: desktop.find(root, "Ask Cam"), "Ask Cam button")
        desktop.get(cam_btn, "Action.DoAction", "i", 0)
        wait_for(lambda: desktop.find(root, "Allow camera access?"), "camera prompt")
        click_button(desktop, root, "Deny")
        wait_for(
            lambda: desktop.find(root, "2:cam:err:NotAllowedError", "tab"),
            "camera soft deny result",
        )

        desktop.get(cam_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "Deny and Do Not Ask Again", "button"),
            "camera second ask offers permanent deny",
        )
        click_button(desktop, root, "Deny and Do Not Ask Again")
        wait_for(
            lambda: desktop.find(root, "3:cam:err:NotAllowedError", "tab"),
            "camera permanent deny result",
        )

        # Divergent mic (Allowed) + cam (Never Allowed) list separately until Clear All.
        open_preferences_with(
            desktop,
            root,
            ("Microphone — Allowed", "Camera — Never Allowed"),
        )
        clear_and_close_preferences(desktop, root, "Clear All")

        desktop.get(cam_btn, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "Allow camera access?"),
            "camera prompts again after clear all",
        )
        click_button(desktop, root, "Allow Once")
        wait_for(
            lambda: desktop.find(root, "4:cam:ok", "tab"), "camera allow once result"
        )
