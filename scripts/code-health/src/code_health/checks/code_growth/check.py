"""Historical function-growth checks."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from code_health.analysis.metrics import (
    FileMetrics,
    Unit,
    language_of,
    measure_file,
)
from code_health.core.config import HistoryLimits
from code_health.core.context import ScanContext
from code_health.core.models import (
    Candidate,
    CheckResult,
    Coverage,
    State,
    candidate_id,
)
from code_health.paths.git import commits_touching, read_at
from code_health.paths.ignore import ignored_by_patterns


@dataclass(slots=True)
class GrowthInfo:
    """Growth history for one unit at the head revision."""

    events: int
    simulated: bool


def _grows(before: int, after: int, limits: HistoryLimits) -> bool:
    """Return whether a line delta qualifies as a growth event."""
    delta = after - before
    if delta <= 0 or before <= 0:
        return False
    small = delta > limits.growth_lines and delta >= before * limits.growth_ratio
    large = before >= limits.large_function_lines and (
        delta >= limits.large_function_lines
        or delta >= before * limits.large_growth_ratio
    )
    return small or large


def _shrinks(before: int, after: int, limits: HistoryLimits) -> bool:
    """Return whether a line reduction resets a unit's growth counter."""
    delta = before - after
    return delta > 0 and (
        delta >= limits.reset_lines or delta >= before * limits.reset_ratio
    )


def _units_by_name(metrics: FileMetrics) -> dict[str, Unit]:
    """Index a file's units by name."""
    return {unit.name: unit for unit in metrics.units}


def _parse_version(
    repo: Path,
    commit: str,
    path: str,
    cache: dict[str, FileMetrics | None],
) -> FileMetrics | None:
    """Measure a file at one commit, memoized by content hash."""
    from code_health.paths.git import WORKTREE

    content = (
        read_at(repo, WORKTREE, path)
        if commit == WORKTREE
        else read_at(repo, commit, path)
    )
    if content is None:
        return None
    key = f"{path}@{hash(content)}"
    if key in cache:
        return cache[key]
    metrics = measure_file(path, content, language_of(path))
    cache[key] = metrics
    return metrics


def _update_counter(
    before: Unit,
    unit: Unit,
    counters: dict[str, int],
    limits: HistoryLimits,
) -> None:
    """Record one unit's shrink reset or growth event."""
    if _shrinks(before.code_lines, unit.code_lines, limits):
        counters[unit.name] = 0
        return
    if _grows(before.code_lines, unit.code_lines, limits):
        counters[unit.name] = counters.get(unit.name, 0) + 1


@dataclass(slots=True)
class GrowthHistory:
    """Replay one file's history and count growth events per unit."""

    repo: Path
    limits: HistoryLimits
    cache: dict[str, FileMetrics | None]

    def trace(
        self, path: str, head: FileMetrics, base: FileMetrics | None
    ) -> dict[str, GrowthInfo]:
        """Return growth counts for the units in ``head``."""
        counters: dict[str, int] = {}
        previous: dict[str, Unit] | None = None
        for sha, _ in commits_touching(self.repo, path):
            metrics = _parse_version(self.repo, sha, path, self.cache)
            if metrics is None:
                continue
            current = _units_by_name(metrics)
            previous = _advance(previous, current, counters, self.limits)
        base_units = _units_by_name(base) if base else None
        return _head_growth(head, base_units, counters, self.limits)


def _advance(
    previous: dict[str, Unit] | None,
    current: dict[str, Unit],
    counters: dict[str, int],
    limits: HistoryLimits,
) -> dict[str, Unit]:
    """Apply one historical snapshot and return it as the new baseline."""
    if previous is None:
        return current
    for name, unit in current.items():
        before = previous.get(name)
        if before is not None:
            _update_counter(before, unit, counters, limits)
    return current


def _head_growth(
    head: FileMetrics,
    base_units: dict[str, Unit] | None,
    counters: dict[str, int],
    limits: HistoryLimits,
) -> dict[str, GrowthInfo]:
    """Combine historical counters with the current revision."""
    result: dict[str, GrowthInfo] = {}
    for unit in head.units:
        if unit.code_lines <= limits.min_function_lines:
            continue
        before = base_units.get(unit.name) if base_units else None
        result[unit.name] = GrowthInfo(
            events=counters.get(unit.name, 0),
            simulated=(
                before is not None
                and _grows(before.code_lines, unit.code_lines, limits)
            ),
        )
    return result


def _growth_candidates(
    path: str,
    file: FileMetrics,
    growth: dict[str, GrowthInfo],
    limit: int,
) -> list[Candidate]:
    """Build growth candidates for units that reached the event limit."""
    candidates: list[Candidate] = []
    for unit in file.units:
        info = growth.get(unit.name)
        if info is None:
            continue
        events = info.events + (1 if info.simulated else 0)
        if events < limit:
            continue
        state: State = "worsened" if info.simulated else "existing"
        detail = f"{info.events} historical growth events"
        if info.simulated:
            detail += " plus this change"
        candidates.append(
            Candidate(
                id=candidate_id("history", path, unit.name),
                category="history",
                path=path,
                unit=unit.name,
                value=events,
                limit=limit,
                state=state,
                detail=detail,
            )
        )
    return candidates


def _versions(
    context: ScanContext, path: str, base_path: str
) -> tuple[FileMetrics, FileMetrics | None] | None:
    """Read and measure the head and base versions of one file."""
    content = read_at(context.repo, context.head_revision, path)
    if content is None:
        return None
    language = language_of(path)
    head = measure_file(path, content, language)
    if not context.base_revision:
        return head, None
    base_content = read_at(context.repo, context.base_revision, base_path)
    base = (
        measure_file(base_path, base_content, language)
        if base_content is not None
        else None
    )
    return head, base


def invoke(context: ScanContext) -> CheckResult:
    """Check historical function growth when a Git range is available."""
    if not context.has_range:
        return CheckResult(notes=["requires --base or --head"])
    config = context.config
    candidates: list[Candidate] = []
    coverage = Coverage()
    cache: dict[str, FileMetrics | None] = {}
    history = GrowthHistory(context.repo, config.code_growth, cache)
    for change in context.changes:
        if change.status == "D":
            continue
        path = change.path
        if ignored_by_patterns(path, config.code_growth.excludes):
            continue
        versions = _versions(context, path, change.from_path or path)
        if versions is None:
            continue
        head, base = versions
        language = language_of(path)
        bucket = coverage.languages.setdefault(language, {"files": 0, "missing": 0})
        bucket["files"] += 1
        if head.parse_error is not None:
            bucket["missing"] += 1
            coverage.missing.append(path)
        growth = history.trace(path, head, base)
        candidates.extend(
            _growth_candidates(path, head, growth, config.code_growth.growth_events)
        )
    return CheckResult(candidates=candidates, coverage=coverage)
