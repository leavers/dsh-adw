"""Documentation-comment coverage for changed declarations."""

from __future__ import annotations

from code_health.analysis.documentation import Declaration, declarations
from code_health.analysis.metrics import language_of, measure_file
from code_health.core.context import ScanContext
from code_health.core.models import (
    Candidate,
    CheckResult,
    Coverage,
    State,
    candidate_id,
)
from code_health.paths.git import read_at
from code_health.paths.ignore import ignored_by_patterns

DOC_STYLE = {
    "ts": "JSDoc `/** ... */`",
    "tsx": "JSDoc `/** ... */`",
    "js": "JSDoc `/** ... */`",
    "zig": "`///`",
    "rust": "`///`",
    "python": "a triple-quoted docstring",
}


def _documented_state(
    declaration: Declaration, before: Declaration | None
) -> State | None:
    """Return the state for an undocumented declaration, or None to skip."""
    if before is None:
        return "introduced"
    if before.documented:
        return "worsened"
    return None


def _base_declarations(
    context: ScanContext, language: str, base_path: str
) -> list[Declaration]:
    """Read and parse the base version when a range is active."""
    if not context.base_revision:
        return []
    content = read_at(context.repo, context.base_revision, base_path)
    return declarations(content, language) if content is not None else []


def _file_candidates(
    path: str, head: list[Declaration], base: list[Declaration], style: str
) -> list[Candidate]:
    """Return undocumented declarations that are new or worsened."""
    previous = {declaration.identity: declaration for declaration in base}
    candidates: list[Candidate] = []
    for declaration in head:
        if declaration.documented:
            continue
        state = _documented_state(declaration, previous.get(declaration.identity))
        if state is None:
            continue
        candidates.append(
            Candidate(
                id=candidate_id("documentation", path, declaration.identity),
                category="documentation",
                path=path,
                unit=declaration.name,
                value=1,
                limit=0,
                state=state,
                detail=f"{declaration.kind} has no {style}",
            )
        )
    return candidates


def invoke(context: ScanContext) -> CheckResult:
    """Check documentation comments on declarations changed in the range."""
    config = context.config
    candidates: list[Candidate] = []
    coverage = Coverage()
    for change in context.changes:
        if change.status == "D":
            continue
        path = change.path
        if ignored_by_patterns(path, config.comment_coverage.excludes):
            continue
        language = language_of(path)
        style = DOC_STYLE.get(language)
        if style is None:
            continue
        content = read_at(context.repo, context.head_revision, path)
        bucket = coverage.languages.setdefault(language, {"files": 0, "missing": 0})
        bucket["files"] += 1
        if content is None:
            bucket["missing"] += 1
            coverage.missing.append(path)
            continue
        metrics = measure_file(path, content, language)
        if metrics.parse_error is not None:
            bucket["missing"] += 1
            coverage.missing.append(path)
        head = declarations(content, language)
        base_path = change.from_path or path
        base = _base_declarations(context, language, base_path)
        candidates.extend(_file_candidates(path, head, base, style))
    return CheckResult(candidates=candidates, coverage=coverage)
