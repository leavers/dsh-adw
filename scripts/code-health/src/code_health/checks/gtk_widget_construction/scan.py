"""File selection and inspection for GTK widget construction."""

from __future__ import annotations

from code_health.analysis.metrics import language_of, measure_file
from code_health.checks.gtk_widget_construction.report import (
    Occurrence,
    ScanState,
    mark_covered,
    mark_missing,
    record_finding,
)
from code_health.checks.gtk_widget_construction.types import Finding
from code_health.checks.gtk_widget_construction.zig_callees import zig_callees
from code_health.core.config import GtkWidgetConstructionLimits
from code_health.core.context import ScanContext
from code_health.paths.git import read_files_at
from code_health.paths.ignore import ignored_by_patterns

LANGUAGE = "zig"


def scoped_paths(
    context: ScanContext, config: GtkWidgetConstructionLimits
) -> list[str]:
    """Return files selected by the configured exclusions and scope."""
    return [
        path
        for path in context.head_paths
        if not ignored_by_patterns(path, config.exclude)
        and ignored_by_patterns(path, config.scope)
        and language_of(path) == LANGUAGE
    ]


def inspect_file(
    path: str,
    content: str,
    config: GtkWidgetConstructionLimits,
    state: ScanState,
) -> None:
    """Inspect one file and record its findings."""
    if config.allow_if and config.allow_if in content:
        return
    metrics = measure_file(path, content, LANGUAGE)
    if metrics.parse_error is not None:
        mark_missing(state, LANGUAGE, path)
        state.notes.append(f"parse failed: {path}: {metrics.parse_error}")
        return
    for name, line in zig_callees(content):
        finding = Finding(name=name, line=line)
        occurrence = Occurrence(path, finding, metrics.units)
        record_finding(state, config, occurrence)


def scan(
    context: ScanContext,
    config: GtkWidgetConstructionLimits,
    state: ScanState,
) -> None:
    """Inspect every file selected by the check parameters."""
    paths = scoped_paths(context, config)
    if not paths:
        state.notes.append("scope matched no files")
    contents = read_files_at(context.repo, context.head_revision, paths)
    for path in paths:
        content = contents.get(path)
        if content is None:
            mark_missing(state, LANGUAGE, path)
            state.notes.append(f"read failed: {path}")
            continue
        mark_covered(state, LANGUAGE)
        inspect_file(path, content, config, state)
    if len(contents) < len(paths):
        state.notes.append(f"{len(paths) - len(contents)} file(s) could not be read")
