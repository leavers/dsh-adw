"""Conservative checks for positional parameter and default-value design."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from code_health.analysis.parameter_syntax import (
    Call,
    Function,
    Parameter,
    _field,
    _text,
    _walk,
    parse_calls,
    parse_functions,
    supported,
)
from code_health.core.config import Config
from code_health.core.context import ScanContext
from code_health.core.models import Candidate, CheckResult, Coverage, candidate_id
from code_health.paths.git import read_at
from code_health.paths.ignore import ignored_by_patterns


@dataclass(slots=True, frozen=True)
class ParsedFile:
    """Parsed source facts for one path."""

    path: str
    tree: Any
    functions: tuple[Function, ...]
    calls: tuple[Call, ...]


def _pattern_matches(path: str, patterns: list[str]) -> bool:
    """Return whether a path matches at least one configured glob."""
    return any(ignored_by_patterns(path, [pattern]) for pattern in patterns)


def _in_scope(path: str, config: Config) -> bool:
    """Return whether a declaration path is in the explicit internal scope."""
    limits = config.parameter_sanity
    return _pattern_matches(path, limits.includes) and not ignored_by_patterns(
        path, limits.excludes
    )


def _parse_files(context: ScanContext) -> tuple[list[ParsedFile], Coverage]:
    """Parse scoped declarations and all supported call sites."""
    config = context.config
    paths = [path for path in context.all_head_paths if supported(path)]
    parsed: list[ParsedFile] = []
    coverage = Coverage()
    for path in paths:
        if ignored_by_patterns(path, config.common.excludes):
            continue
        content = read_at(context.repo, context.head_revision, path)
        if content is None:
            continue
        tree, functions = parse_functions(path, content)
        calls = parse_calls(path, tree)
        scoped = _in_scope(path, config)
        if scoped:
            language = functions[0].language if functions else path.rsplit(".", 1)[-1]
            bucket = coverage.languages.setdefault(language, {"files": 0, "missing": 0})
            bucket["files"] += 1
            if tree.root_node.has_error and functions:
                bucket["missing"] += 1
                coverage.missing.append(path)
        if scoped:
            parsed.append(ParsedFile(path, tree, functions, calls))
        elif calls:
            parsed.append(ParsedFile(path, tree, (), calls))
    return parsed, coverage


def _body(function: Function) -> Any | None:
    """Return a function body node."""
    return _field(function.node, "body")


def _literal(node: Any, language: str) -> str | None:
    """Return a normalized simple literal, or None for unknown expressions."""
    text = _text(node).strip()
    if language == "python":
        if text in {"True", "False", "None"} or text.lstrip("-").isdigit():
            return text.lower()
        if len(text) >= 2 and text[0] in "'\"" and text[-1] == text[0]:
            return text
    elif language in {"ts", "tsx", "js"}:
        if text in {"true", "false", "null"} or text.lstrip("-").isdigit():
            return text
        if len(text) >= 2 and text[0] in "'\"`" and text[-1] == text[0]:
            return text
    elif language == "zig":
        if text in {"true", "false", "null"} or text.lstrip("-").isdigit():
            return text
        if len(text) >= 2 and text[0] == '"' and text[-1] == '"':
            return text
    return None


def _name(node: Any) -> str:
    """Return the source identifier text."""
    return _text(node).strip()


def _contains_identifier(node: Any, name: str) -> list[Any]:
    """Return identifier nodes with an exact name."""
    return [
        item
        for item in _walk(node)
        if item.type in {"identifier", "field_identifier"} and _name(item) == name
    ]


def _pair_destination(node: Any, parameter: Parameter) -> str | None:
    """Return a dictionary or object key receiving a parameter."""
    value = _field(node, "value")
    key = _field(node, "key")
    if value is None or key is None or _text(value) != parameter.name:
        return None
    return _text(key).strip("'\"")


def _assignment_destination(node: Any, parameter: Parameter) -> str | None:
    """Return a struct field receiving a parameter in an assignment."""
    right = _field(node, "right")
    left = _field(node, "left")
    if right is None or left is None or _text(right) != parameter.name:
        return None
    if left.type == "field_expression" and left.named_children:
        return _text(left.named_children[0])
    member = _field(left, "member")
    return _text(member) if member is not None else None


def _shorthand_destination(node: Any, parameter: Parameter) -> str | None:
    """Return a shorthand object property receiving a parameter."""
    return parameter.name if _text(node) == parameter.name else None


_DESTINATION_HANDLERS = {
    "pair": _pair_destination,
    "assignment_expression": _assignment_destination,
    "shorthand_property_identifier": _shorthand_destination,
}


def _destination_names(function: Function, parameter: Parameter) -> set[str]:
    """Find direct object, dictionary, or struct fields receiving a parameter."""
    body = _body(function)
    if body is None:
        return set()
    names = {
        destination
        for node in _walk(body)
        if (handler := _DESTINATION_HANDLERS.get(node.type)) is not None
        if (destination := handler(node, parameter)) is not None
    }
    return names


def _same_type_candidates(
    function: Function,
) -> list[tuple[tuple[Parameter, ...], set[str]]]:
    """Return same-type groups with distinct direct named destinations."""
    groups: dict[str, list[Parameter]] = {}
    for parameter in function.parameters:
        if (
            parameter.variadic
            or parameter.keyword_only
            or parameter.has_default
            or parameter.name in {"self", "this", "_"}
        ):
            continue
        groups.setdefault(parameter.type_name, []).append(parameter)
    result: list[tuple[tuple[Parameter, ...], set[str]]] = []
    for parameters in groups.values():
        if len(parameters) < 3:
            continue
        destinations = {
            parameter.name: _destination_names(function, parameter)
            for parameter in parameters
        }
        flattened = [name for values in destinations.values() for name in values]
        if all(destinations.values()) and len(set(flattened)) == len(flattened):
            result.append((tuple(parameters), set(flattened)))
    return result


def _parameter_type_is_defaultable(parameter: Parameter, language: str) -> bool:
    """Return whether the language type has a simple default literal."""
    type_name = parameter.type_name
    if language == "python":
        return type_name in {"bool", "int", "str"}
    if language in {"ts", "tsx", "js"}:
        return type_name in {"boolean", "number", "string"}
    return (
        type_name == "bool"
        or type_name.startswith(("u", "i"))
        or type_name == "[]const u8"
    )


def _condition_uses_parameter(condition: Any, parameter: Parameter) -> bool:
    """Return whether a guard directly refers to one parameter."""
    return bool(_contains_identifier(condition, parameter.name))


def _branch_body(if_node: Any) -> Any | None:
    """Return the consequence block or statement."""
    return _field(if_node, "consequence") or _field(if_node, "body")


def _has_else(if_node: Any) -> bool:
    """Return whether a guard has an alternate branch."""
    return _field(if_node, "alternative") is not None or any(
        child.type == "else_clause" for child in if_node.named_children
    )


def _statement_count(node: Any | None) -> int:
    """Count direct logical statements in a body."""
    if node is None:
        return 0
    if node.type in {"block", "statement_block", "block_expression"}:
        nested = _field(node, "body") or node
        return len(nested.named_children)
    return 1


def _guard_for(function: Function, parameter: Parameter) -> Any | None:
    """Find the only small if guard that uses a parameter."""
    body = _body(function)
    if body is None:
        return None
    uses = _contains_identifier(body, parameter.name)
    guards = []
    for node in _walk(body):
        if node.type != "if_statement":
            continue
        condition = _field(node, "condition")
        if condition is not None and _condition_uses_parameter(condition, parameter):
            guards.append(node)
    if len(guards) != 1 or len(uses) != 1:
        return None
    guard = guards[0]
    if _has_else(guard):
        return None
    branch = _branch_body(guard)
    if _statement_count(branch) > 3:
        return None
    if _statement_count(body) == 0 or _statement_count(branch) * 2 >= _statement_count(
        body
    ):
        return None
    return guard


def _call_argument(call: Call, parameter: Parameter) -> Any | None:
    """Return one positional or Python keyword argument."""
    positional = 0
    for argument in call.arguments:
        if call.language == "python" and argument.type == "keyword_argument":
            name = _field(argument, "name")
            if name is not None and _text(name) == parameter.name:
                return _field(argument, "value")
            continue
        if positional == parameter.index:
            return argument
        positional += 1
    return None


def _default_value(
    function: Function,
    parameter: Parameter,
    calls: list[Call],
    declaration_count: int,
) -> str | None:
    """Return a common literal passed at every known direct call site."""
    if declaration_count != 1:
        return None
    matching = [
        call
        for call in calls
        if call.name == function.name and call.language == function.language
    ]
    if len(matching) < 2:
        return None
    values: list[str] = []
    for call in matching:
        argument = _call_argument(call, parameter)
        if argument is None:
            return None
        value = _literal(argument, call.language)
        if value is None:
            return None
        values.append(value)
    return values[0] if len(set(values)) == 1 else None


def _same_type_candidate(
    function: Function,
    parameters: tuple[Parameter, ...],
    destinations: set[str],
) -> Candidate:
    """Build one same-type blocking candidate."""
    names = ", ".join(parameter.name for parameter in parameters)
    type_name = parameters[0].type_name
    suggestion = {
        "python": "keyword-only parameters",
        "ts": "one options object",
        "tsx": "one options object",
        "js": "one options object",
        "zig": "one options struct",
    }[function.language]
    detail = (
        f"{names} share type {type_name!r} and flow to distinct named destinations "
        f"({', '.join(sorted(destinations))}); use {suggestion}"
    )
    return Candidate(
        id=candidate_id("parameter-sanity", function.path, f"{function.name}:{names}"),
        category="parameter-sanity",
        path=function.path,
        value=len(parameters),
        limit=2,
        state="existing",
        detail=detail,
        unit=f"{function.name}:{function.line}",
        blocking=True,
    )


def _default_candidate(
    function: Function, parameter: Parameter, value: str
) -> Candidate:
    """Build one default-value blocking candidate."""
    detail = (
        f"{parameter.name}: {parameter.type_name} only guards a small special case; "
        f"all resolved calls pass {value}, so put it in one options value "
        "with that default"
    )
    return Candidate(
        id=candidate_id(
            "parameter-sanity", function.path, f"{function.name}:{parameter.name}"
        ),
        category="parameter-sanity",
        path=function.path,
        value=1,
        limit=0,
        state="existing",
        detail=detail,
        unit=f"{function.name}:{function.line}",
        blocking=True,
    )


def invoke(context: ScanContext) -> CheckResult:
    """Check scoped functions for confusing positions and repeated options."""
    parsed, coverage = _parse_files(context)
    declarations = [function for item in parsed for function in item.functions]
    calls = [call for item in parsed for call in item.calls]
    declaration_counts: dict[tuple[str, str], int] = {}
    for function in declarations:
        key = (function.language, function.name)
        declaration_counts[key] = declaration_counts.get(key, 0) + 1
    candidates: list[Candidate] = []
    for function in declarations:
        for parameters, destinations in _same_type_candidates(function):
            candidates.append(_same_type_candidate(function, parameters, destinations))
        for parameter in function.parameters:
            if parameter.has_default or not _parameter_type_is_defaultable(
                parameter, function.language
            ):
                continue
            if _guard_for(function, parameter) is None:
                continue
            value = _default_value(
                function,
                parameter,
                calls,
                declaration_counts[(function.language, function.name)],
            )
            if value is not None:
                candidates.append(_default_candidate(function, parameter, value))
    return CheckResult(candidates=candidates, coverage=coverage)


__all__ = ["invoke"]
