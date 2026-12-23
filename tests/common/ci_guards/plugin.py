"""Standalone pytest plugin for CI skips and the 60s call-phase guard."""

from __future__ import annotations

import warnings

import pytest

from . import (
    DEFAULT_DURATION_LIMIT,
    duration_failure_message,
    resolve_duration_limit,
    resolve_skip_reason,
    should_enforce_duration,
)


def pytest_addoption(parser: pytest.Parser) -> None:
    """Register `--enforce-duration` once, even if loaded alongside conftest."""
    try:
        parser.getgroup("dsh-adw wayland").addoption(
            "--enforce-duration",
            action="store_true",
            default=False,
            help="fail pytest tests that exceed the CI duration limit locally",
        )
    except ValueError:
        pass


def _test_targets(item: pytest.Item) -> tuple[object | None, type | None]:
    """Return the callable and class carrying decorators for a pytest item."""
    function = getattr(item, "obj", None) or getattr(item, "function", None)
    cls = getattr(item, "cls", None)
    if cls is None and function is not None and hasattr(function, "__self__"):
        cls = type(function.__self__)
    return function, cls


def pytest_runtest_setup(item: pytest.Item) -> None:
    """Skip a test when any of its `@skip_in_ci` rules matches this job."""
    function, cls = _test_targets(item)
    reason = resolve_skip_reason(function, cls)
    if reason is not None:
        pytest.skip(reason)


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item: pytest.Item, call: pytest.CallInfo) -> None:
    """Fail (or warn locally) when the `call` phase exceeds its duration limit."""
    outcome = yield
    report = outcome.get_result()
    if report.when != "call" or report.outcome != "passed":
        return
    function, cls = _test_targets(item)
    limit = resolve_duration_limit(function, cls) or DEFAULT_DURATION_LIMIT
    if report.duration <= limit:
        return
    message = duration_failure_message(report.duration, limit)
    cli_enforce = bool(getattr(item.config.option, "enforce_duration", False))
    if should_enforce_duration(cli_enforce=cli_enforce):
        report.outcome = "failed"
        report.longrepr = message
    else:
        warnings.warn(message, RuntimeWarning, stacklevel=2)
