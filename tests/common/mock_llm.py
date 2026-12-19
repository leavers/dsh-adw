"""Local loopback Anthropic Messages SSE mock server for deterministic chat tests."""

from __future__ import annotations

import json
import re
import threading
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import IO, Any

_REMINDER_RE = re.compile(r"\s*<system-reminder>.*$", re.DOTALL)
_TITLE_PREFIX = "Generate the session title from this JSON array of human messages:"


def _extract_last_text(body: dict[str, Any]) -> str:
    """Return plain user text from the last message without system reminders."""
    messages = body.get("messages", [])
    if not messages:
        return ""
    content = messages[-1].get("content", "")
    if isinstance(content, str):
        raw = content
    elif isinstance(content, list):
        raw = " ".join(
            str(block.get("text", "")) for block in content if isinstance(block, dict)
        )
    else:
        raw = str(content)
    return _REMINDER_RE.sub("", raw).strip()


def _write_sse(wfile: IO[bytes], event: str, data: dict[str, Any]) -> None:
    """Write and flush a single Anthropic SSE event frame."""
    payload = f"event: {event}\ndata: {json.dumps(data)}\n\n".encode("utf-8")
    wfile.write(payload)
    wfile.flush()


def _write_json_error(handler: BaseHTTPRequestHandler, message: str) -> None:
    """Write a 500 Anthropic-shaped JSON error response."""
    err = json.dumps(
        {"type": "error", "error": {"type": "api_error", "message": message}}
    ).encode("utf-8")
    handler.send_response(500)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(err)))
    handler.end_headers()
    handler.wfile.write(err)


def _stream_delta(wfile: IO[bytes], text: str) -> None:
    """Emit one `content_block_delta` text chunk."""
    _write_sse(
        wfile,
        "content_block_delta",
        {
            "type": "content_block_delta",
            "index": 0,
            "delta": {"type": "text_delta", "text": text},
        },
    )


def _stream_slow(wfile: IO[bytes], state: MockLlmState) -> None:
    """Stream incremental chunks until stopped or client disconnects."""
    _stream_delta(wfile, "SLOW_PART_1 ")
    for idx in range(2, 40):
        if state.stop_event.wait(0.2):
            break
        _stream_delta(wfile, f"part_{idx} ")


def _write_sse_stream(
    wfile: IO[bytes],
    state: MockLlmState,
    body: dict[str, Any],
    meta: tuple[str, bool, int],
) -> None:
    """Emit all Anthropic SSE frames for one completion response."""
    last_text, is_title, retry_count = meta
    _write_sse(
        wfile,
        "message_start",
        {
            "type": "message_start",
            "message": {
                "id": "msg_mock_1",
                "type": "message",
                "role": "assistant",
                "model": body.get("model", "deepseek-flash"),
                "content": [],
                "stop_reason": None,
                "stop_sequence": None,
                "usage": {"input_tokens": 10, "output_tokens": 1},
            },
        },
    )
    _write_sse(
        wfile,
        "content_block_start",
        {
            "type": "content_block_start",
            "index": 0,
            "content_block": {"type": "text", "text": ""},
        },
    )
    if is_title:
        _stream_delta(wfile, "Mock Session")
    elif "[STREAM_SLOW]" in last_text:
        _stream_slow(wfile, state)
    else:
        turns = len(body.get("messages", []))
        _stream_delta(
            wfile, f"MOCK_REPLY(turns={turns},retry={retry_count}): {last_text}"
        )
    _write_sse(wfile, "content_block_stop", {"type": "content_block_stop", "index": 0})
    _write_sse(
        wfile,
        "message_delta",
        {
            "type": "message_delta",
            "delta": {"stop_reason": "end_turn", "stop_sequence": None},
            "usage": {"output_tokens": 12},
        },
    )
    _write_sse(wfile, "message_stop", {"type": "message_stop"})


def _send_sse_response(
    handler: BaseHTTPRequestHandler,
    state: MockLlmState,
    body: dict[str, Any],
    meta: tuple[str, bool, int],
) -> None:
    """Stream a complete Anthropic Messages SSE response."""
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Cache-Control", "no-cache")
    handler.end_headers()
    try:
        _write_sse_stream(handler.wfile, state, body, meta)
    except BrokenPipeError, ConnectionResetError, OSError:
        state.disconnected.set()


@dataclass
class MockLlmState:
    """Mutable state observed and controlled by mock-LLM chat tests."""

    calls: list[dict[str, Any]] = field(default_factory=list)
    retry_count: int = 0
    stop_event: threading.Event = field(default_factory=threading.Event)
    disconnected: threading.Event = field(default_factory=threading.Event)
    lock: threading.Lock = field(default_factory=threading.Lock)

    @property
    def chat_calls(self) -> list[dict[str, Any]]:
        """Return captured `/v1/messages` calls excluding title-generation prompts."""
        with self.lock:
            return [call for call in self.calls if not call.get("is_title")]

    def record_call(
        self, path: str, body: dict[str, Any]
    ) -> tuple[str, bool, int, bool]:
        """Record one request and return `(last_text, is_title, retries, fail)`."""
        messages = body.get("messages", [])
        last_text = _extract_last_text(body)
        is_title = last_text.startswith(_TITLE_PREFIX)
        with self.lock:
            self.calls.append(
                {
                    "path": path,
                    "messages": len(messages),
                    "last_text": last_text,
                    "is_title": is_title,
                    "body": body,
                }
            )
            should_fail = "[RETRY_ONCE]" in last_text and self.retry_count == 0
            if should_fail:
                self.retry_count += 1
            return last_text, is_title, self.retry_count, should_fail


def _make_handler(state: MockLlmState) -> type[BaseHTTPRequestHandler]:
    """Create an HTTP handler bound to `state`."""

    class Handler(BaseHTTPRequestHandler):
        """Serve deterministic Anthropic Messages SSE responses on loopback."""

        def do_GET(self) -> None:
            """Answer simple health checks."""
            body = b'{"status":"ok"}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self) -> None:
            """Handle `/v1/messages` with SSE streaming, slow stream, or 500 retry."""
            length = int(self.headers.get("Content-Length", "0"))
            body = json.loads(self.rfile.read(length).decode("utf-8"))
            last_text, is_title, retry_count, should_fail = state.record_call(
                self.path, body
            )
            if should_fail:
                _write_json_error(self, "Mock transient failure")
                return
            _send_sse_response(self, state, body, (last_text, is_title, retry_count))

        def log_message(self, format: str, *args: object) -> None:
            return

    return Handler


class MockLlmServer:
    """Context-managed loopback HTTP server simulating an Anthropic Messages API."""

    def __init__(self) -> None:
        self.state = MockLlmState()
        self._server = ThreadingHTTPServer(("127.0.0.1", 0), _make_handler(self.state))
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def url(self) -> str:
        """Return the base URL (`http://127.0.0.1:<port>`) for `DEEPSEEK_BASE_URL`."""
        return f"http://127.0.0.1:{self._server.server_address[1]}"

    def env(self) -> dict[str, str]:
        """Return environment variables pointing `dsh` at this mock endpoint."""
        return {
            "DEEPSEEK_BASE_URL": self.url,
            "DEEPSEEK_API_KEY": "sk-test-mock",
        }

    def __enter__(self) -> MockLlmServer:
        self._thread.start()
        return self

    def __exit__(self, *_: object) -> None:
        self.state.stop_event.set()
        self._server.shutdown()
        self._server.server_close()
