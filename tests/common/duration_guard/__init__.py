"""Pure-stdlib call-phase duration guards shared by pytest and unittest runners."""

from __future__ import annotations

import math
import os
from collections.abc import Callable, Mapping
from typing import TypeVar

DEFAULT_DURATION_LIMIT = 60.0
DURATION_ATTR = "__dsh_duration_limit__"

F = TypeVar("F")


def interactive_demo_enabled(environ: Mapping[str, str] = os.environ) -> bool:
    """Return True when narration or step mode is enabled."""
    return environ.get("DSH_E2E_NARRATE") == "1" or environ.get("DSH_E2E_STEP") == "1"


def should_enforce_duration(
    environ: Mapping[str, str] = os.environ,
    *,
    cli_enforce: bool = False,
    interactive_demo: bool = False,
) -> bool:
    """Fail overlong tests only when `--enforce-duration` is passed explicitly."""
    if interactive_demo or interactive_demo_enabled(environ):
        return False
    return cli_enforce


def duration_failure_message(elapsed: float, limit: float) -> str:
    """Build the only failure text shown for an overlong test."""
    return (
        f"Test exceeded the {limit:.1f}s duration limit (took {elapsed:.1f}s). "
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
