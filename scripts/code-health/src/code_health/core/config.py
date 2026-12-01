"""TOML configuration and validation."""

from __future__ import annotations

import tomllib
from dataclasses import dataclass, field, fields, is_dataclass
from pathlib import Path
from types import UnionType
from typing import Any, Literal, Union, get_args, get_origin, get_type_hints

from code_health.core.errors import ConfigError

CheckSeverity = Literal["blocker", "warning"]


@dataclass(slots=True)
class ReadabilityLimits:
    """Readability thresholds for functions, files and scopes."""

    max_function_lines: int = 80
    max_file_nonblank_lines: int = 1000
    max_cognitive_complexity: int = 15
    max_nesting_depth: int = 3
    max_parameters: int = 4
    max_if_branch_lines: int = 25
    max_switch_branch_lines: int = 15
    max_loop_lines: int = 25
    max_handler_lines: int = 25
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class ParameterSanityLimits:
    """Internal declarations eligible for parameter checks."""

    includes: list[str] = field(default_factory=list)
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class HistoryLimits:
    """Thresholds and ratios for historical function growth."""

    min_function_lines: int = 100
    growth_events: int = 3
    growth_lines: int = 25
    growth_ratio: float = 0.1
    large_function_lines: int = 80
    large_growth_ratio: float = 0.25
    reset_ratio: float = 0.3
    reset_lines: int = 100
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class DirectoryStructureLimits:
    """Bounds for code-file counts and directory exemptions."""

    max_code_files: int = 6
    excludes: list[str] = field(default_factory=list)
    ignored_files: list[str] = field(
        default_factory=lambda: [
            "README.md",
            "AGENTS.md",
            ".gitignore",
            "pyproject.toml",
            "package.json",
            "uv.lock",
            "build.zig",
        ]
    )


@dataclass(slots=True)
class DocumentQualityLimits:
    """README length configuration."""

    max_readme_units: int = 2000
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class DependencyDirectionLimits:
    """Dependency graph configuration."""

    ignore_cycles: list[str] = field(default_factory=list)
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class GtkRulesLimits:
    """Parameters for the GTK/GObject rules check."""

    includes: list[str] = field(default_factory=list)
    forbid: list[str] = field(default_factory=list)
    exclude: list[str] = field(default_factory=list)
    lint_rules: list[str] = field(default_factory=list)
    ignore_rules: list[str] = field(default_factory=list)
    severity: CheckSeverity = "blocker"
    canonical: str = (
        "Create a GObject subclass with template.Common; put static layout in ui/*.blp."
    )
    refactor: str | None = None


@dataclass(slots=True)
class DuplicationLimits:
    """Duplicated-block thresholds and exclusions."""

    min_lines: int = 6
    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class CommentCoverageLimits:
    """Comment coverage settings."""

    excludes: list[str] = field(default_factory=list)


@dataclass(slots=True)
class CommonOptions:
    """Settings shared by every dimension."""

    excludes: list[str] = field(
        default_factory=lambda: [
            ".git/",
            ".venv/",
            ".zig-cache/",
            "dist/",
            "experiments/",
            "node_modules/",
            "playwright-report/",
            "pnpm-lock.yaml",
            "test-results/",
            "zig-out/",
            "zig-pkg/",
        ]
    )


@dataclass(slots=True)
class Config:
    """Complete code-health configuration."""

    readability: ReadabilityLimits = field(default_factory=ReadabilityLimits)
    parameter_sanity: ParameterSanityLimits = field(
        default_factory=ParameterSanityLimits
    )
    code_growth: HistoryLimits = field(default_factory=HistoryLimits)
    comment_coverage: CommentCoverageLimits = field(
        default_factory=CommentCoverageLimits
    )
    duplication: DuplicationLimits = field(default_factory=DuplicationLimits)
    directory_structure: DirectoryStructureLimits = field(
        default_factory=DirectoryStructureLimits
    )
    document_quality: DocumentQualityLimits = field(
        default_factory=DocumentQualityLimits
    )
    dependency_direction: DependencyDirectionLimits = field(
        default_factory=DependencyDirectionLimits
    )
    gtk_rules: GtkRulesLimits = field(default_factory=GtkRulesLimits)
    common: CommonOptions = field(default_factory=CommonOptions)


def _normalize_keys(value: Any) -> Any:
    """Rename hyphens to underscores, recursively and without collisions."""
    if isinstance(value, list):
        return [_normalize_keys(item) for item in value]
    if not isinstance(value, dict):
        return value
    result: dict[str, Any] = {}
    for key, child in value.items():
        canonical = str(key).replace("-", "_")
        if canonical in result:
            raise ConfigError(f"duplicate configuration key {key}")
        result[canonical] = _normalize_keys(child)
    return result


def _positive(value: int | float, name: str) -> None:
    """Require a positive number."""
    if value <= 0:
        raise ConfigError(f"{name} must be a positive number")


def _validate_config(config: Config) -> None:
    """Validate cross-field and range constraints not covered by types."""
    readability = config.readability
    for name, value in (
        ("max_function_lines", readability.max_function_lines),
        ("max_file_nonblank_lines", readability.max_file_nonblank_lines),
        ("max_cognitive_complexity", readability.max_cognitive_complexity),
        ("max_nesting_depth", readability.max_nesting_depth),
        ("max_parameters", readability.max_parameters),
        ("max_if_branch_lines", readability.max_if_branch_lines),
        ("max_switch_branch_lines", readability.max_switch_branch_lines),
        ("max_loop_lines", readability.max_loop_lines),
        ("max_handler_lines", readability.max_handler_lines),
    ):
        _positive(value, f"readability.{name}")

    history = config.code_growth
    for name, value in (
        ("min_function_lines", history.min_function_lines),
        ("growth_events", history.growth_events),
        ("growth_lines", history.growth_lines),
        ("large_function_lines", history.large_function_lines),
        ("reset_lines", history.reset_lines),
    ):
        _positive(value, f"code-growth.{name}")
    for name, value in (
        ("growth_ratio", history.growth_ratio),
        ("large_growth_ratio", history.large_growth_ratio),
        ("reset_ratio", history.reset_ratio),
    ):
        _positive(value, f"code-growth.{name}")
        if value >= 1:
            raise ConfigError(f"code-growth.{name} must be below 1")

    if config.duplication.min_lines < 2:
        raise ConfigError("duplication.min_lines must be at least 2")
    _positive(
        config.directory_structure.max_code_files,
        "directory-structure.max_code_files",
    )
    _positive(
        config.document_quality.max_readme_units,
        "document-quality.max_readme_units",
    )

    for name in ("includes", "excludes"):
        patterns = getattr(config.parameter_sanity, name)
        if any(not pattern.strip() for pattern in patterns):
            raise ConfigError(f"parameter-sanity.{name} entries must be non-empty")

    gtk = config.gtk_rules
    if not gtk.canonical.strip():
        raise ConfigError("gtk-rules.canonical must be a non-empty string")
    if gtk.refactor is not None and not gtk.refactor.strip():
        raise ConfigError("gtk-rules.refactor must be a non-empty string")
    for field_name, items in (
        ("lint_rules", gtk.lint_rules),
        ("ignore_rules", gtk.ignore_rules),
    ):
        if any(not item.strip() for item in items):
            raise ConfigError(
                f"gtk-rules.{field_name} entries must be non-empty strings"
            )


def _coerce(value: Any, expected: Any, path: str) -> Any:
    """Convert one decoded TOML value to the expected annotation."""
    origin = get_origin(expected)
    if origin in (Union, UnionType):
        return _coerce_union(value, expected, path)
    if origin is Literal:
        return _coerce_literal(value, expected, path)
    if origin is list:
        return _coerce_list(value, expected, path)
    if isinstance(expected, type) and is_dataclass(expected):
        return _build(expected, value, path)
    return _coerce_scalar(value, expected, path)


def _coerce_union(value: Any, expected: Any, path: str) -> Any:
    """Try each member of a union annotation."""
    options = get_args(expected)
    if value is None and type(None) in options:
        return None
    for option in options:
        if option is type(None):
            continue
        try:
            return _coerce(value, option, path)
        except ConfigError:
            continue
    raise ConfigError(f"{path} has an invalid value")


def _coerce_literal(value: Any, expected: Any, path: str) -> Any:
    """Accept only the declared literal values."""
    if value not in get_args(expected):
        raise ConfigError(f"{path} must be one of {get_args(expected)}")
    return value


def _coerce_list(value: Any, expected: Any, path: str) -> list[Any]:
    """Convert every item of an array to its item annotation."""
    if not isinstance(value, list):
        raise ConfigError(f"{path} must be an array")
    item_type = get_args(expected)[0]
    return [
        _coerce(item, item_type, f"{path}[{index}]") for index, item in enumerate(value)
    ]


def _coerce_scalar(value: Any, expected: Any, path: str) -> Any:
    """Check one scalar annotation."""
    if expected is str:
        if isinstance(value, str):
            return value
        raise ConfigError(f"{path} must be a string")
    if expected is bool:
        if isinstance(value, bool):
            return value
        raise ConfigError(f"{path} must be a boolean")
    if expected is int:
        if isinstance(value, int) and not isinstance(value, bool):
            return value
        raise ConfigError(f"{path} must be an integer")
    if expected is float:
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return float(value)
        raise ConfigError(f"{path} must be a number")
    raise ConfigError(f"{path} has an unsupported type")


def _build(cls: type[Any], data: Any, path: str) -> Any:
    """Build a dataclass from a table while rejecting unknown keys."""
    if not isinstance(data, dict):
        raise ConfigError(f"{path} must be a table")
    hints = get_type_hints(cls)
    known = {item.name for item in fields(cls)}
    for key in data:
        if key not in known:
            raise ConfigError(f"unknown configuration key {path}.{key}")
    values = {
        item.name: _coerce(data[item.name], hints[item.name], f"{path}.{item.name}")
        for item in fields(cls)
        if item.name in data
    }
    return cls(**values)


def parse_config(data: dict[str, Any]) -> Config:
    """Parse and validate a decoded TOML document."""
    normalized = _normalize_keys(data)
    config = _build(Config, normalized, "config")
    _validate_config(config)
    return config


def load_config(directory: Path) -> Config:
    """Load code-health.toml from the execution directory, or defaults."""
    path = directory / "code-health.toml"
    if not path.exists():
        return Config()
    try:
        with path.open("rb") as handle:
            data = tomllib.load(handle)
    except (OSError, tomllib.TOMLDecodeError) as error:
        raise ConfigError(f"{path}: {error}") from error
    return parse_config(data)
