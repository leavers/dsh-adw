"""Pure-stdlib CI guards shared by pytest and unittest runners."""

from __future__ import annotations

import math
import os
from collections.abc import Callable, Mapping
from typing import TypeVar

DEFAULT_DURATION_LIMIT = 60.0
SKIP_ATTR = "__dsh_skip_in_ci__"
DURATION_ATTR = "__dsh_duration_limit__"

F = TypeVar("F")


def is_github_ci(environ: Mapping[str, str] = os.environ) -> bool:
    """Return True only when running under GitHub Actions."""
    return environ.get("GITHUB_ACTIONS") == "true"


def current_ci_job(environ: Mapping[str, str] = os.environ) -> str | None:
    """Return the trimmed GitHub Actions job id, or None outside CI."""
    raw = environ.get("GITHUB_JOB")
    if raw is None:
        return None
    return raw.strip() or None


def skip_reason_for(
    jobs: tuple[str, ...],
    reason: str,
    environ: Mapping[str, str] = os.environ,
) -> str | None:
    """Return the skip message when `jobs` matches the current GitHub CI job."""
    if not is_github_ci(environ):
        return None
    if not jobs:
        return reason or "skipped in GitHub CI"
    job = current_ci_job(environ)
    if job in jobs:
        return reason or f"skipped in GitHub CI job {job}"
    return None


def interactive_demo_enabled(environ: Mapping[str, str] = os.environ) -> bool:
    """Return True when narration or step mode is enabled."""
    return environ.get("DSH_E2E_NARRATE") == "1" or environ.get("DSH_E2E_STEP") == "1"


def should_enforce_duration(
    environ: Mapping[str, str] = os.environ,
    *,
    cli_enforce: bool = False,
    interactive_demo: bool = False,
) -> bool:
    """Decide whether exceeding the duration limit fails a test."""
    if interactive_demo or interactive_demo_enabled(environ):
        return False
    return (
        cli_enforce
        or is_github_ci(environ)
        or environ.get("DSH_E2E_ENFORCE_DURATION") == "1"
    )


def duration_failure_message(elapsed: float, limit: float) -> str:
    """Build the only failure text shown for an overlong test."""
    return (
        f"Test exceeded the {limit:.1f}s CI duration limit (took {elapsed:.1f}s). "
        "Please optimize this test to reduce its runtime."
    )


def _validate_jobs(jobs: tuple[object, ...]) -> tuple[str, ...]:
    """Validate and normalize the job names passed to `@skip_in_ci`."""
    normalized: list[str] = []
    for job in jobs:
        if not isinstance(job, str) or not job.strip():
            raise ValueError("@skip_in_ci jobs must be non-empty strings.")
        normalized.append(job.strip())
    return tuple(normalized)


def skip_in_ci(*jobs: str, reason: str = "") -> Callable[[F], F]:
    """Skip a test or test class in GitHub CI, optionally only for given jobs."""
    normalized = _validate_jobs(jobs)
    if not isinstance(reason, str):
        raise ValueError("@skip_in_ci reason must be a string.")

    def decorate(target: F) -> F:
        """Attach one skip rule to `target` without dropping stacked rules."""
        existing = getattr(target, "__dict__", {}).get(SKIP_ATTR, ())
        setattr(target, SKIP_ATTR, (*existing, (normalized, reason)))
        return target

    return decorate


def duration_limit(seconds: float) -> Callable[[F], F]:
    """Override the default duration limit for one test or test class."""
    if (
        isinstance(seconds, bool)
        or not isinstance(seconds, (int, float))
        or not math.isfinite(seconds)
        or seconds <= 0
    ):
        raise ValueError("Duration limit must be a positive finite number.")
    limit = float(seconds)

    def decorate(target: F) -> F:
        """Attach the duration limit to `target`."""
        setattr(target, DURATION_ATTR, limit)
        return target

    return decorate


def skip_entries_for(function: object | None, cls: type | None = None) -> list:
    """Collect stacked skip rules: function first, then class MRO."""
    entries: list = []
    if function is not None:
        entries.extend(getattr(function, "__dict__", {}).get(SKIP_ATTR, ()))
    if cls is not None:
        for base in cls.__mro__:
            entries.extend(base.__dict__.get(SKIP_ATTR, ()))
    return entries


def resolve_skip_reason(
    function: object | None,
    cls: type | None = None,
    environ: Mapping[str, str] = os.environ,
) -> str | None:
    """Return the first matching skip reason for a test target."""
    for jobs, reason in skip_entries_for(function, cls):
        hit = skip_reason_for(jobs, reason, environ)
        if hit is not None:
            return hit
    return None


def resolve_duration_limit(
    function: object | None, cls: type | None = None
) -> float | None:
    """Return an explicit duration limit: function first, then class MRO."""
    if function is not None:
        value = getattr(function, DURATION_ATTR, None)
        if value is not None:
            return float(value)
    if cls is not None:
        for base in cls.__mro__:
            value = base.__dict__.get(DURATION_ATTR)
            if value is not None:
                return float(value)
    return None
