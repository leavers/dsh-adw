"""User-interrupt exit codes, error types, and Devkit viewer watchdog."""

from __future__ import annotations

import signal
import threading
from subprocess import Popen
from types import FrameType

# Matches pytest.ExitCode.INTERRUPTED so user aborts are non-zero yet distinct
# from ordinary assertion/runtime failures (1), internal errors (3), etc.
USER_INTERRUPTED_EXIT_CODE = 2
VIEWER_CLOSED_REASON = "user interrupted: viewer window closed"
STEP_ABORT_REASON = "user interrupted: aborted from step prompt"
KEYBOARD_INTERRUPT_REASON = "user interrupted"


class UserInterruptedError(KeyboardInterrupt):
    """Base error for intentional user aborts during an E2E session."""

    def __init__(self, message: str = KEYBOARD_INTERRUPT_REASON) -> None:
        super().__init__(message)
        self.message = message


class ViewerClosedError(UserInterruptedError):
    """Raised when the user closes the `--show` Devkit viewer window."""

    def __init__(self, returncode: int | None = None) -> None:
        self.returncode = returncode
        detail = (
            f" (compositor exited with {returncode})" if returncode is not None else ""
        )
        super().__init__(f"{VIEWER_CLOSED_REASON}{detail}")


class StepAbortedError(UserInterruptedError):
    """Raised when the user aborts from the `--step` interactive prompt."""

    def __init__(self) -> None:
        super().__init__(STEP_ABORT_REASON)


def is_user_interrupted(status: int) -> bool:
    """Return True when `status` represents a user-initiated abort."""
    return status == USER_INTERRUPTED_EXIT_CODE


def format_interrupt_message(error: BaseException) -> str:
    """Format a clear stderr reason for a user-interrupt exception."""
    if isinstance(error, UserInterruptedError):
        return error.message
    text = str(error).strip()
    if text:
        return f"{KEYBOARD_INTERRUPT_REASON}: {text}"
    return KEYBOARD_INTERRUPT_REASON


_active_lock = threading.Lock()
_active_watchdog: ViewerWatchdog | None = None


def check_active_viewer() -> None:
    """Raise `ViewerClosedError` immediately if the active viewer has exited."""
    with _active_lock:
        watcher = _active_watchdog
    if watcher is not None:
        watcher.check()


class ViewerWatchdog:
    """Watch the Devkit compositor process and interrupt the main thread on exit."""

    def __init__(
        self,
        process: Popen[bytes],
        *,
        poll_interval: float = 0.1,
    ) -> None:
        self._process = process
        self._poll_interval = poll_interval
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._closed = False
        self._returncode: int | None = None
        self._triggered = False
        self._main_thread_id = threading.get_ident()
        self._previous_handler: object = None
        self._previous_watchdog: ViewerWatchdog | None = None
        self._installed_handler = False

    @property
    def closed(self) -> bool:
        """Return True once the watched viewer process has exited."""
        with self._lock:
            return self._closed

    @property
    def returncode(self) -> int | None:
        """Return the viewer process exit code once detected, else None."""
        with self._lock:
            return self._returncode

    def error(self) -> ViewerClosedError:
        """Build a `ViewerClosedError` carrying the observed exit code."""
        return ViewerClosedError(returncode=self.returncode)

    def check(self) -> None:
        """Raise `ViewerClosedError` if the viewer process is no longer running."""
        if self.closed:
            self._suppress_signal()
            raise self.error()
        rc = self._process.poll()
        if rc is not None:
            self._mark_closed(rc, triggered=True)
            raise self.error()

    def _suppress_signal(self) -> None:
        with self._lock:
            self._triggered = True

    def _mark_closed(self, returncode: int, *, triggered: bool = False) -> None:
        with self._lock:
            if not self._closed:
                self._closed = True
                self._returncode = returncode
            if triggered:
                self._triggered = True

    def _handle_signal(self, _signum: int, _frame: FrameType | None) -> None:
        # Read `_returncode` directly without acquiring `self._lock` so a signal
        # delivered while the main thread holds the lock cannot self-deadlock.
        raise ViewerClosedError(returncode=self._returncode)

    def _watch(self) -> None:
        while not self._stop.wait(self._poll_interval):
            rc = self._process.poll()
            if rc is not None:
                self._mark_closed(rc)
                self._interrupt_main()
                return

    def _interrupt_main(self) -> None:
        if not self._installed_handler:
            return
        with self._lock:
            if self._triggered or self._stop.is_set():
                return
            self._triggered = True
        try:
            signal.pthread_kill(self._main_thread_id, signal.SIGUSR1)
        except OSError:
            pass

    def start(self) -> None:
        """Install the interrupt handler and start watching the viewer process."""
        global _active_watchdog
        if threading.current_thread() is threading.main_thread():
            self._previous_handler = signal.getsignal(signal.SIGUSR1)
            signal.signal(signal.SIGUSR1, self._handle_signal)
            self._installed_handler = True
        with _active_lock:
            self._previous_watchdog = _active_watchdog
            _active_watchdog = self
        self._thread = threading.Thread(
            target=self._watch,
            name="dsh-e2e-viewer-watchdog",
            daemon=True,
        )
        self._thread.start()

    def stop(self) -> None:
        """Stop watching and restore global state before compositor teardown."""
        global _active_watchdog
        self._stop.set()
        try:
            if (
                self._thread is not None
                and self._thread is not threading.current_thread()
            ):
                self._thread.join(timeout=1.0)
        finally:
            with _active_lock:
                if _active_watchdog is self:
                    _active_watchdog = self._previous_watchdog
                self._previous_watchdog = None
            if (
                self._installed_handler
                and threading.current_thread() is threading.main_thread()
            ):
                if signal.getsignal(signal.SIGUSR1) == self._handle_signal:
                    signal.signal(signal.SIGUSR1, self._previous_handler)  # type: ignore[arg-type]
                self._installed_handler = False
