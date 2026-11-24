"""Readability limits for files and function units."""

from __future__ import annotations

from dataclasses import dataclass

from code_health.analysis.metrics import (
    FileMetrics,
    Scope,
    Unit,
    language_of,
    measure_file,
)
from code_health.core.config import Config
from code_health.core.context import ScanContext
from code_health.core.models import (
    Candidate,
    Category,
    CheckResult,
    Coverage,
    State,
    candidate_id,
)
from code_health.paths.git import read_at
from code_health.paths.ignore import ignored_by_patterns

READABILITY_LANGUAGES = {"ts", "tsx", "js", "python", "zig", "rust"}

CONTROL_LABELS = {
    "if": "if branch",
    "switch": "switch branch",
    "loop": "loop body",
    "handler": "handler block",
}


@dataclass(slots=True)
class FilePair:
    """Head and base metrics for one repository path."""

    path: str
    head: FileMetrics
    base: FileMetrics | None
    content: str


def _unit_state(unit: Unit, base: Unit | None, metric: str) -> State:
    """Compare one numeric unit metric with the same metric at base."""
    current = getattr(unit, metric)
    previous = getattr(base, metric) if base else 0
    if base is None:
        return "introduced"
    return "worsened" if (current or 0) > (previous or 0) else "existing"


def _unit_candidates(
    path: str, unit: Unit, base: Unit | None, config: Config
) -> list[Candidate]:
    """Return every threshold candidate for one unit."""
    limits = config.readability
    result: list[Candidate] = []

    metrics = {
        "function-size": "code_lines",
        "complexity": "cognitive",
        "nesting": "nesting",
        "parameters": "params",
    }

    def add(category: Category, value: int, limit: int, detail: str) -> None:
        """Append one unit candidate."""
        result.append(
            Candidate(
                id=candidate_id(category, path, unit.name),
                category=category,
                path=path,
                unit=unit.name,
                value=value,
                limit=limit,
                state=_unit_state(unit, base, metrics[category]),
                detail=detail,
            )
        )

    if unit.code_lines > limits.max_function_lines:
        add(
            "function-size",
            unit.code_lines,
            limits.max_function_lines,
            f"{unit.code_lines} code lines (own {unit.code_lines_own})",
        )
    if unit.cognitive is not None and unit.cognitive > limits.max_cognitive_complexity:
        add(
            "complexity",
            unit.cognitive,
            limits.max_cognitive_complexity,
            f"cognitive complexity {unit.cognitive}",
        )
    # Matching the configured limit is allowed, like the other max-* checks.
    if unit.nesting is not None and unit.nesting > limits.max_nesting_depth:
        add(
            "nesting",
            unit.nesting,
            limits.max_nesting_depth,
            f"control nesting {unit.nesting}",
        )
    if unit.params is not None and unit.params > limits.max_parameters:
        if base is None or (base.params or 0) <= limits.max_parameters:
            result.append(
                Candidate(
                    id=candidate_id("parameters", path, unit.name),
                    category="parameters",
                    path=path,
                    unit=unit.name,
                    value=unit.params,
                    limit=limits.max_parameters,
                    state="worsened" if base else "introduced",
                    detail=f"{unit.params} parameters",
                )
            )
    return result


SCOPE_LIMITS = {
    "if": "max_if_branch_lines",
    "switch": "max_switch_branch_lines",
    "loop": "max_loop_lines",
    "handler": "max_handler_lines",
}


def _has_marker(lines: list[str], line: int, marker: str) -> bool:
    """Return whether a marker is on or directly above a scope line."""
    index = line - 1
    return any(
        marker in lines[position]
        for position in (index, index - 1)
        if 0 <= position < len(lines)
    )


def _scope_ignored(scope: Scope, scopes: list[Scope], lines: list[str]) -> bool:
    """Return whether a scope or one of its ancestors is marked off."""
    if _has_marker(lines, scope.start_line, "code-health:scope-on"):
        return False
    if _has_marker(lines, scope.start_line, "code-health:scope-off"):
        return True
    return any(
        parent is not scope
        and parent.start_line <= scope.start_line
        and scope.end_line <= parent.end_line
        and _has_marker(lines, parent.start_line, "code-health:scope-off")
        for parent in scopes
    )


@dataclass(slots=True)
class ScopeContext:
    """A scope together with its base counterpart and threshold source."""

    pair: FilePair
    before: Scope | None
    index: int
    limits: Config


def _scope_candidate(scope: Scope, context: ScopeContext) -> Candidate | None:
    """Return one scope-size candidate, or None when the scope passes."""
    lines = context.pair.content.splitlines()
    if _scope_ignored(scope, context.pair.head.scopes, lines):
        return None
    limit = getattr(context.limits.readability, SCOPE_LIMITS[scope.kind])
    if scope.body_lines <= limit:
        return None
    state: State = "introduced"
    if context.before is not None:
        state = (
            "worsened" if scope.body_lines > context.before.body_lines else "existing"
        )
    return Candidate(
        id=f"scope-size|{context.pair.path}|{scope.unit} {scope.kind}#{context.index}",
        category="scope-size",
        path=context.pair.path,
        unit=scope.unit,
        value=scope.body_lines,
        limit=limit,
        state=state,
        detail=(
            f"{CONTROL_LABELS[scope.kind]} at line {scope.start_line}: "
            f"{scope.body_lines} code lines"
        ),
    )


def _scope_candidates(pair: FilePair, config: Config) -> list[Candidate]:
    """Compare control-flow branch sizes with the base and limits."""
    base_scopes = pair.base.scopes if pair.base else []
    base_by_key: dict[tuple[str, str], list[Scope]] = {}
    for scope in base_scopes:
        base_by_key.setdefault((scope.unit, scope.kind), []).append(scope)
    indexes: dict[tuple[str, str], int] = {}
    result: list[Candidate] = []
    for scope in pair.head.scopes:
        key = (scope.unit, scope.kind)
        index = indexes.get(key, 0)
        indexes[key] = index + 1
        previous = base_by_key.get(key, [])
        candidate = _scope_candidate(
            scope,
            ScopeContext(
                pair,
                previous[index] if index < len(previous) else None,
                index,
                config,
            ),
        )
        if candidate is not None:
            result.append(candidate)
    return result


def _file_candidate(
    file: FileMetrics, base: FileMetrics | None, config: Config
) -> list[Candidate]:
    """Return the file-size candidate when nonblank lines exceed the limit."""
    nonblank = file.total_lines - file.blank_lines
    limit = config.readability.max_file_nonblank_lines
    if nonblank <= limit:
        return []
    base_nonblank = base.total_lines - base.blank_lines if base else 0
    state: State = "introduced"
    if base is not None:
        state = "worsened" if nonblank > base_nonblank else "existing"
    return [
        Candidate(
            id=candidate_id("file-size", file.path),
            category="file-size",
            path=file.path,
            value=nonblank,
            limit=limit,
            state=state,
            detail=f"{nonblank} nonblank lines",
        )
    ]


def _measure_pair(context: ScanContext, path: str, base_path: str | None) -> FilePair:
    """Measure one path at head and, when available, at its base path."""
    content = read_at(context.repo, context.head_revision, path) or ""
    language = language_of(path)
    head = measure_file(path, content, language)
    base = None
    if context.base_revision and base_path is not None:
        base_content = read_at(context.repo, context.base_revision, base_path)
        if base_content is not None:
            base = measure_file(base_path, base_content, language)
    return FilePair(path=path, head=head, base=base, content=content)


def _record_coverage(
    coverage: Coverage, language: str, path: str, parsed: bool
) -> None:
    """Add one file to the parse-coverage summary."""
    bucket = coverage.languages.setdefault(language, {"files": 0, "missing": 0})
    bucket["files"] += 1
    if not parsed:
        bucket["missing"] += 1
        coverage.missing.append(path)


def invoke(context: ScanContext) -> CheckResult:
    """Check file size, function size, nesting and parameter counts."""
    config = context.config
    candidates: list[Candidate] = []
    coverage = Coverage()
    changes = {change.path: change for change in context.changes}
    paths = (
        [change.path for change in context.changes]
        if context.has_range
        else context.head_paths
    )
    for path in paths:
        if ignored_by_patterns(path, config.readability.excludes):
            continue
        language = language_of(path)
        if language not in READABILITY_LANGUAGES:
            continue
        change = changes.get(path)
        if change is not None and change.status == "D":
            continue
        base_path = (change.from_path or path) if change and context.has_range else None
        pair = _measure_pair(context, path, base_path)
        parsed = pair.head.parse_error is None and (
            pair.head.coverage.get("function-size") == "full"
        )
        _record_coverage(coverage, language, path, parsed)
        candidates.extend(_file_candidate(pair.head, pair.base, config))
        candidates.extend(_scope_candidates(pair, config))
        base_units = {
            unit.name: unit for unit in (pair.base.units if pair.base else [])
        }
        for unit in pair.head.units:
            candidates.extend(
                _unit_candidates(path, unit, base_units.get(unit.name), config)
            )
    return CheckResult(candidates=candidates, coverage=coverage)


__all__ = ["invoke"]
