"""Tree-sitter metrics and function units."""

from __future__ import annotations

import hashlib
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from tree_sitter_language_pack import (  # pyright: ignore[reportMissingImports]
    ProcessConfig,
    get_parser,
    process,
)

LANGUAGES = {
    ".ts": "ts",
    ".tsx": "tsx",
    ".mts": "ts",
    ".cts": "ts",
    ".js": "js",
    ".jsx": "js",
    ".mjs": "js",
    ".cjs": "js",
    ".py": "python",
    ".zig": "zig",
    ".rs": "rust",
    ".sh": "bash",
    ".bash": "bash",
    ".ps1": "powershell",
    ".md": "markdown",
}


@dataclass(slots=True)
class Unit:
    """One function-like unit extracted from a parsed file."""

    name: str
    kind: str
    start_line: int
    end_line: int
    code_lines: int
    code_lines_own: int
    params: int | None = None
    nesting: int | None = None
    cognitive: int | None = None


@dataclass(slots=True)
class Scope:
    """One control-flow branch with its body size."""

    kind: str
    start_line: int
    end_line: int
    body_lines: int
    unit: str


@dataclass(slots=True)
class FileMetrics:
    """Metrics shared by every syntax-aware check."""

    path: str
    language: str
    sha256: str
    total_lines: int
    blank_lines: int
    units: list[Unit] = field(default_factory=list)
    scopes: list[Scope] = field(default_factory=list)
    coverage: dict[str, str] = field(default_factory=dict)
    parse_error: str | None = None


def language_of(path: str) -> str:
    """Return the language name used by tree-sitter-language-pack."""
    suffix = Path(path).suffix.lower()
    return LANGUAGES.get(suffix, "other")


TS_UNITS = {
    "function_declaration",
    "function_expression",
    "arrow_function",
    "method_definition",
}
TS_CONTROLS = {
    "if_statement",
    "for_statement",
    "for_in_statement",
    "while_statement",
    "do_statement",
    "switch_statement",
    "try_statement",
}
PARSER_NAMES = {"ts": "typescript", "js": "javascript"}
UNIT_TYPES = {
    "ts": TS_UNITS,
    "tsx": TS_UNITS,
    "js": TS_UNITS,
    "python": {"function_definition"},
    "zig": {"function_declaration"},
    "rust": {"function_item"},
}
CONTROL_TYPES = {
    "ts": TS_CONTROLS,
    "tsx": TS_CONTROLS,
    "js": TS_CONTROLS,
    "python": {
        "if_statement",
        "for_statement",
        "while_statement",
        "try_statement",
        "match_statement",
    },
    "zig": {
        "if_statement",
        "while_statement",
        "for_statement",
        "switch_expression",
    },
    "rust": {
        "if_expression",
        "loop_expression",
        "while_expression",
        "for_expression",
        "match_expression",
    },
}


def _walk(node: Any):
    """Yield every named node in a tree-sitter subtree."""
    yield node
    for child in node.named_children:
        yield from _walk(child)


def _code_lines(lines: list[str], start: int, end: int) -> set[int]:
    """Return one-based line numbers with code, excluding comments."""
    result: set[int] = set()
    in_block = False
    for number in range(start, end + 1):
        text = lines[number - 1].strip()
        if not text:
            continue
        if in_block:
            in_block = "*/" not in text
            continue
        if text.startswith(("//", "///", "#")):
            continue
        if text.startswith("/*"):
            in_block = "*/" not in text
            continue
        result.add(number)
    return result


def _node_params(node: Any) -> int | None:
    """Count declared parameters when the grammar exposes them."""
    params = node.child_by_field_name("parameters")
    if params is None:
        return None
    separators = {"keyword_separator", "positional_separator"}
    # Python's bare * and / delimit parameters; they are not parameters.
    return sum(1 for child in params.named_children if child.type not in separators)


def _node_nesting(node: Any, controls: set[str], units: set[str]) -> int:
    """Return the deepest control nesting inside one unit node."""
    deepest = 0

    def visit(current: Any, depth: int) -> None:
        """Walk the subtree and record what the caller needs."""
        nonlocal deepest
        for child in current.named_children:
            if child.type in units:
                continue
            nxt = depth + 1 if child.type in controls else depth
            deepest = max(deepest, nxt)
            visit(child, nxt)

    visit(node, 0)
    return deepest


def _cognitive(node: Any, controls: set[str], units: set[str]) -> int:
    """Approximate cognitive complexity from nested control flow."""

    def visit(current: Any, depth: int) -> int:
        """Walk the subtree and accumulate weighted controls."""
        score = 0
        for child in current.named_children:
            if child.type in units:
                continue
            weight = 1 + depth if child.type in controls else 0
            score += weight + visit(child, depth + (1 if child.type in controls else 0))
        return score

    return visit(node, 0)


def _body(node: Any, *names: str) -> Any | None:
    """Return the first present child field among ``names``."""
    for name in names:
        child = node.child_by_field_name(name)
        if child is not None:
            return child
    return None


def _case_bodies(node: Any) -> list[Any]:
    """Return the bodies of switch cases or match arms."""
    body = _body(node, "body")
    if body is None:
        return []
    return [
        child
        for child in body.named_children
        if child.type in {"switch_case", "switch_default", "case_clause", "match_arm"}
    ]


def _scope_bodies(node: Any, language: str) -> list[tuple[str, Any]]:
    """Return ``(kind, body)`` pairs for one control node."""
    kind = node.type
    if kind in {"if_statement", "if_expression"}:
        return [("if", body) for body in [_body(node, "consequence")] if body]
    if kind in {
        "for_statement",
        "for_in_statement",
        "while_statement",
        "do_statement",
        "loop_expression",
        "while_expression",
        "for_expression",
    }:
        return [("loop", body) for body in [_body(node, "body")] if body]
    if kind == "try_statement":
        bodies = [_body(node, "body"), _body(node, "finalizer")]
        bodies.extend(
            child for child in node.named_children if child.type.endswith("handler")
        )
        return [("handler", body) for body in bodies if body is not None]
    if kind in {
        "switch_statement",
        "switch_expression",
        "match_statement",
        "match_expression",
    }:
        return [("switch", body) for body in _case_bodies(node)]
    if language == "python" and kind == "except_clause":
        return [("handler", body) for body in [_body(node, "body")] if body]
    return []


def _scope_entry(
    kind: str, body: Any, lines: list[str], spans: list[tuple[int, int, str]]
) -> Scope | None:
    """Build one scope when its body belongs to a measured unit."""
    start = body.start_point[0] + 1
    end = body.end_point[0] + 1
    unit = next(
        (
            name
            for unit_start, unit_end, name in spans
            if unit_start <= start <= unit_end
        ),
        None,
    )
    if unit is None:
        return None
    return Scope(
        kind=kind,
        start_line=start,
        end_line=end,
        body_lines=len(_code_lines(lines, start, end)),
        unit=unit,
    )


def _collect_scopes(
    root: Any, lines: list[str], units: list[Unit], language: str
) -> list[Scope]:
    """Collect control-flow scopes attributed to the enclosing unit."""
    spans = [(unit.start_line, unit.end_line, unit.name) for unit in units]
    return [
        scope
        for node in _walk(root)
        for kind, body in _scope_bodies(node, language)
        if (scope := _scope_entry(kind, body, lines, spans)) is not None
    ]


@dataclass(slots=True)
class AnnotationContext:
    """Shared lookup tables used while annotating units."""

    lines: list[str]
    spans: list[tuple[int, int]]
    controls: set[str]
    unit_types: set[str]


def _annotate_unit(unit: Unit, node: Any, data: AnnotationContext) -> None:
    """Fill one unit's parameters, nesting and code-line counts."""
    code = _code_lines(data.lines, unit.start_line, unit.end_line)
    nested = [
        (start, end)
        for start, end in data.spans
        if start >= unit.start_line
        and end <= unit.end_line
        and (start > unit.start_line or end < unit.end_line)
    ]
    unit.code_lines = len(code)
    unit.code_lines_own = sum(
        1 for line in code if not any(start <= line <= end for start, end in nested)
    )
    unit.params = _node_params(node)
    unit.nesting = _node_nesting(node, data.controls, data.unit_types)
    unit.cognitive = _cognitive(node, data.controls, data.unit_types)


def _annotate(units: list[Unit], content: str, language: str) -> list[Scope]:
    """Fill parameters, nesting and real code-line counts from the AST."""
    parser = get_parser(PARSER_NAMES.get(language, language))
    tree = parser.parse(content.encode("utf-8"))
    nodes = list(_walk(tree.root_node))
    lines = content.splitlines()
    unit_types = UNIT_TYPES.get(language, set())
    controls = CONTROL_TYPES.get(language, set())
    data = AnnotationContext(
        lines=lines,
        spans=[(unit.start_line, unit.end_line) for unit in units],
        controls=controls,
        unit_types=unit_types,
    )
    for unit in units:
        node = next(
            (
                candidate
                for candidate in nodes
                if candidate.type in unit_types
                and candidate.start_point[0] + 1 == unit.start_line
                and candidate.end_point[0] + 1 == unit.end_line
            ),
            None,
        )
        if node is not None:
            _annotate_unit(unit, node, data)
    return _collect_scopes(tree.root_node, lines, units, language)


def _units(items: list[Any], units: list[Unit]) -> None:
    """Collect function and method spans from a structure tree."""
    for item in items:
        kind = str(item.kind)
        span = item.span
        if kind in ("Function", "Method") and span is not None:
            start = span.start_line + 1
            end = span.end_line + 1
            units.append(
                Unit(
                    name=item.name or "<anonymous>",
                    kind=kind.lower(),
                    start_line=start,
                    end_line=end,
                    code_lines=end - start + 1,
                    code_lines_own=end - start + 1,
                )
            )
        if item.children:
            _units(item.children, units)


def _manual_metrics(
    path: str, content: str, language: str, error: str | None = None
) -> FileMetrics:
    """Return the fallback metrics used when a file cannot be parsed."""
    digest = hashlib.sha256(content.encode("utf-8")).hexdigest()
    total = content.count("\n") + (0 if content.endswith("\n") else 1)
    blank = sum(1 for line in content.splitlines() if not line.strip())
    return FileMetrics(
        path=path,
        language=language,
        sha256=digest,
        total_lines=total,
        blank_lines=blank,
        coverage={"function-size": "manual"},
        parse_error=error,
    )


def measure_file(path: str, content: str, language: str) -> FileMetrics:
    """Parse one file and return its metrics, or a manual-coverage fallback."""
    digest = hashlib.sha256(content.encode("utf-8")).hexdigest()
    total = content.count("\n") + (0 if content.endswith("\n") else 1)
    blank = sum(1 for line in content.splitlines() if not line.strip())
    if language == "other":
        return _manual_metrics(path, content, language)
    try:
        result = process(
            content,
            ProcessConfig(
                language=PARSER_NAMES.get(language, language),
                structure=True,
                imports=True,
                exports=True,
                comments=True,
                symbols=True,
                diagnostics=True,
            ),
        )
    except Exception as error:  # noqa: BLE001 - reported as manual coverage
        return _manual_metrics(path, content, language, str(error))
    units: list[Unit] = []
    scopes: list[Scope] = []
    _units(result.structure, units)
    annotation_error: str | None = None
    try:
        scopes = _annotate(units, content, language)
    except Exception as error:  # noqa: BLE001 - reported as incomplete coverage
        annotation_error = f"annotation failed: {error}"
    parse_error = (
        f"{result.metrics.error_count} parse error(s)"
        if result.metrics and result.metrics.error_count
        else annotation_error
    )
    return FileMetrics(
        path=path,
        language=language,
        sha256=digest,
        total_lines=result.metrics.total_lines if result.metrics else total,
        blank_lines=result.metrics.blank_lines if result.metrics else blank,
        units=units,
        scopes=scopes,
        coverage={"function-size": "full"},
        parse_error=parse_error,
    )
