"""End-to-end built-in `dsh` chat, retry, and streaming abort tests with mock LLM."""

from __future__ import annotations

from pathlib import Path

import pytest
from common.a11y import wait_for
from common.desktop import Desktop, launch_app
from common.marks import compositor, requires
from common.mock_llm import MockLlmServer

from .helpers import (
    ci_env,
    gsettings,
    joined_transcript,
    open_builtin_workspace,
    send_prompt,
)

pytestmark = [
    compositor("mutter"),
    requires("a11y", "input"),
    pytest.mark.domain_chat,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_ci_mutter,
    pytest.mark.suite_flatpak,
]


def test_builtin_dsh_chat_turns_retry_and_stop(
    desktop: Desktop, tmp_path: Path
) -> None:
    """Verify single-turn, multi-turn, `[RETRY_ONCE]`, and `[STREAM_SLOW]` stop."""
    with MockLlmServer() as mock:
        env = ci_env(
            tmp_path,
            extra_env={
                "DEEPSEEK_BASE_URL": mock.url,
                "DEEPSEEK_API_KEY": "sk-mock-ci-test",
            },
            need_runtime=True,
        )
        gsettings(
            env, "set", "io.github.leavers.dsh-adw", "default-mode", "builtin-dsh"
        )
        with launch_app(desktop, env, "mock_chat"):
            root = wait_for(desktop.application, "dsh-adw application")
            open_builtin_workspace(desktop, root)

            send_prompt(desktop, root, "hello mock")
            wait_for(
                lambda: (
                    "MOCK_REPLY(turns=1,retry=0): hello mock"
                    in joined_transcript(desktop.access, root)
                ),
                "first turn mock reply",
            )

            send_prompt(desktop, root, "second turn")
            wait_for(
                lambda: (
                    "MOCK_REPLY(turns=3,retry=0): second turn"
                    in joined_transcript(desktop.access, root)
                ),
                "multi-turn mock reply",
            )

            send_prompt(desktop, root, "please [RETRY_ONCE]")
            wait_for(
                lambda: (
                    "MOCK_REPLY(turns=5,retry=1): please [RETRY_ONCE]"
                    in joined_transcript(desktop.access, root)
                ),
                "retried mock reply",
            )
            assert mock.state.retry_count >= 1

            send_prompt(desktop, root, "[STREAM_SLOW] abort")
            wait_for(
                lambda: "SLOW_PART_1" in joined_transcript(desktop.access, root),
                "initial streaming chunk",
            )
            # Stop generating via primary stop button or Escape shortcut.
            if not desktop.do_action(root, "Stop generating"):
                desktop.key(0xFF1B)
            assert wait_for(
                mock.state.disconnected.is_set,
                "streaming cancellation disconnect on mock server",
            )
