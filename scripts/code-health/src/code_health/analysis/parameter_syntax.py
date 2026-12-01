"""Conservative parameter and call facts extracted from source syntax."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from tree_sitter_language_pack import get_parser  # pyright: ignore[reportMissingImports]

from code_health.analysis.metrics import language_of


@dataclass(slots=True, frozen=True)
class Parameter:
    """One fixed parameter with its explicit source type."""

    name: str
    type_name: str
    index: int
    variadic: bool = False
    keyword_only: bool = False
    has_default: bool = False


@dataclass(slots=True, frozen=True)
class Function:
    """One function declaration eligible for syntax-based checks."""

    path: str
    language: str
    name: str
    line: int
    parameters: tuple[Parameter, ...]
    node: Any


@dataclass(slots=True, frozen=True)
class Call:
    """One directly named call and its source arguments."""

    path: str
    language: str
    name: str
    line: int
    arguments: tuple[Any, ...]


def _text(node: Any) -> str:
    """Decode one Tree-sitter node."""
    return node.text.decode("utf-8", errors="replace")


def _field(node: Any, name: str) -> Any | None:
    """Read a named Tree-sitter field."""
    getter = getattr(node, "child_by_field_name", None)
    return getter(name) if callable(getter) else None


def _walk(node: Any):
    """Yield a node and all named descendants."""
    yield node
    for child in node.named_children:
        yield from _walk(child)


def _type_name(node: Any) -> str | None:
    """Return normalized source text for a type node."""
    type_node = _field(node, "type")
    if type_node is None:
        annotation = _field(node, "type_annotation")
        type_node = annotation.named_children[0] if annotation else None
    if type_node is None and node.type == "parameter":
        type_node = node.named_children[1] if len(node.named_children) > 1 else None
    if type_node is None:
        return None
    return " ".join(_text(type_node).lstrip(":").split())


def _python_parameters(node: Any) -> tuple[Parameter, ...]:
    """Extract typed Python parameters, including keyword-only markers."""
    parameters = _field(node, "parameters")
    if parameters is None:
        return ()
    result: list[Parameter] = []
    keyword_only = False
    index = 0
    for child in parameters.named_children:
        if child.type == "positional_separator":
            continue
        if child.type == "keyword_separator":
            keyword_only = True
            continue
        name_node = _field(child, "name")
        if name_node is None and child.type in {"identifier", "typed_parameter"}:
            name_node = child.named_children[0] if child.named_children else child
        is_variadic = child.type in {"list_splat_pattern", "dictionary_splat_pattern"}
        if name_node is None:
            index += 1
            continue
        type_name = _type_name(child)
        if type_name is not None:
            result.append(
                Parameter(
                    _text(name_node),
                    type_name,
                    index,
                    variadic=is_variadic,
                    keyword_only=keyword_only,
                    has_default="default" in child.type,
                )
            )
        index += 1
    return tuple(result)


def _ts_parameters(node: Any) -> tuple[Parameter, ...]:
    """Extract typed TypeScript, TSX, or JavaScript parameters."""
    parameters = _field(node, "parameters")
    if parameters is None:
        return ()
    result: list[Parameter] = []
    for index, child in enumerate(parameters.named_children):
        if child.type in {"rest_pattern", "rest_parameter", "optional_parameter"}:
            continue
        pattern = _field(child, "pattern") or child
        if pattern.type in {"object_pattern", "array_pattern"}:
            continue
        type_name = _type_name(child)
        if type_name is None:
            continue
        result.append(
            Parameter(
                _text(pattern),
                type_name,
                index,
                has_default=child.type == "optional_parameter",
            )
        )
    return tuple(result)


def _zig_parameters(node: Any) -> tuple[Parameter, ...]:
    """Extract typed Zig parameters from a function declaration."""
    parameters = _field(node, "parameters")
    if parameters is None:
        parameters = next(
            (child for child in node.named_children if child.type == "parameters"),
            None,
        )
    if parameters is None:
        return ()
    result: list[Parameter] = []
    for index, child in enumerate(parameters.named_children):
        if child.type != "parameter":
            continue
        name_node = child.named_children[0] if child.named_children else None
        type_name = _type_name(child)
        if name_node is None or type_name is None:
            continue
        name = _text(name_node)
        result.append(
            Parameter(
                name,
                type_name,
                index,
                variadic="anytype" in _text(child) or "..." in _text(child),
                keyword_only=False,
                has_default=False,
            )
        )
    return tuple(result)


def _function_name(node: Any) -> str | None:
    """Return a function declaration's identifier, when present."""
    name = _field(node, "name")
    return _text(name) if name is not None else None


def _is_external(node: Any, language: str) -> bool:
    """Skip declarations whose callers may be outside the scanned tree."""
    if language == "python":
        return node.parent is not None and node.parent.type == "decorated_definition"
    if language in {"ts", "tsx", "js"}:
        return node.parent is not None and node.parent.type == "export_statement"
    prefix = _text(node).lstrip()
    return prefix.startswith(("pub ", "export ", "extern ")) or "callconv(" in prefix


def _function_nodes(root: Any, language: str):
    """Yield internal function declarations for one source language."""
    targets = {
        "python": {"function_definition"},
        "ts": {"function_declaration", "method_definition"},
        "tsx": {"function_declaration", "method_definition"},
        "js": {"function_declaration", "method_definition"},
        "zig": {"function_declaration"},
    }.get(language, set())
    return (
        node
        for node in _walk(root)
        if node.type in targets and not _is_external(node, language)
    )


def _parameters(node: Any, language: str) -> tuple[Parameter, ...]:
    """Dispatch parameter extraction to the language-specific parser."""
    if language == "python":
        return _python_parameters(node)
    if language in {"ts", "tsx", "js"}:
        return _ts_parameters(node)
    if language == "zig":
        return _zig_parameters(node)
    return ()


def parse_functions(path: str, content: str) -> tuple[Any, tuple[Function, ...]]:
    """Parse one file and return its syntax tree and internal functions."""
    language = language_of(path)
    parser_name = {"ts": "typescript", "tsx": "tsx", "js": "javascript"}.get(
        language, language
    )
    tree = get_parser(parser_name).parse(content.encode("utf-8"))
    functions = tuple(
        Function(
            path=path,
            language=language,
            name=name,
            line=node.start_point[0] + 1,
            parameters=_parameters(node, language),
            node=node,
        )
        for node in _function_nodes(tree.root_node, language)
        if (name := _function_name(node)) is not None
    )
    return tree, functions


def _call_name(node: Any) -> str | None:
    """Return a bare identifier callee, excluding member calls."""
    function = _field(node, "function")
    if function is None or function.type != "identifier":
        return None
    return _text(function)


def parse_calls(path: str, tree: Any) -> tuple[Call, ...]:
    """Extract calls whose callee is a bare identifier."""
    language = language_of(path)
    result: list[Call] = []
    for node in _walk(tree.root_node):
        if node.type != "call" and node.type != "call_expression":
            continue
        name = _call_name(node)
        arguments = _field(node, "arguments")
        if name is None or arguments is None:
            continue
        result.append(
            Call(
                path=path,
                language=language,
                name=name,
                line=node.start_point[0] + 1,
                arguments=tuple(arguments.named_children),
            )
        )
    return tuple(result)


def supported(path: str) -> bool:
    """Return whether a path has a supported parameter syntax."""
    return language_of(path) in {"python", "ts", "tsx", "js", "zig"}


__all__ = [
    "Call",
    "Function",
    "Parameter",
    "parse_calls",
    "parse_functions",
    "supported",
]
