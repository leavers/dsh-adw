"""CI test: decode share QR code, connect isolated client, chat with mock LLM."""

from __future__ import annotations

import http.client
import os
import re
import socket
import subprocess
import threading
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path
from time import monotonic, sleep
from urllib.parse import urlsplit

from common.a11y import A11Y_BUS, call, get_a11y, spawn, wait_for, walk_tree
from common.compositors import DISPLAY
from common.desktop import Desktop, Node, launch_app, press
from common.marks import compositor, requires
from common.mock_llm import MockLlmServer
from jeepney.io.blocking import DBusConnection, open_dbus_connection

from .helpers import (
    app_prefix,
    ci_env,
    find_composer,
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


class _RelayTap:
    """Transparent loopback TCP proxy recording per-connection HTTP/WS traffic."""

    def __init__(self, target_url: str) -> None:
        parsed = urlsplit(target_url)
        self._upstream = (parsed.hostname or "127.0.0.1", parsed.port or 80)
        self._server = socket.create_server(("127.0.0.1", 0))
        self._server.settimeout(0.2)
        proxy_port = self._server.getsockname()[1]
        self._old_auth = f"127.0.0.1:{proxy_port}".encode()
        self._new_auth = f"{self._upstream[0]}:{self._upstream[1]}".encode()
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._t0 = monotonic()
        self._conn_seq = 0
        self.events: list[str] = []
        self.url = f"http://127.0.0.1:{proxy_port}{parsed.path}?{parsed.query}"
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _record(self, tag: str, entry: str) -> None:
        """Append one timestamped wire event for failure diagnostics."""
        ms = int((monotonic() - self._t0) * 1000)
        with self._lock:
            self.events.append(f"{tag}@{ms}ms {entry}")

    @staticmethod
    def _short_req(line: str) -> str:
        """Shorten huge `/plugins/??...` lines while preserving the tail."""
        if len(line) <= 72:
            return line
        return f"{line[:42]}..{line[-28:]}"

    def _record_chunk(self, tag: str, data: bytes, at_head: bool) -> bool:
        """Record request/status heads and report if the next chunk starts a head."""
        is_req = tag.endswith("C")
        if at_head and (is_req or data.startswith(b"HTTP/")):
            head, _, _ = data.partition(b"\r\n\r\n")
            line = head.split(b"\r\n", 1)[0].decode(errors="replace")
            if is_req:
                self._record(tag, self._short_req(line))
            else:
                low = head.lower()
                flags = "".join(
                    flag
                    for needle, flag in (
                        (b"content-length:", "L"),
                        (b"transfer-encoding: chunked", "C"),
                        (b"content-encoding: gzip", "G"),
                        (b"connection: close", "X"),
                    )
                    if needle in low
                )
                self._record(tag, f"{line} [{flags}]")
        return b"\r\n\r\n" in data if is_req else data.endswith(b"0\r\n\r\n")

    def _pipe(self, tag: str, src: socket.socket, dst: socket.socket) -> None:
        """Forward one direction of a TCP stream until EOF or stop."""
        is_req = tag.endswith("C")
        total = 0
        at_head = not is_req
        try:
            while not self._stop.is_set():
                chunk = src.recv(65536)
                if not chunk:
                    self._record(tag, f"EOF ({total}B)")
                    break
                if is_req:
                    chunk = chunk.replace(self._old_auth, self._new_auth)
                total += len(chunk)
                at_head = self._record_chunk(tag, chunk, at_head)
                dst.sendall(chunk)
        except OSError as exc:
            self._record(tag, f"ERR {exc} ({total}B)")
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    def _handle(self, client: socket.socket) -> None:
        """Rewrite Host/Origin to match the relay and tap both directions."""
        with self._lock:
            self._conn_seq += 1
            cid = self._conn_seq
        ctag, stag = f"#{cid}C", f"#{cid}S"
        try:
            upstream = socket.create_connection(self._upstream, timeout=5)
        except OSError as exc:
            self._record(ctag, f"CONNECT ERR {exc}")
            client.close()
            return
        try:
            upstream.settimeout(None)
            client.settimeout(5)
            data = client.recv(65536)
            if not data:
                self._record(ctag, "EMPTY")
                return
            rewritten = data.replace(self._old_auth, self._new_auth)
            self._record_chunk(ctag, rewritten, at_head=True)
            upstream.sendall(rewritten)
            client.settimeout(None)
            t1 = threading.Thread(
                target=self._pipe,
                args=(ctag, client, upstream),
                daemon=True,
            )
            t2 = threading.Thread(
                target=self._pipe,
                args=(stag, upstream, client),
                daemon=True,
            )
            t1.start()
            t2.start()
            t1.join(timeout=60)
            t2.join(timeout=60)
        finally:
            client.close()
            upstream.close()

    def _accept_loop(self) -> None:
        """Accept client connections until `close()` is called."""
        while not self._stop.is_set():
            try:
                conn, _ = self._server.accept()
            except TimeoutError:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def close(self) -> None:
        """Stop accepting and close the listening socket."""
        self._stop.set()
        self._server.close()
        self._thread.join(timeout=2)


def _relay_tap(target_url: str) -> tuple[str, list[str], Callable[[], None]]:
    """Start a `_RelayTap` and return `(url, events, close)`."""
    tap = _RelayTap(target_url)
    return tap.url, tap.events, tap.close


def _focus_and_send_qr_prompt(
    desktop: Desktop,
    a11y: DBusConnection,
    client_root: Node,
    wire_events: list[str],
) -> None:
    """Focus the client composer, verify typed text landed, then send."""
    try:
        wait_for(
            lambda: find_composer(a11y, client_root),
            "client chat message composer via QR relay",
            timeout=45,
        )
    except AssertionError as err:
        tail = _save_client_diagnostics(desktop, a11y, client_root, "qr_client_fail")
        raise AssertionError(
            f"{err} (wire={wire_events[-80:]!r}, tree_tail={tail!r})"
        ) from err
    focus_and_send_prompt(desktop, a11y, client_root, "hello via qr")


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

        client_url, wire_events, close_tap = _relay_tap(qr_url)
        stack.callback(close_tap)
        client_proc, _ = spawn(
            stack,
            "qr_client",
            [app_prefix() / "bin/dsh-adw", client_url],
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
        _focus_and_send_qr_prompt(desktop, a11y, client_root, wire_events)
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
