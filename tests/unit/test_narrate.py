"""Unit tests for narration overlays, step mode, and CLI validation."""

from __future__ import annotations

import io
import json
import os
import pty
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace

import common.sandbox.bwrap as bwrap_module
import common.sandbox.direct as direct_module
import common.sandbox.podman as podman_module
import pytest
from common import desktop as desktop_module
from common import dsh_runtime
from common.desktop import Desktop
from common.dsh_runtime import SESSION
from common.narration import (
    DEFAULT_HOLD,
    CliOptions,
    NarrationConfig,
    NarrationCue,
    build_overlay_script,
    clear_overlay_script,
    load_config,
    parse_hold,
    validate_cli_options,
)
from common.sandbox import RunOptions
from common.sandbox.bwrap import BwrapSandbox
from common.sandbox.direct import DirectSandbox
from common.sandbox.podman import PodmanSandbox

pytestmark = [
    pytest.mark.domain_infra,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]

ROOT = Path(__file__).resolve().parents[2]


def _desktop(config: NarrationConfig) -> Desktop:
    desktop = Desktop.__new__(Desktop)
    desktop._narration = config
    desktop._step_active = config.step
    return desktop


def test_load_config_defaults_and_environment() -> None:
    assert load_config({}) == NarrationConfig(
        narrate=False, hold=DEFAULT_HOLD, step=False
    )
    config = load_config(
        {
            "DSH_E2E_NARRATE": "1",
            "DSH_E2E_HOLD": "2.5",
            "DSH_E2E_STEP": "1",
        }
    )
    assert config == NarrationConfig(narrate=True, hold=2.5, step=True)
    assert load_config({"DSH_E2E_NARRATE": "0", "DSH_E2E_HOLD": "0"}) == (
        NarrationConfig(narrate=False, hold=0.0, step=False)
    )


@pytest.mark.parametrize("raw", ["-1", "-0.1", "nan", "inf", "-inf", "abc", "", True])
def test_parse_hold_rejects_invalid_values(raw: object) -> None:
    with pytest.raises(ValueError):
        parse_hold(raw)  # type: ignore[arg-type]


@pytest.mark.parametrize("raw, expected", [("0", 0.0), ("2.5", 2.5), (".5", 0.5)])
def test_parse_hold_accepts_non_negative_values(raw: str, expected: float) -> None:
    assert parse_hold(raw) == expected


def test_validate_cli_options() -> None:
    with pytest.raises(ValueError, match="--narrate requires --show"):
        validate_cli_options(CliOptions(False, True, False, ("gnome-shell",), True))
    with pytest.raises(ValueError, match="only supported with gnome-shell"):
        validate_cli_options(CliOptions(True, True, False, ("mutter",), True))
    with pytest.raises(ValueError, match="only supported with gnome-shell"):
        validate_cli_options(
            CliOptions(True, True, False, ("gnome-shell", "mutter"), True)
        )
    with pytest.raises(ValueError, match="requires an interactive terminal"):
        validate_cli_options(CliOptions(True, False, True, ("gnome-shell",), False))
    validate_cli_options(CliOptions(True, True, False, ("gnome-shell",), True))
    validate_cli_options(CliOptions(False, False, True, ("mutter",), True))


def test_build_overlay_script_escapes_text_and_rect() -> None:
    text = 'He said "hi" \\\n 你好 </script>'
    script = build_overlay_script(text, (10.7, 20.2, 30.9, 40.1))
    assert json.dumps(text, ensure_ascii=False) in script
    assert "const bounds = [10, 20, 30, 40];" in script
    assert "globalThis.__dshNarrate" in script
    assert "reactive: false" in script
    assert "can_focus: false" in script
    assert "Main.uiGroup.add_child" in script
    assert "const bounds = null;" in build_overlay_script("caption only")


@pytest.mark.parametrize(
    "rect",
    [
        (1, 2, 3),
        (1, 2, 3, True),
        (1, 2, 3, "4"),
        (1, 2, 3, float("nan")),
        (1, 2, 3, float("inf")),
    ],
)
def test_build_overlay_script_rejects_invalid_rect(rect: object) -> None:
    with pytest.raises(ValueError):
        build_overlay_script("bad rect", rect)  # type: ignore[arg-type]


def test_clear_overlay_script_destroys_singleton() -> None:
    script = clear_overlay_script()
    assert "globalThis.__dshNarrate" in script
    assert "caption.destroy()" in script
    assert "rect.destroy()" in script


def test_narrate_is_a_noop_without_flags(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    desktop = _desktop(NarrationConfig(narrate=False, step=False))

    def fail(*args: object, **kwargs: object) -> None:
        raise AssertionError("should not run")

    monkeypatch.setattr(desktop_module, "sleep", fail)
    desktop.eval = fail
    desktop.narrate("hidden", NarrationCue(hold=0))
    assert capsys.readouterr().err == ""


def test_narrate_shows_overlay_and_resolves_target_rect(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    desktop = _desktop(NarrationConfig(narrate=True, hold=1.5))
    scripts: list[str] = []
    sleeps: list[float] = []
    desktop.eval = lambda script: scripts.append(script) or True
    desktop.origin = lambda: (100, 200)
    desktop.get = lambda node, query, *args: (10, 20, 30, 40)
    monkeypatch.setattr(desktop_module, "sleep", sleeps.append)

    desktop.narrate("hello", NarrationCue(target=object()))
    assert len(scripts) == 1
    assert "const bounds = [110, 220, 30, 40];" in scripts[0]
    assert "hello" in scripts[0]
    assert sleeps == [1.5]

    desktop.narrate("short", NarrationCue(target=object(), hold=0.25))
    assert sleeps == [1.5, 0.25]

    desktop.narrate("instant", NarrationCue(target=object(), hold=0))
    assert sleeps == [1.5, 0.25]


def test_narrate_target_failure_degrades_to_caption_only(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    desktop = _desktop(NarrationConfig(narrate=True, hold=0))
    scripts: list[str] = []
    desktop.eval = lambda script: scripts.append(script) or True

    def broken_origin() -> tuple[int, int]:
        raise RuntimeError("window disappeared")

    desktop.origin = broken_origin
    desktop.narrate("still visible", NarrationCue(target=object()))
    assert len(scripts) == 1
    assert "const bounds = null;" in scripts[0]
    assert "still visible" in scripts[0]


def test_narrate_step_mode_reads_pty_commands(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    master, slave = pty.openpty()
    try:
        with os.fdopen(slave, "r", encoding="utf-8") as stdin:
            os.write(master, b"n\n")
            monkeypatch.setattr(sys, "stdin", stdin)
            desktop = _desktop(NarrationConfig(narrate=True, hold=1.5, step=True))
            scripts: list[str] = []
            sleeps: list[float] = []
            desktop.eval = lambda script: scripts.append(script) or True
            monkeypatch.setattr(desktop_module, "sleep", sleeps.append)

            desktop.narrate("first step", NarrationCue(expect="banner visible"))
            assert desktop._step_active is True
            assert len(scripts) == 1
            assert sleeps == []
            err = capsys.readouterr().err
            assert "[step] first step" in err
            assert "expect: banner visible" in err

            os.write(master, b"c\n")
            desktop.narrate("second step")
            assert desktop._step_active is False
            assert len(scripts) == 2
            assert sleeps == []

            desktop.narrate("after continue")
            assert sleeps == [1.5]
    finally:
        os.close(master)


def test_narrate_step_mode_aborts_on_q_and_eof(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    for stream in (io.StringIO("q\n"), io.StringIO("")):
        monkeypatch.setattr(sys, "stdin", stream)
        desktop = _desktop(NarrationConfig(narrate=False, step=True))
        with pytest.raises(KeyboardInterrupt):
            desktop.narrate("abort here")


def test_narrate_step_mode_ignores_narrate_eval_without_narrate_flag(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(sys, "stdin", io.StringIO("x\nn\n"))
    desktop = _desktop(NarrationConfig(narrate=False, step=True))
    desktop.eval = lambda script: (_ for _ in ()).throw(
        AssertionError("eval must not run")
    )
    sleeps: list[float] = []
    monkeypatch.setattr(desktop_module, "sleep", sleeps.append)
    desktop.narrate("plain step")
    assert sleeps == []


def test_narrate_step_mode_accepts_enter(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    monkeypatch.setattr(sys, "stdin", io.StringIO("\n"))
    desktop = _desktop(NarrationConfig(step=True))
    desktop.eval = lambda script: (_ for _ in ()).throw(
        AssertionError("eval must not run")
    )
    desktop.narrate("enter advances")
    assert desktop._step_active is True
    assert "[step] enter advances" in capsys.readouterr().err


def test_clear_narration_teardown(monkeypatch: pytest.MonkeyPatch) -> None:
    desktop = _desktop(NarrationConfig(narrate=True))
    scripts: list[str] = []
    desktop.eval = lambda script: scripts.append(script) or True
    desktop.clear_narration()
    assert len(scripts) == 1
    assert "globalThis.__dshNarrate" in scripts[0]

    desktop._narration = NarrationConfig(narrate=False)
    desktop.eval = lambda script: (_ for _ in ()).throw(
        AssertionError("eval must not run")
    )
    desktop.clear_narration()

    desktop._narration = NarrationConfig(narrate=True)
    desktop.eval = lambda script: (_ for _ in ()).throw(RuntimeError("shell gone"))
    desktop.clear_narration()


@pytest.mark.parametrize(
    "args, message",
    [
        (["--narrate"], "E2E: --narrate requires --show."),
        (
            ["--narrate", "--show", "--compositor=mutter"],
            "E2E: --narrate is only supported with gnome-shell.",
        ),
        (["--step", "--show"], "E2E: --step requires an interactive terminal"),
    ],
)
def test_cli_rejects_invalid_narration_modes(args: list[str], message: str) -> None:
    env = os.environ.copy()
    for key in (SESSION, "DSH_E2E_NARRATE", "DSH_E2E_HOLD", "DSH_E2E_STEP"):
        env.pop(key, None)
    result = subprocess.run(
        [sys.executable, "-m", "pytest", *args, "tests/unit/test_narrate.py"],
        cwd=ROOT,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert result.returncode != 0
    assert message in result.stderr


def test_cli_step_accepts_real_tty_without_minus_s() -> None:
    import pty

    code = """
import os, sys, pytest
from common.sandbox.bwrap import BwrapSandbox
def fake_run(self, options):
    print(
        f"after={sys.stdin.isatty()} fd0={os.isatty(0)} "
        f"interactive={options.interactive} has_s={'-s' in options.args}"
    )
    return 0
BwrapSandbox.run = fake_run
args = [
    "-q",
    "--step",
    "--sandbox=bwrap",
    "tests/e2e/session/test_runtime_loss.py",
]
raise SystemExit(pytest.main(args))
"""
    env = os.environ.copy()
    for key in (SESSION, "DSH_E2E_NARRATE", "DSH_E2E_HOLD", "DSH_E2E_STEP"):
        env.pop(key, None)
    env["PYTHONPATH"] = str(ROOT / "tests")
    master, slave = pty.openpty()
    try:
        result = subprocess.run(
            [sys.executable, "-c", code],
            cwd=ROOT,
            env=env,
            stdin=slave,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    finally:
        os.close(slave)
        os.close(master)
    assert result.returncode == 0, result.stderr + result.stdout
    assert "after=True fd0=True interactive=True has_s=True" in result.stdout


def test_conftest_forwards_narration_env_and_step_args(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    import conftest

    for key in (
        SESSION,
        "DSH_E2E_NARRATE",
        "DSH_E2E_HOLD",
        "DSH_E2E_STEP",
    ):
        monkeypatch.delenv(key, raising=False)

    class Tty:
        def isatty(self) -> bool:
            return True

    class Config:
        def __init__(self, options: dict[str, object], args: tuple[str, ...]) -> None:
            self.options = options
            self.invocation_params = SimpleNamespace(args=args)
            self.pluginmanager = SimpleNamespace(getplugin=lambda _name: None)

        def getoption(self, name: str) -> object:
            return self.options.get(name, self.options.get(name.lstrip("-"), False))

    calls: list[tuple[bool, bool, tuple[str, ...], dict[str, str], bool]] = []

    class FakeSandbox:
        def run(self, options: RunOptions) -> int:
            calls.append(
                (
                    options.prepare,
                    options.show,
                    options.args,
                    dict(options.extra_env or {}),
                    options.interactive,
                )
            )
            return 0

    monkeypatch.setattr(conftest, "get_sandbox", lambda name: FakeSandbox())
    monkeypatch.setattr(sys, "stdin", Tty())
    options = {
        "sandbox": "podman",
        "show": True,
        "e2e-prepare": False,
        "compositor": "gnome-shell",
        "narrate": True,
        "narrate-hold": None,
        "step": True,
    }
    rc = conftest.pytest_cmdline_main(
        Config(
            options,
            ("-q", "--enforce-duration", "tests/e2e/session/test_runtime_loss.py"),
        )
    )
    assert rc == 0
    assert calls == [
        (
            False,
            True,
            (
                "-q",
                "--enforce-duration",
                "tests/e2e/session/test_runtime_loss.py",
                "-s",
            ),
            {
                "DSH_E2E_NARRATE": "1",
                "DSH_E2E_HOLD": "1.5",
                "DSH_E2E_STEP": "1",
            },
            True,
        )
    ]

    calls.clear()
    options.update(step=False, **{"narrate-hold": "0.25"})
    rc = conftest.pytest_cmdline_main(Config(options, ("-q", "-s", "target.py")))
    assert rc == 0
    assert calls[0][2] == ("-q", "-s", "target.py")
    assert calls[0][3] == {"DSH_E2E_NARRATE": "1", "DSH_E2E_HOLD": "0.25"}
    assert calls[0][4] is False


def test_podman_test_adds_interactive_stdin_and_extra_env(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    sandbox = PodmanSandbox.__new__(PodmanSandbox)
    sandbox.image = "localhost/test:tag"
    sandbox.cache = tmp_path
    sandbox.runtime = tmp_path / "runtime"
    sandbox.mounts = []
    sandbox.node = "node"
    sandbox.dsh = "dsh"
    monkeypatch.setattr(sandbox, "image_exists", lambda: True)
    monkeypatch.setattr(podman_module.dsh_runtime, "runtime_ready", lambda *a: True)
    monkeypatch.setattr(podman_module, "mkdtemp", lambda **kwargs: str(tmp_path))
    monkeypatch.setattr(podman_module.dsh_runtime, "finish_logs", lambda *a: None)
    calls: list[tuple[list[str], tuple[str, ...]]] = []

    def fake_container(state: Path, options: list[str], *command: str) -> int:
        calls.append((options, command))
        return 0

    monkeypatch.setattr(sandbox, "container", fake_container)
    assert (
        sandbox.test(
            tmp_path,
            RunOptions(
                args=("-q",),
                extra_env={"DSH_E2E_NARRATE": "1"},
                interactive=True,
            ),
        )
        == 0
    )
    options, command = calls[0]
    assert command == ("test", "-q")
    assert "-i" in options
    assert any(
        options[index] == "-e" and options[index + 1] == "DSH_E2E_NARRATE=1"
        for index in range(len(options) - 1)
    )

    calls.clear()
    sandbox.test(tmp_path, RunOptions(args=("-q",)))
    assert "-i" not in calls[0][0]


def test_bwrap_and_direct_forward_extra_env(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    monkeypatch.setattr(dsh_runtime, "reclaim", lambda *a: None)
    monkeypatch.setattr(dsh_runtime, "runtime_versions", lambda: ("node", "dsh"))
    monkeypatch.setattr(dsh_runtime, "host_zig_env", lambda cache: {})
    monkeypatch.setattr(dsh_runtime, "runtime_ready", lambda *a: False)
    monkeypatch.setattr(bwrap_module, "gettempdir", lambda: str(tmp_path))
    monkeypatch.setenv("GITHUB_ACTIONS", "true")
    monkeypatch.setenv("GITHUB_JOB", "unit")
    bwrap = BwrapSandbox.__new__(BwrapSandbox)
    bwrap.cache = tmp_path
    seen: dict[str, object] = {}

    def fake_test(
        runtime: Path | None, env: dict[str, str], args: tuple[str, ...]
    ) -> int:
        seen.update(env)
        seen["args"] = args
        return 0

    monkeypatch.setattr(bwrap, "_test", fake_test)
    assert (
        bwrap.run(
            RunOptions(args=("-q",), extra_env={"DSH_E2E_STEP": "1"}, interactive=True)
        )
        == 0
    )
    assert seen["DSH_E2E_STEP"] == "1"
    assert "GITHUB_ACTIONS" not in seen
    assert "GITHUB_JOB" not in seen
    assert seen["args"] == ("-q",)

    monkeypatch.delenv("DSH_ADW_TARGET", raising=False)
    monkeypatch.delenv("DSH_ADW_E2E_CACHE", raising=False)
    monkeypatch.setattr(dsh_runtime, "host_cache_dir", lambda: tmp_path)
    monkeypatch.setattr(direct_module, "gettempdir", lambda: str(tmp_path))
    monkeypatch.setattr(direct_module, "mkdtemp", lambda **kwargs: str(tmp_path))
    monkeypatch.setattr(direct_module, "_find_runtime", lambda *a: None)
    monkeypatch.setattr(dsh_runtime, "finish_logs", lambda *a: None)
    captured_env: dict[str, str] = {}

    def fake_run(
        cmd: list[str], *, cwd: Path, env: dict[str, str], check: bool
    ) -> SimpleNamespace:
        captured_env.update(env)
        return SimpleNamespace(returncode=0)

    monkeypatch.setattr(direct_module.subprocess, "run", fake_run)
    direct = DirectSandbox.__new__(DirectSandbox)
    assert (
        direct.run(
            RunOptions(
                args=("-q",),
                extra_env={"DSH_E2E_NARRATE": "1"},
                interactive=True,
            )
        )
        == 0
    )
    assert captured_env["DSH_E2E_NARRATE"] == "1"
    assert "GITHUB_ACTIONS" not in captured_env
    assert "GITHUB_JOB" not in captured_env
