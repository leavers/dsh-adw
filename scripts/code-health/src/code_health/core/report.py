"""Report construction and rendering."""

from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Literal

from code_health.core.context import ScanContext
from code_health.core.models import Candidate, CheckResult
from code_health.dimensions import DIMENSION_DESCRIPTIONS


@dataclass(slots=True)
class Report:
    """Complete output of one code-health invocation."""

    command: str
    repo: str
    range_mode: str
    base: str | None
    head: str | None
    status: Literal["complete", "incomplete"]
    dimensions: dict[str, CheckResult]
    version: int = 1
    tool: str = "code-health"

    def to_dict(self) -> dict[str, object]:
        """Return the JSON-compatible form."""
        return {
            "version": self.version,
            "tool": self.tool,
            "command": self.command,
            "repo": self.repo,
            "range": {
                "mode": self.range_mode,
                "base": self.base,
                "head": self.head,
            },
            "status": self.status,
            "dimensions": {
                name: result.to_dict() for name, result in self.dimensions.items()
            },
        }

    def to_json(self) -> str:
        """Serialize with the established two-space JSON layout."""
        return json.dumps(self.to_dict(), indent=2, ensure_ascii=False) + "\n"


def _range_label(report: Report) -> str:
    """Format the selected range for humans."""
    if report.range_mode == "full":
        return "full current tree (no Git range)"
    if report.range_mode == "base":
        return f"({report.base or '?'}, current worktree]"
    if report.range_mode == "head":
        return f"({report.base or 'empty tree'}, {report.head or '?'}]"
    return f"({report.base or '?'}, {report.head or '?'}]"


def _line_for(candidate: Candidate) -> str:
    """Format one candidate line."""
    unit = f" {candidate.unit}" if candidate.unit else ""
    state = (
        "blocker"
        if candidate.blocking
        else "warning"
        if candidate.severity == "warning"
        else candidate.state
    )
    prefix = f"  [{state}] {candidate.category} {candidate.path}{unit}: "
    return f"{prefix}{candidate.detail}"


def _is_visible(result: CheckResult) -> bool:
    """Return whether a check has findings or an incomplete scan to report."""
    incomplete = result.coverage is not None and bool(result.coverage.missing)
    return bool(result.candidates or result.blockers or incomplete)


def render_human(report: Report) -> str:
    """Render only checks that need attention; clean runs produce no output."""
    visible = [
        (dimension, result)
        for dimension, result in report.dimensions.items()
        if _is_visible(result)
    ]
    if not visible:
        return ""
    lines = [
        f"code-health {report.command}",
        f"repository: {report.repo}",
        f"range: {_range_label(report)}",
        "",
    ]
    for dimension, result in visible:
        description = DIMENSION_DESCRIPTIONS.get(dimension, dimension)
        lines.append(f"{dimension} — {description}")
        for candidate in result.candidates:
            lines.append(_line_for(candidate))
        for blocker in result.blockers:
            lines.append(f"  [blocker] {blocker.kind}: {blocker.detail}")
        for note in result.notes:
            lines.append(f"  note: {note}")
        if result.coverage and result.coverage.missing:
            lines.append(
                "  incomplete parse coverage: " + ", ".join(result.coverage.missing)
            )
        lines.append("")
    candidates = sum(len(result.candidates) for result in report.dimensions.values())
    blockers = sum(len(result.blockers) for result in report.dimensions.values())
    if candidates or blockers:
        lines.append(f"summary: {candidates} candidate(s), {blockers} blocker(s)")
    return "\n".join(lines).rstrip("\n") + "\n"


def build_report(
    command: str, context: ScanContext, dimensions: dict[str, CheckResult]
) -> Report:
    """Build the serializable report for an invocation."""
    incomplete = any(
        result.coverage is not None and bool(result.coverage.missing)
        for result in dimensions.values()
    )
    return Report(
        command=command,
        repo=str(context.repo),
        range_mode=context.mode,
        base=context.base_revision,
        head=None if context.head_revision == "WORKTREE" else context.head_revision,
        status="incomplete" if incomplete else "complete",
        dimensions=dimensions,
    )


def exit_code(report: Report) -> int:
    """Map a report to the documented exit code."""
    if report.status == "incomplete":
        return 4
    for result in report.dimensions.values():
        if result.blockers:
            return 1
        if any(
            candidate.blocking or candidate.state != "existing"
            for candidate in result.candidates
        ):
            return 1
    return 0
