"""Finding collection and coverage for GTK widget construction."""

from __future__ import annotations

from dataclasses import dataclass, field

from code_health.analysis.metrics import Unit
from code_health.checks.gtk_widget_construction.types import Finding
from code_health.core.config import GtkWidgetConstructionLimits
from code_health.core.models import Blocker, Candidate, Coverage

CATEGORY = "gtk-widget-construction"


@dataclass(slots=True)
class Occurrence:
    """One inspected finding together with the file's parsed units."""

    path: str
    finding: Finding
    units: list[Unit]


@dataclass(slots=True)
class ScanState:
    """Accumulated findings and parse coverage for one scan."""

    candidates: list[Candidate] = field(default_factory=list)
    blockers: list[Blocker] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    covered: dict[str, dict[str, int]] = field(default_factory=dict)
    missing: list[str] = field(default_factory=list)


def create_state() -> ScanState:
    """Create an empty scan state."""
    return ScanState()


def mark_covered(state: ScanState, language: str) -> None:
    """Record that a file in the target language was inspected."""
    bucket = state.covered.setdefault(language, {"files": 0, "missing": 0})
    bucket["files"] += 1


def mark_missing(state: ScanState, language: str, path: str) -> None:
    """Record a file that could not be read or parsed."""
    bucket = state.covered.setdefault(language, {"files": 0, "missing": 0})
    bucket["missing"] += 1
    state.missing.append(path)


def containing_unit(units: list[Unit], line: int) -> Unit | None:
    """Return the smallest unit containing a 1-based line."""
    matches = [unit for unit in units if unit.start_line <= line <= unit.end_line]
    return min(matches, key=lambda unit: unit.end_line - unit.start_line, default=None)


def finding_detail(
    config: GtkWidgetConstructionLimits,
    path: str,
    finding: Finding,
    unit: str,
) -> str:
    """Build the reviewer-facing detail for one finding."""
    detail = (
        f"{unit}: {CATEGORY}: {finding.name} at {path}:{finding.line}; "
        f"canonical: {config.canonical}"
    )
    if config.refactor:
        detail += f"; refactor: {config.refactor}"
    return detail


def record_finding(
    state: ScanState,
    config: GtkWidgetConstructionLimits,
    occurrence: Occurrence,
) -> None:
    """Record a finding that matches the configured forbidden calls."""
    finding = occurrence.finding
    if finding.name not in config.forbid:
        return
    path = occurrence.path
    unit = containing_unit(occurrence.units, finding.line)
    unit_name = unit.name if unit is not None else "<top-level>"
    detail = finding_detail(config, path, finding, unit_name)
    identifier = f"{CATEGORY}|{path}|{finding.name}|{finding.line}"
    if config.severity == "warning":
        state.candidates.append(
            Candidate(
                id=identifier,
                category=CATEGORY,
                path=path,
                value=1,
                limit=0,
                state="existing",
                detail=detail,
                unit=unit_name,
                severity="warning",
            )
        )
        return
    state.blockers.append(Blocker(id=identifier, kind=CATEGORY, detail=detail))


def build_coverage(state: ScanState) -> Coverage:
    """Return the accumulated parse coverage."""
    return Coverage(
        languages={
            language: {
                "files": bucket["files"],
                "missing": bucket["missing"],
            }
            for language, bucket in state.covered.items()
        },
        missing=state.missing,
    )
