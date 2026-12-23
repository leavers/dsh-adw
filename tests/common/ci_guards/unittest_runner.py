"""Discovery runner for unittest suites with CI skips and duration guards."""

from __future__ import annotations

import argparse
import sys
import time
import unittest
from collections.abc import Sequence

from . import (
    DEFAULT_DURATION_LIMIT,
    duration_failure_message,
    resolve_duration_limit,
    resolve_skip_reason,
    should_enforce_duration,
)


def _targets(test: unittest.TestCase) -> tuple[object | None, type]:
    """Return the test method and class used for decorator lookup."""
    cls = type(test)
    method = getattr(cls, test._testMethodName, None)
    return method, cls


class GuardedTestResult(unittest.TextTestResult):
    """Record per-test call time and enforce the CI duration limit."""

    def __init__(self, *args: object, enforce_duration_cli: bool = False) -> None:
        super().__init__(*args)
        self.enforce_duration_cli = enforce_duration_cli
        self._times: dict[unittest.TestCase, float] = {}
        self._baseline: dict[unittest.TestCase, tuple[int, int, int, int]] = {}

    def startTest(self, test: unittest.TestCase) -> None:
        """Start timing one test method."""
        super().startTest(test)
        self._times[test] = time.monotonic()
        self._baseline[test] = (
            len(self.failures),
            len(self.errors),
            len(self.skipped),
            len(self.expectedFailures),
        )

    def stopTest(self, test: unittest.TestCase) -> None:
        """Check duration only when the test finished without failure or skip."""
        elapsed = time.monotonic() - self._times.pop(test, time.monotonic())
        baseline = self._baseline.pop(test, (0, 0, 0, 0))
        unchanged = baseline == (
            len(self.failures),
            len(self.errors),
            len(self.skipped),
            len(self.expectedFailures),
        )
        if unchanged:
            method, cls = _targets(test)
            limit = resolve_duration_limit(method, cls) or DEFAULT_DURATION_LIMIT
            if elapsed > limit:
                message = duration_failure_message(elapsed, limit)
                if should_enforce_duration(cli_enforce=self.enforce_duration_cli):
                    error = (AssertionError, AssertionError(message), None)
                    self.addFailure(test, error)
                else:
                    self.stream.writeln(f"WARNING: {message}")
        super().stopTest(test)


class GuardedTextTestRunner(unittest.TextTestRunner):
    """TextTestRunner that enables the guarded result class."""

    resultclass = GuardedTestResult

    def __init__(
        self, *args: object, enforce_duration: bool = False, **kwargs: object
    ) -> None:
        super().__init__(*args, **kwargs)
        self.enforce_duration = enforce_duration

    def _makeResult(self) -> GuardedTestResult:
        """Create a result carrying the CLI enforcement flag."""
        result = GuardedTestResult(
            self.stream,
            self.descriptions,
            self.verbosity,
            enforce_duration_cli=self.enforce_duration,
        )
        return result


def _run_guarded_testcase(test: unittest.TestCase, result: object) -> object:
    """Run one test, or record a skip when its CI rule matches."""
    method, cls = _targets(test)
    reason = resolve_skip_reason(method, cls)
    if reason is None:
        return _ORIGINAL_RUN(test, result)
    if result is None:
        result = test.defaultTestResult()
    result.startTest(test)
    result.addSkip(test, reason)
    result.stopTest(test)
    return result


_ORIGINAL_RUN = unittest.TestCase.run


def main(argv: Sequence[str] | None = None) -> int:
    """Parse `discover` arguments, run guarded tests, and return the exit code."""
    parser = argparse.ArgumentParser(prog="unittest_runner")
    parser.add_argument("command", choices=("discover",))
    parser.add_argument("-s", "--start-directory", default=".")
    parser.add_argument("-p", "--pattern", default="test*.py")
    parser.add_argument("-t", "--top-level-directory", default=None)
    parser.add_argument("-v", "--verbose", action="count", default=1)
    parser.add_argument("--enforce-duration", action="store_true")
    options = parser.parse_args(argv)

    suite = unittest.TestLoader().discover(
        options.start_directory,
        pattern=options.pattern,
        top_level_dir=options.top_level_directory,
    )
    runner = GuardedTextTestRunner(
        verbosity=options.verbose, enforce_duration=options.enforce_duration
    )
    global _ORIGINAL_RUN
    _ORIGINAL_RUN = unittest.TestCase.run
    unittest.TestCase.run = _run_guarded_testcase  # type: ignore[method-assign]
    try:
        result = runner.run(suite)
    finally:
        unittest.TestCase.run = _ORIGINAL_RUN  # type: ignore[method-assign]
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
