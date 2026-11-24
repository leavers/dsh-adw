"""GTK widget construction check."""

from __future__ import annotations

from code_health.checks.gtk_widget_construction.report import (
    build_coverage,
    create_state,
)
from code_health.checks.gtk_widget_construction.scan import scan
from code_health.core.context import ScanContext
from code_health.core.models import CheckResult


def invoke(context: ScanContext) -> CheckResult:
    """Inspect GTK widget construction with the configured parameters."""
    state = create_state()
    scan(context, context.config.gtk_widget_construction, state)
    return CheckResult(
        candidates=state.candidates,
        blockers=state.blockers,
        notes=state.notes,
        coverage=build_coverage(state),
    )
