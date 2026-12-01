"""Check discovery and dispatch."""

from __future__ import annotations

import importlib
import os
from pathlib import Path
from typing import cast

from flexexecutor import ProcessPoolExecutor
from fluentmap import map as parallel_map

from code_health.core.context import ScanContext
from code_health.core.errors import ConfigError, UsageError
from code_health.core.models import CheckResult

Dimension = str

_ORDER = (
    "readability",
    "parameter-sanity",
    "code-growth",
    "comment-coverage",
    "duplication",
    "directory-structure",
    "document-quality",
    "dependency-direction",
    "gtk-rules",
)

DIMENSION_DESCRIPTIONS = {
    "readability": (
        "function, file and scope size, cognitive complexity, nesting, parameters"
    ),
    "parameter-sanity": (
        "same-type positional parameters and repeated optional argument values"
    ),
    "code-growth": "historical function growth across the selected Git range",
    "comment-coverage": "documentation comments on changed declarations",
    "duplication": "duplicated blocks of code lines, compared across the tree",
    "directory-structure": "code-file counts and lone-file directories",
    "document-quality": "README size and growth, Markdown link integrity",
    "dependency-direction": "import direction and cross-dependency cycles",
    "gtk-rules": (
        "GTK/GObject components, Blueprint templates, boundaries, and lifetimes"
    ),
}


def _discover() -> tuple[str, ...]:
    """Return check names from the checks directory in stable order."""
    root = Path(__file__).with_name("checks")
    found = {
        path.name.replace("_", "-")
        for path in root.iterdir()
        if path.is_dir()
        and not path.name.startswith("_")
        and (path / "__init__.py").is_file()
    }
    ordered = [name for name in _ORDER if name in found]
    return tuple(ordered + sorted(found - set(ordered)))


DIMENSIONS = _discover()

_WORKER_CONTEXT: ScanContext | None = None


def _init_worker(context: ScanContext) -> None:
    """Keep the scan context in each worker process."""
    global _WORKER_CONTEXT
    _WORKER_CONTEXT = context


def _execute(dimension: Dimension, context: ScanContext) -> CheckResult:
    """Run one check, mapping unexpected failures to configuration errors."""
    try:
        return run_dimension(dimension, context)
    except ConfigError, UsageError:
        raise
    except Exception as error:
        raise ConfigError(f"check {dimension} failed: {error}") from error


def _run_worker(dimension: Dimension) -> CheckResult:
    """Run one check inside a worker process."""
    if _WORKER_CONTEXT is None:
        raise RuntimeError("worker context is not initialized")
    return _execute(dimension, _WORKER_CONTEXT)


def is_dimension(value: str) -> bool:
    """Return whether value names an installed check."""
    return value in DIMENSIONS


def run_dimension(dimension: Dimension, context: ScanContext) -> CheckResult:
    """Import and invoke one check by its command name."""
    module_name = f"code_health.checks.{dimension.replace('-', '_')}"
    try:
        module = importlib.import_module(module_name)
    except ModuleNotFoundError as error:
        if error.name == module_name:
            raise UsageError(f"unknown check {dimension}") from error
        raise
    invoke = getattr(module, "invoke", None)
    if not callable(invoke):
        raise ConfigError(f"check {dimension} has no invoke entry")
    return cast(CheckResult, invoke(context))


def _serial_requested() -> bool:
    """Return whether the environment asks for serial execution."""
    value = os.environ.get("CODE_HEALTH_SERIAL", "").strip().lower()
    return value in {"1", "true", "yes", "on"}


def _run_serial(
    context: ScanContext, selected: tuple[str, ...]
) -> dict[str, CheckResult]:
    """Run checks in order, wrapping unexpected failures as config errors."""
    results: dict[str, CheckResult] = {}
    for dimension in selected:
        results[dimension] = _execute(dimension, context)
    return results


def _run_parallel(
    context: ScanContext, selected: tuple[str, ...]
) -> dict[str, CheckResult]:
    """Run checks in worker processes while preserving discovery order."""
    with ProcessPoolExecutor(
        max_workers=min(len(selected), os.process_cpu_count() or 1),
        initializer=_init_worker,
        initargs=(context,),
    ) as executor:
        results = parallel_map(
            _run_worker,
            selected,
            executor=executor,
            num_prepare=len(selected),
            sort_by_completion=False,
        )
        return dict(zip(selected, results))


def run_dimensions(
    context: ScanContext, selected: tuple[str, ...]
) -> dict[str, CheckResult]:
    """Run checks in parallel when at least two are selected."""
    if len(selected) < 2 or _serial_requested():
        return _run_serial(context, selected)
    return _run_parallel(context, selected)
