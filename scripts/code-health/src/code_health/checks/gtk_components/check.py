"""GTK/GObject component architecture and Blueprint check."""

from __future__ import annotations

from code_health.checks.gtk_components.report import (
    build_coverage,
    create_state,
)
from code_health.checks.gtk_components.scan import scan
from code_health.core.context import ScanContext
from code_health.core.models import CheckResult


def invoke(context: ScanContext) -> CheckResult:
    """Inspect GTK/GObject components and Blueprint templates."""
    state = create_state()
    scan(context, context.config.gtk_components, state)
    return CheckResult(
        candidates=state.candidates,
        blockers=state.blockers,
        notes=state.notes,
        coverage=build_coverage(state),
    )
