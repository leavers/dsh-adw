"""Pure-stdlib CI guards shared by pytest and unittest runners."""

from __future__ import annotations

import math
import os
from collections.abc import Callable, Mapping, Sequence
from typing import TypeVar

DEFAULT_DURATION_LIMIT = 60.0
CI_CONFIG_ATTR = "__dsh_ci_config__"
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


def _normalize_jobs(jobs: Sequence[str] | None, label: str) -> tuple[str, ...]:
    """Validate and normalize a non-empty sequence of GITHUB_JOB ids."""
    if jobs is None:
        return ()
    if isinstance(jobs, (str, bytes)) or not isinstance(jobs, Sequence) or not jobs:
        raise ValueError(f"ci_config {label} must be a non-empty sequence of strings.")
    normalized: list[str] = []
    for job in jobs:
        if not isinstance(job, str) or not job.strip():
            raise ValueError(f"ci_config {label} entries must be non-empty strings.")
        normalized.append(job.strip())
    return tuple(normalized)


def _entry_skip_reason(
    entry: tuple[tuple[str, ...], tuple[str, ...], str],
    environ: Mapping[str, str],
) -> str | None:
    """Return the skip message when a single ci_config rule matches this GHA job."""
    includes, excludes, reason = entry
    job = current_ci_job(environ)
    if excludes and job is not None and job in excludes:
        return reason or f"excluded in GitHub CI job {job}"
    if includes and (job is None or job not in includes):
        return reason or f"runs only in GitHub CI jobs: {', '.join(includes)}"
    return None


def ci_config(
    *,
    includes: Sequence[str] | None = None,
    excludes: Sequence[str] | None = None,
    reason: str = "",
) -> Callable[[F], F]:
    """Filter execution by `GITHUB_JOB` in GitHub Actions only (never skips locally)."""
    inc = _normalize_jobs(includes, "includes")
    exc = _normalize_jobs(excludes, "excludes")
    if not isinstance(reason, str):
        raise ValueError("ci_config reason must be a string.")

    def decorate(target: F) -> F:
        """Attach one ci_config rule to `target` without dropping stacked rules."""
        existing = getattr(target, "__dict__", {}).get(CI_CONFIG_ATTR, ())
        setattr(target, CI_CONFIG_ATTR, (*existing, (inc, exc, reason)))
        return target

    return decorate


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


def _entries_for(function: object | None, cls: type | None) -> list:
    """Collect stacked ci_config rules: function first, then class MRO."""
    entries: list = []
    if function is not None:
        entries.extend(getattr(function, "__dict__", {}).get(CI_CONFIG_ATTR, ()))
    if cls is not None:
        for base in cls.__mro__:
            entries.extend(base.__dict__.get(CI_CONFIG_ATTR, ()))
    return entries


def resolve_skip_reason(
    function: object | None,
    cls: type | None = None,
    environ: Mapping[str, str] = os.environ,
) -> str | None:
    """Return the first matching `ci_config` skip reason in GitHub CI only."""
    if not is_github_ci(environ):
        return None
    entries = _entries_for(function, cls)
    job = current_ci_job(environ)
    for _, excludes, reason in entries:
        if excludes and job is not None and job in excludes:
            return reason or f"excluded in GitHub CI job {job}"
    for entry in entries:
        hit = _entry_skip_reason(entry, environ)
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
