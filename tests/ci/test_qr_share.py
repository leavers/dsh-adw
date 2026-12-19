"""CI test: decode share QR code, connect isolated client, chat with mock LLM."""

from __future__ import annotations

import http.client
import os
import re
import socket
import subprocess
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from time import sleep
from urllib.parse import urlsplit

from common.a11y import A11Y_BUS, call, get_a11y, spawn, wait_for, walk_tree
from common.compositors import DISPLAY
from common.desktop import COMPOSER, Desktop, Node, launch_app, press
from common.marks import compositor, requires
from common.mock_llm import MockLlmServer
from jeepney.io.blocking import DBusConnection, open_dbus_connection

from .helpers import (
    app_prefix,
    ci_env,
    find_node_on,
    focus_and_send_prompt,
    gsettings,
    joined_transcript,
    open_builtin_workspace,
    wait_dsh_app,
)

pytestmark = [compositor("mutter"), requires("a11y", "input", "capture")]


def _displayed_share_url(desktop: Desktop, root: Node) -> str:
    """Return the `http://...` URL shown inside the Share dialog, if any."""
    for _, node, role, _ in desktop.tree(root):
        if role == "label":
            text = desktop.get(node, "Text.GetText", "ii", 0, -1)
            if text.startswith("http://"):
                return text
    return ""


def _qr_bounds(desktop: Desktop, root: Node) -> tuple[int, int]:
    """Return `(width, height)` of the rendered QR picture once sized."""
    for _, node, role, _ in desktop.tree(root):
        if role != "image":
            continue
        _, _, width, height = desktop.get(node, "Component.GetExtents", "u", 1)
        if width >= 290:
            return int(width), int(height)
    return 0, 0


def _decode_qr(desktop: Desktop, image_path: Path) -> str:
    """Capture a compositor frame and decode the displayed QR code with `zbarimg`."""
    desktop.screenshot(image_path)
    result = subprocess.run(
        ["zbarimg", "--quiet", "--raw", str(image_path)],
        capture_output=True,
        text=True,
        check=True,
    )
    return result.stdout.strip()


def _save_client_diagnostics(
    desktop: Desktop,
    a11y: DBusConnection,
    client_root: Node,
    tag: str,
) -> list[str]:
    """Save screenshot and AT-SPI tree of the isolated client into `E2E_LOGS`."""
    lines = [
        f"{'  ' * depth}{role}: {label}"
        for depth, _, role, label in walk_tree(a11y, client_root)
    ]
    if log_root := os.environ.get("E2E_LOGS"):
        target_dir = Path(log_root)
        target_dir.mkdir(parents=True, exist_ok=True)
        (target_dir / f"{tag}.tree").write_text("\n".join(lines) + "\n")
        try:
            desktop.screenshot(target_dir / f"{tag}.png")
        except Exception as exc:  # noqa: BLE001 - diagnostic capture must not mask test error
            (target_dir / f"{tag}.png.err").write_text(repr(exc) + "\n")
    return [line.strip() for line in lines if line.strip()][-15:]


def _probe_relay_assets(qr_url: str) -> None:
    """Verify the share relay serves HTML and every referenced script/stylesheet."""
    parts = urlsplit(qr_url)
    host = parts.hostname or "127.0.0.1"
    port = parts.port or 80
    path = f"{parts.path}?{parts.query}" if parts.query else parts.path

    conn = http.client.HTTPConnection(host, port, timeout=10)
    try:
        conn.request("GET", path)
        resp = conn.getresponse()
        resp.read()
        assert resp.status == 303, f"token redeem returned {resp.status}"
        cookie_hdr = resp.getheader("Set-Cookie", "")
        cookie_pair = cookie_hdr.split(";", 1)[0]
        assert cookie_pair.startswith("dsh-share="), f"bad cookie {cookie_hdr!r}"
    finally:
        conn.close()

    headers = {"Cookie": cookie_pair}
    conn = http.client.HTTPConnection(host, port, timeout=10)
    try:
        conn.request("GET", "/", headers=headers)
        resp = conn.getresponse()
        html = resp.read().decode("utf-8", errors="replace")
        assert resp.status == 200, f"GET / returned {resp.status}"
    finally:
        conn.close()

    assets = re.findall(r"""(?:src|href)=["'](/[^"']+)["']""", html)
    failures: list[str] = []

    def fetch_asset(asset: str) -> str | None:
        """Fetch one asset through the relay with gzip + keep-alive headers."""
        conn = http.client.HTTPConnection(host, port, timeout=10)
        try:
            conn.request(
                "GET",
                asset,
                headers={
                    **headers,
                    "Connection": "keep-alive",
                    "Accept-Encoding": "gzip, deflate, br",
                },
            )
            resp = conn.getresponse()
            body = resp.read()
            expected = resp.getheader("Content-Length")
            if resp.status != 200:
                return f"{asset}: status={resp.status} len={len(body)}"
            if expected is not None and len(body) != int(expected):
                return f"{asset}: truncated {len(body)}/{expected}"
            return None
        except Exception as exc:  # noqa: BLE001 - collect every failing asset
            return f"{asset}: {exc!r}"
        finally:
            conn.close()

    with ThreadPoolExecutor(max_workers=8) as pool:
        failures = [err for err in pool.map(fetch_asset, assets) if err]
    assert not failures, f"relay asset fetch failures: {failures}"


def _focus_and_send_qr_prompt(
    desktop: Desktop,
    a11y: DBusConnection,
    client_root: Node,
    text: str,
) -> None:
    """Focus the client composer, verify typed text landed, then send."""
    try:
        wait_for(
            lambda: find_node_on(a11y, client_root, COMPOSER),
            "client chat message composer via QR relay",
            timeout=45,
        )
    except AssertionError as err:
        tail = _save_client_diagnostics(desktop, a11y, client_root, "qr_client_fail")
        raise AssertionError(f"{err} (tree_tail={tail!r})") from err
    focus_and_send_prompt(desktop, a11y, client_root, text)


def _client_chat_over_qr(
    desktop: Desktop, client_dir: Path, qr_url: str, mock: MockLlmServer
) -> None:
    """Launch an isolated client on `qr_url` and chat with the mock LLM."""
    client_run = client_dir / "run"
    client_run.mkdir(parents=True, exist_ok=True)
    client_run.chmod(0o700)
    bus_addr = f"unix:path={client_run / 'bus'}"
    client_env = ci_env(
        client_dir,
        extra_env={
            "XDG_RUNTIME_DIR": str(client_run),
            "DBUS_SESSION_BUS_ADDRESS": bus_addr,
            # Point directly at the compositor's Wayland socket while keeping D-Bus
            # isolated from the host app.
            "WAYLAND_DISPLAY": str(Path(os.environ["XDG_RUNTIME_DIR"]) / DISPLAY),
        },
    )
    for secret in ("DEEPSEEK_BASE_URL", "DEEPSEEK_API_KEY", "DSH_TEST_LAN_HOST"):
        client_env.pop(secret, None)

    with ExitStack() as stack:
        spawn(
            stack,
            "qr_client_dbus",
            ["dbus-daemon", "--session", "--nofork", f"--address={bus_addr}"],
            client_env,
        )
        wait_for(lambda: (client_run / "bus").is_socket(), "client session dbus")
        session = stack.enter_context(open_dbus_connection(bus_addr))
        (a11y_addr,) = wait_for(
            lambda: call(session, A11Y_BUS, "GetAddress"), "client a11y bus"
        )
        a11y = stack.enter_context(open_dbus_connection(a11y_addr))

        client_proc, _ = spawn(
            stack,
            "qr_client",
            [app_prefix() / "bin/dsh-adw", qr_url],
            client_env,
        )
        client_root = wait_for(lambda: wait_dsh_app(a11y), "client dsh-adw AT-SPI")

        def client_active() -> bool:
            assert client_proc.poll() is None, "client dsh-adw exited unexpectedly"
            windows = [
                node
                for _, node, role, _ in walk_tree(a11y, client_root)
                if role == "window"
            ]
            if not windows:
                return False
            if any(
                get_a11y(a11y, w, "Accessible.GetState")[0] & (1 << 1) for w in windows
            ):
                return True
            desktop.key(0xFFE1)
            return any(
                get_a11y(a11y, w, "Accessible.GetState")[0] & (1 << 1) for w in windows
            )

        wait_for(client_active, "client window active")
        _focus_and_send_qr_prompt(desktop, a11y, client_root, "hello via qr")
        try:
            wait_for(
                lambda: (
                    "MOCK_REPLY(turns=1,retry=0): hello via qr"
                    in joined_transcript(a11y, client_root)
                ),
                "mock LLM reply over QR relay",
                timeout=45,
            )
        except AssertionError as err:
            tail = _save_client_diagnostics(
                desktop, a11y, client_root, "qr_client_reply_fail"
            )
            transcript_text = joined_transcript(a11y, client_root)
            raise AssertionError(
                f"{err} (chat_calls={len(mock.state.chat_calls)}, "
                f"transcript={transcript_text[-400:]!r}, tree_tail={tail!r})"
            ) from err


def test_qr_share_decode_connect_and_mock_chat(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Decode the QR image via screenshot, connect a fresh client, and chat."""
    with MockLlmServer() as mock:
        env = ci_env(
            tmp_path / "host",
            extra_env={
                "DEEPSEEK_BASE_URL": mock.url,
                "DEEPSEEK_API_KEY": "sk-mock-ci-test",
                "DSH_TEST_LAN_HOST": "127.0.0.1",
            },
            need_runtime=True,
        )
        gsettings(
            env, "set", "io.github.leavers.dsh-adw", "default-mode", "builtin-dsh"
        )
        with launch_app(desktop, env, "qr_host"):
            root = wait_for(desktop.application, "dsh-adw application")
            open_builtin_workspace(desktop, root)

            desktop.activate("share", object_path="/io/github/leavers/dsh_adw/window/1")
            wait_for(lambda: desktop.find(root, "Start Sharing"), "the share dialog")
            press(desktop, root, "Start Sharing", 0x20)

            shown_url = wait_for(
                lambda: _displayed_share_url(desktop, root), "share URL in dialog"
            )
            match = re.fullmatch(
                r"http://127\.0\.0\.1:(\d+)/\?token=([A-Za-z0-9_-]{22})", shown_url
            )
            assert match, f"Unexpected share URL: {shown_url}"
            port = int(match[1])
            wait_for(lambda: _qr_bounds(desktop, root)[0] >= 290, "rendered QR picture")
            # Let the newly drawn QR texture commit before grabbing a PipeWire frame.
            sleep(0.3)

            decoded_url = wait_for(
                lambda: _decode_qr(desktop, tmp_path / "share-dialog.png"),
                "zbarimg QR decode",
            )
            assert decoded_url == shown_url

            desktop.key(0xFF1B)
            wait_for(
                lambda: not desktop.find(root, "Start Sharing"),
                "share dialog to close",
            )

            _probe_relay_assets(decoded_url)
            _client_chat_over_qr(desktop, tmp_path / "client", decoded_url, mock)
            assert len(mock.state.chat_calls) == 1

            wait_for(desktop.app_active, "host window to regain focus")
            desktop.activate("share", object_path="/io/github/leavers/dsh_adw/window/1")
            wait_for(lambda: desktop.find(root, "Start Sharing"), "share dialog reopen")
            press(desktop, root, "Start Sharing", 0x20)
            wait_for(
                lambda: not _displayed_share_url(desktop, root),
                "share URL to clear when stopped",
            )
            with socket.socket() as probe:
                probe.settimeout(0.5)
                assert probe.connect_ex(("127.0.0.1", port)) != 0
