"""Process lifecycle and redacted log capture for isolated test sessions."""

from __future__ import annotations

import os
import re
from collections.abc import Mapping, Sequence
from contextlib import ExitStack
from pathlib import Path
from subprocess import Popen, TimeoutExpired
from tempfile import TemporaryFile
from typing import IO


def redact(text: str) -> str:
    """Do not persist launch URLs, which can contain dsh session tokens."""
    return re.sub(r"https?://[^\s]+", "[URL]", text)


def log_tail(log: IO[bytes]) -> str:
    """Read recent output without moving the running child's write offset."""
    fd = log.fileno()
    offset = max(0, os.fstat(fd).st_size - 32_768)
    return redact(os.pread(fd, 32_768, offset).decode(errors="replace"))


def spawn(
    stack: ExitStack,
    name: str,
    args: Sequence[str | Path],
    env: Mapping[str, str],
) -> tuple[Popen[bytes], IO[bytes]]:
    """Start a child process, terminate it on exit, and write redacted log tail."""
    log = stack.enter_context(TemporaryFile())
    process = Popen([str(part) for part in args], env=dict(env), stdout=log, stderr=log)

    def stop() -> None:
        """Stop the child process and persist a redacted log tail if configured."""
        if process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=3)
            except TimeoutExpired:
                process.kill()
                process.wait()
        if log_root := os.environ.get("E2E_LOGS"):
            target_dir = Path(log_root)
            target_dir.mkdir(parents=True, exist_ok=True)
            (target_dir / f"{name}.log").write_text(log_tail(log))

    stack.callback(stop)
    return process, log
