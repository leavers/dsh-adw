"""Unit tests for user-interrupt handling, viewer watchdog, and log cleanup."""

from __future__ import annotations

import io
import signal
import subprocess
import sys
import threading
import time
from contextlib import ExitStack
from pathlib import Path

import common.sandbox.bwrap as bwrap_module
import common.sandbox.direct as direct_module
import common.sandbox.podman as podman_module
import pytest
from common import desktop as desktop_module
from common import dsh_runtime
from common.compositors.base import StartedCompositor
from common.compositors.gnome_shell import GnomeShellCompositor
from common.desktop import Desktop, launch_app
from common.narration import NarrationConfig
from common.sandbox import RunOptions
from common.sandbox.bwrap import BwrapSandbox
from common.sandbox.direct import DirectSandbox
from common.sandbox.podman import PodmanSandbox
from common.services.dbus import wait_for
from common.services.user_interrupt import (
    STEP_ABORT_REASON,
    USER_INTERRUPTED_EXIT_CODE,
    VIEWER_CLOSED_REASON,
    StepAbortedError,
    UserInterruptedError,
    ViewerClosedError,
    ViewerWatchdog,
    check_active_viewer,
    format_interrupt_message,
    is_user_interrupted,
)

pytestmark = [
    pytest.mark.domain_infra,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]


def test_exit_code_and_reason_formatting() -> None:
    assert USER_INTERRUPTED_EXIT_CODE == int(pytest.ExitCode.INTERRUPTED) == 2
    assert is_user_interrupted(USER_INTERRUPTED_EXIT_CODE) is True
    assert is_user_interrupted(0) is False
    assert is_user_interrupted(1) is False

    err = ViewerClosedError(returncode=0)
    assert isinstance(err, UserInterruptedError)
    assert isinstance(err, KeyboardInterrupt)
    assert format_interrupt_message(err) == (
        f"{VIEWER_CLOSED_REASON} (compositor exited with 0)"
    )

    step_err = StepAbortedError()
    assert isinstance(step_err, UserInterruptedError)
    assert format_interrupt_message(step_err) == STEP_ABORT_REASON

    assert format_interrupt_message(KeyboardInterrupt()) == "user interrupted"
    assert format_interrupt_message(KeyboardInterrupt("ctrl-c")) == (
        "user interrupted: ctrl-c"
    )


def test_finish_logs_removes_directory_on_user_interrupt(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    ok_logs = tmp_path / "logs.1.ok"
    ok_logs.mkdir()
    (ok_logs / "gnome-shell.log").write_text("ok")
    dsh_runtime.finish_logs(ok_logs, 0)
    assert not ok_logs.exists()
    assert capsys.readouterr().err == ""

    interrupted_logs = tmp_path / "logs.2.int"
    interrupted_logs.mkdir()
    (interrupted_logs / "gnome-shell.log").write_text("closed")
    dsh_runtime.finish_logs(interrupted_logs, USER_INTERRUPTED_EXIT_CODE)
    assert not interrupted_logs.exists()
    assert "E2E diagnostics" not in capsys.readouterr().err

    failed_logs = tmp_path / "logs.3.fail"
    failed_logs.mkdir()
    (failed_logs / "gnome-shell.log").write_text("boom")
    dsh_runtime.finish_logs(failed_logs, 1)
    assert failed_logs.exists()
    assert f"E2E diagnostics: {failed_logs}" in capsys.readouterr().err


def test_watchdog_interrupts_wait_for_and_sleep_promptly() -> None:
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    previous = signal.getsignal(signal.SIGUSR1)
    watcher = ViewerWatchdog(proc, poll_interval=0.05)
    watcher.start()
    try:
        started = time.monotonic()
        proc.terminate()
        with pytest.raises(ViewerClosedError) as exc_info:
            wait_for(lambda: False, "never ready", timeout=25)
        elapsed = time.monotonic() - started
        assert elapsed < 3.0
        assert watcher.closed is True
        assert VIEWER_CLOSED_REASON in exc_info.value.message
    finally:
        watcher.stop()
        if proc.poll() is None:
            proc.kill()
            proc.wait()
    assert signal.getsignal(signal.SIGUSR1) == previous
    check_active_viewer()


def test_watchdog_stops_cleanly_before_process_exit() -> None:
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    watcher = ViewerWatchdog(proc, poll_interval=0.05)
    watcher.start()
    watcher.stop()
    proc.terminate()
    proc.wait(timeout=3)
    assert watcher.closed is False


def test_watchdog_check_suppresses_followup_signal() -> None:
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    watcher = ViewerWatchdog(proc, poll_interval=0.05)
    watcher.start()
    try:
        with pytest.raises(ViewerClosedError):
            proc.terminate()
            proc.wait(timeout=3)
            watcher.check()
        # Allow a full poll cycle to verify no duplicate SIGUSR1 fires in teardown.
        time.sleep(0.15)
        assert watcher.closed is True
        assert watcher._triggered is True
    finally:
        watcher.stop()


def test_watchdog_non_main_thread_does_not_kill_process() -> None:
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    errors: list[BaseException] = []

    def worker() -> None:
        watcher = ViewerWatchdog(proc, poll_interval=0.02)
        watcher.start()
        try:
            proc.terminate()
            proc.wait(timeout=3)
            time.sleep(0.08)
            with pytest.raises(ViewerClosedError):
                watcher.check()
        except BaseException as exc:  # pragma: no cover - surfaced by assertion below
            errors.append(exc)
        finally:
            watcher.stop()

    thread = threading.Thread(target=worker)
    thread.start()
    thread.join(timeout=5)
    assert not thread.is_alive()
    assert errors == []


def test_watchdog_nested_restore_order() -> None:
    proc_a = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    proc_b = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    previous = signal.getsignal(signal.SIGUSR1)
    watcher_a = ViewerWatchdog(proc_a, poll_interval=0.2)
    watcher_b = ViewerWatchdog(proc_b, poll_interval=0.2)
    watcher_a.start()
    try:
        watcher_b.start()
        try:
            pass
        finally:
            watcher_b.stop()
        # Outer watcher remains active after inner LIFO stop.
        with pytest.raises(ViewerClosedError):
            proc_a.terminate()
            proc_a.wait(timeout=3)
            check_active_viewer()
    finally:
        watcher_a.stop()
        for proc in (proc_a, proc_b):
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    assert signal.getsignal(signal.SIGUSR1) == previous


def test_watchdog_signal_handler_does_not_deadlock_when_lock_held() -> None:
    proc = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(10)"])
    watcher = ViewerWatchdog(proc, poll_interval=0.2)
    try:
        with watcher._lock:
            with pytest.raises(ViewerClosedError):
                watcher._handle_signal(signal.SIGUSR1, None)
    finally:
        proc.terminate()
        proc.wait(timeout=3)


def test_gnome_shell_compositor_marks_viewer_flag(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    recorded: list[tuple[str, list[str], dict[str, str]]] = []

    def fake_spawn(
        stack: ExitStack, name: str, args: list[str], env: dict[str, str]
    ) -> tuple[object, object]:
        recorded.append((name, args, env))
        return object(), object()

    monkeypatch.setattr(
        "common.compositors.gnome_shell.spawn",
        fake_spawn,
    )
    comp = GnomeShellCompositor()
    with ExitStack() as stack:
        headless = comp.start(stack, {"E2E_PARENT_WAYLAND": "/tmp/wl"}, show=False)
        viewer = comp.start(stack, {"E2E_PARENT_WAYLAND": "/tmp/wl"}, show=True)
        fallback = comp.start(stack, {}, show=True)

    assert headless.viewer is False
    assert viewer.viewer is True
    assert fallback.viewer is False
    assert "--headless" in recorded[0][1]
    assert "--devkit" in recorded[1][1]
    assert "--headless" in recorded[2][1]


def test_step_abort_raises_step_aborted_error(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    desktop = Desktop.__new__(Desktop)
    desktop._narration = NarrationConfig(narrate=False, step=True)
    desktop._step_active = True
    for stream in (io.StringIO("q\n"), io.StringIO("")):
        monkeypatch.setattr(sys, "stdin", stream)
        with pytest.raises(StepAbortedError, match=STEP_ABORT_REASON):
            desktop.narrate("step check")


def test_launch_app_propagates_viewer_closed_without_dead_atspi_calls(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    desktop = Desktop.__new__(Desktop)
    desktop._narration = NarrationConfig()
    desktop._step_active = False

    class FakeWatcher:
        closed = True

        def check(self) -> None:
            raise ViewerClosedError(returncode=1)

        def error(self) -> ViewerClosedError:
            return ViewerClosedError(returncode=1)

    desktop._viewer_watchdog = FakeWatcher()  # type: ignore[assignment]
    desktop.application = lambda: (_ for _ in ()).throw(
        AssertionError("application() must not be called after viewer closed")
    )

    class FakeTarget:
        def command(self, *args: str, env: dict[str, str]) -> list[str]:
            return [sys.executable, "-c", "pass"]

        def stop_instance(self, process: object, env: dict[str, str]) -> None:
            pass

    monkeypatch.setattr(desktop_module.AppTarget, "current", lambda: FakeTarget())
    monkeypatch.setenv("E2E_LOGS", str(tmp_path))

    with pytest.raises(ViewerClosedError, match=VIEWER_CLOSED_REASON):
        with launch_app(desktop, {"PATH": ""}, "fake-app"):
            pass


def test_clear_narration_skips_eval_when_viewer_closed() -> None:
    desktop = Desktop.__new__(Desktop)
    desktop._narration = NarrationConfig(narrate=True)
    desktop._viewer_watchdog = type("W", (), {"closed": True})()  # type: ignore[assignment]
    desktop.eval = lambda _script: (_ for _ in ()).throw(
        AssertionError("eval must not be called after viewer closed")
    )
    desktop.clear_narration()


def test_sandboxes_clean_logs_on_outer_keyboard_interrupt(
    monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    statuses: list[int] = []
    monkeypatch.setattr(
        dsh_runtime, "finish_logs", lambda _logs, status: statuses.append(status)
    )

    # PodmanSandbox
    podman = PodmanSandbox.__new__(PodmanSandbox)
    podman.image = "localhost/test:tag"
    podman.cache = tmp_path
    podman.runtime = tmp_path / "runtime"
    podman.mounts = []
    podman.node = "node"
    podman.dsh = "dsh"
    monkeypatch.setattr(podman, "image_exists", lambda: True)
    monkeypatch.setattr(podman_module.dsh_runtime, "runtime_ready", lambda *a: True)

    def raise_interrupt(*_a: object, **_kw: object) -> int:
        raise KeyboardInterrupt

    monkeypatch.setattr(podman, "container", raise_interrupt)
    with pytest.raises(KeyboardInterrupt):
        podman.test(tmp_path, RunOptions(args=("-q",)))
    assert statuses[-1] == USER_INTERRUPTED_EXIT_CODE

    # BwrapSandbox
    bwrap = BwrapSandbox.__new__(BwrapSandbox)
    bwrap.cache = tmp_path
    monkeypatch.setattr(bwrap_module.shutil, "which", lambda _name: "/usr/bin/bwrap")

    class FakePopen:
        def __init__(self, *_a: object, **_kw: object) -> None:
            pass

        def __enter__(self) -> FakePopen:
            return self

        def __exit__(self, *_a: object) -> None:
            pass

        def wait(self) -> int:
            raise KeyboardInterrupt

        def poll(self) -> int:
            return 0

        def kill(self) -> None:
            pass

    monkeypatch.setattr(bwrap_module.subprocess, "Popen", FakePopen)
    with pytest.raises(KeyboardInterrupt):
        bwrap._test(None, {"HOME": str(tmp_path)}, ("-q",))
    assert statuses[-1] == USER_INTERRUPTED_EXIT_CODE

    # DirectSandbox
    monkeypatch.setattr(dsh_runtime, "host_cache_dir", lambda: tmp_path)
    monkeypatch.setattr(dsh_runtime, "reclaim", lambda *a: None)
    monkeypatch.setattr(dsh_runtime, "runtime_versions", lambda: ("node", "dsh"))
    monkeypatch.setattr(dsh_runtime, "host_zig_env", lambda _c: {})
    monkeypatch.setattr(direct_module, "gettempdir", lambda: str(tmp_path))
    monkeypatch.setattr(direct_module, "_find_runtime", lambda *a: None)
    monkeypatch.setattr(direct_module.subprocess, "run", raise_interrupt)
    direct = DirectSandbox.__new__(DirectSandbox)
    with pytest.raises(KeyboardInterrupt):
        direct.run(RunOptions(args=("-q",)))
    assert statuses[-1] == USER_INTERRUPTED_EXIT_CODE


def test_started_compositor_viewer_defaults_false() -> None:
    started = StartedCompositor(process=None, log_tail=lambda: "")  # type: ignore[arg-type]
    assert started.viewer is False
