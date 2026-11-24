"""Finding collection and coverage for GTK component architecture checks."""

from __future__ import annotations

from dataclasses import dataclass, field

from code_health.analysis.metrics import Unit
from code_health.checks.gtk_components.types import Finding
from code_health.core.config import GtkComponentsLimits
from code_health.core.models import Blocker, Candidate, Coverage

CATEGORY = "gtk-components"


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


def _is_ignored(config: GtkComponentsLimits, path: str, rule_id: str) -> bool:
    """Return whether ignore_rules suppresses this rule globally or for path."""
    if not config.ignore_rules:
        return False
    target = f"{rule_id}:{path}"
    return rule_id in config.ignore_rules or target in config.ignore_rules


def finding_detail(
    config: GtkComponentsLimits,
    path: str,
    finding: Finding,
    unit: str,
) -> str:
    """Build the reviewer-facing detail for one finding."""
    canonical = finding.canonical or config.canonical
    refactor = config.refactor if finding.rule_id == "forbid-call" else finding.refactor
    label = (
        finding.name
        if finding.rule_id == "forbid-call"
        else f"{finding.rule_id} ({finding.name})"
    )
    detail = (
        f"{unit}: {CATEGORY}: {label} at {path}:{finding.line}; canonical: {canonical}"
    )
    if refactor:
        detail += f"; refactor: {refactor}"
    return detail


def record_finding(
    state: ScanState,
    config: GtkComponentsLimits,
    occurrence: Occurrence,
) -> None:
    """Record a forbidden-call or component-rule finding when active."""
    finding = occurrence.finding
    path = occurrence.path
    if finding.rule_id == "forbid-call":
        if finding.name not in config.forbid:
            return
    elif _is_ignored(config, path, finding.rule_id):
        return

    unit = containing_unit(occurrence.units, finding.line)
    unit_name = finding.unit or (unit.name if unit is not None else "<top-level>")
    detail = finding_detail(config, path, finding, unit_name)
    severity = finding.severity or config.severity
    identifier = f"{CATEGORY}|{path}|{finding.rule_id}|{finding.name}|{finding.line}"
    if severity == "warning":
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
