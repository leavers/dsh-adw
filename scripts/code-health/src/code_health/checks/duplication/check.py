"""Duplicated-block checks across code files."""

from __future__ import annotations

import re
from dataclasses import dataclass

from code_health.analysis.metrics import language_of
from code_health.core.context import ScanContext
from code_health.core.models import Candidate, CheckResult, candidate_id
from code_health.paths.git import read_files_at
from code_health.paths.ignore import ignored_by_patterns

GROUP = {
    "ts": "tsjs",
    "tsx": "tsjs",
    "js": "tsjs",
    "python": "python",
    "zig": "zig",
    "rust": "rust",
}
IGNORE = (
    re.compile(r"^(?:import|from|export)\b"),
    re.compile(r"^\s*const\s+\w+\s*=\s*@import\b"),
    re.compile(r"^\s*(?:def|class|fn|interface|type)\b"),
    re.compile(r"^[{}()[\];,<>]+$"),
    re.compile(r"^\s*//|^\s*#|^\s*/\*|^\s*\*"),
)


@dataclass(slots=True, frozen=True)
class Occurrence:
    """One occurrence of a duplicated block."""

    path: str
    start: int
    end: int


def _normalized(path: str, content: str) -> list[tuple[int, str]] | None:
    """Return comparable lines for one file, or None for ignored languages."""
    if GROUP.get(language_of(path)) is None:
        return None
    lines: list[tuple[int, str]] = []
    ignored = False
    for number, raw in enumerate(content.splitlines(), 1):
        if "code-health-duplication-start" in raw:
            ignored = True
            continue
        if "code-health-duplication-end" in raw:
            ignored = False
            continue
        text = raw.strip()
        if ignored or not text or any(pattern.search(text) for pattern in IGNORE):
            continue
        lines.append((number, " ".join(text.split())))
    return lines


def _windows(
    files: dict[str, list[tuple[int, str]]], min_lines: int
) -> dict[str, list[Occurrence]]:
    """Group every fixed-size line window by its normalized text."""
    buckets: dict[str, list[Occurrence]] = {}
    for path, lines in files.items():
        for index in range(len(lines) - min_lines + 1):
            window = lines[index : index + min_lines]
            key = f"{GROUP[language_of(path)]}\x00" + "\n".join(
                text for _, text in window
            )
            buckets.setdefault(key, []).append(
                Occurrence(path, window[0][0], window[-1][0])
            )
    return buckets


def _extend(runs: list[Occurrence], occurrence: Occurrence) -> None:
    """Merge an adjacent occurrence into the prior run, or start a new one."""
    if (
        runs
        and runs[-1].path == occurrence.path
        and occurrence.start <= runs[-1].end + 1
    ):
        runs[-1] = Occurrence(
            runs[-1].path, runs[-1].start, max(runs[-1].end, occurrence.end)
        )
        return
    runs.append(occurrence)


def _merge(occurrences: list[Occurrence]) -> list[Occurrence]:
    """Merge overlapping windows into runs."""
    runs: list[Occurrence] = []
    for occurrence in sorted(occurrences, key=lambda item: (item.path, item.start)):
        _extend(runs, occurrence)
    return runs


def _groups(
    files: dict[str, list[tuple[int, str]]], min_lines: int
) -> list[tuple[int, list[Occurrence]]]:
    """Find duplicated windows and return merged occurrences."""
    merged: list[tuple[int, list[Occurrence]]] = []
    seen: set[tuple[tuple[str, int, int], ...]] = set()
    for occurrences in _windows(files, min_lines).values():
        if len(occurrences) < 2:
            continue
        runs = _merge(occurrences)
        if len(runs) < 2:
            continue
        key = tuple((run.path, run.start, run.end) for run in runs)
        if key in seen:
            continue
        seen.add(key)
        merged.append((min(run.end - run.start + 1 for run in runs), runs))
    return merged


@dataclass(slots=True)
class GroupState:
    """Shared state while walking duplicated groups."""

    changed: set[str] | None
    covered: list[Occurrence]
    limit: int


def _group_candidate(
    lines: int,
    occurrences: list[Occurrence],
    state: GroupState,
) -> Candidate | None:
    """Return one candidate for a duplicated group, or skip it."""
    main = sorted(occurrences, key=lambda item: (item.path, item.start))[0]
    if state.changed is not None and not any(
        item.path in state.changed for item in occurrences
    ):
        return None
    if any(
        item.path == main.path and item.start <= main.end and item.end >= main.start
        for item in state.covered
    ):
        return None
    state.covered.append(main)
    others = [
        f"{item.path}:{item.start}-{item.end}" for item in occurrences if item != main
    ][:4]
    return Candidate(
        id=candidate_id("duplication", main.path, f"L{main.start}-L{main.end}"),
        category="duplication",
        path=main.path,
        unit=f"L{main.start}-L{main.end}",
        value=lines,
        limit=state.limit,
        state="introduced",
        detail=f"{lines} compared lines also at {', '.join(others)}",
    )


def invoke(context: ScanContext) -> CheckResult:
    """Check duplicated normalized blocks across the selected tree."""
    config = context.config
    paths = [
        path
        for path in context.head_paths
        if not ignored_by_patterns(path, config.duplication.excludes)
        and GROUP.get(language_of(path)) is not None
    ]
    contents = read_files_at(context.repo, context.head_revision, paths)
    files = {
        path: lines
        for path, content in contents.items()
        if (lines := _normalized(path, content)) is not None
    }
    changed = {change.path for change in context.changes} if context.has_range else None
    candidates: list[Candidate] = []
    state = GroupState(changed, [], config.duplication.min_lines)
    groups = sorted(
        _groups(files, config.duplication.min_lines),
        key=lambda item: item[0],
        reverse=True,
    )
    for lines, occurrences in groups:
        candidate = _group_candidate(lines, occurrences, state)
        if candidate is not None:
            candidates.append(candidate)
    return CheckResult(candidates=candidates)


__all__ = ["invoke"]
