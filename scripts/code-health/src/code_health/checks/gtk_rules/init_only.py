"""Detect template child handles whose only proven entry is instance init."""

from __future__ import annotations

import re
from typing import Any

from code_health.checks.gtk_rules import zig_nodes
from code_health.checks.gtk_rules.types import Finding, ZigClass

_WIDGET_HANDLE_TYPE_RE = re.compile(r"^(?:\?\*|\*)(?:gtk|adw)\.[A-Za-z0-9_]+$")


def _function_name(node: Any, source: bytes) -> str | None:
    """Return a direct function declaration name."""
    ident = zig_nodes._child_by_type(node, "identifier")
    return zig_nodes._text(ident, source) if ident is not None else None


def _local_call_name(node: Any, source: bytes, function_names: set[str]) -> str | None:
    """Return a class-local function called with a directly resolvable receiver."""
    function = node.child_by_field_name("function")
    if function is None:
        return None
    if function.type == "identifier":
        name = zig_nodes._text(function, source)
        return name if name in function_names else None
    if function.type != "field_expression":
        return None
    members = [child for child in function.children if child.is_named]
    if len(members) < 2 or members[-1].type != "identifier":
        return None
    receiver = zig_nodes._text(members[0], source)
    name = zig_nodes._text(members[-1], source)
    if receiver != "self" or name not in function_names:
        return None
    return name


def _addressed_local_names(
    struct_node: Any, source: bytes, function_names: set[str]
) -> set[str]:
    """Return local functions passed as function pointers."""
    found: set[str] = set()
    for node in zig_nodes._walk_nodes(struct_node):
        if node.type != "unary_expression":
            continue
        if not zig_nodes._text(node, source).lstrip().startswith("&"):
            continue
        raw = zig_nodes._text(node, source).lstrip()[1:].strip()
        name = raw.rsplit(".", 1)[-1]
        if name in function_names:
            found.add(name)
    return found


def _function_nodes(struct_node: Any, source: bytes) -> dict[str, Any]:
    """Return direct function declarations keyed by their names."""
    found: dict[str, Any] = {}
    for node in zig_nodes._children_by_type(struct_node, "function_declaration"):
        if (name := _function_name(node, source)) is not None:
            found[name] = node
    return found


def _call_graph(functions: dict[str, Any], source: bytes) -> dict[str, set[str]]:
    """Build edges for direct calls between functions in one class."""
    names = set(functions)
    graph = {name: set() for name in names}
    for name, function in functions.items():
        block = zig_nodes._child_by_type(function, "block")
        if block is None:
            continue
        for node in zig_nodes._walk_nodes(block):
            if node.type != "call_expression":
                continue
            if (callee := _local_call_name(node, source, names)) is not None:
                graph[name].add(callee)
    return graph


def _closure(graph: dict[str, set[str]], roots: set[str]) -> set[str]:
    """Return functions reachable from roots through direct local calls."""
    found: set[str] = set()
    pending = list(roots)
    while pending:
        name = pending.pop()
        if name in found or name not in graph:
            continue
        found.add(name)
        pending.extend(graph[name] - found)
    return found


def _used_fields(function: Any, source: bytes, state_names: set[str]) -> set[str]:
    """Collect Private fields referenced by one function, including unpacked aliases."""
    block = zig_nodes._child_by_type(function, "block")
    if block is None:
        return set()
    bindings, declaration_bytes, rhs_bytes = zig_nodes._collect_fn_bindings(
        block, source, state_names
    )
    found: set[str] = set()
    for node in zig_nodes._walk_nodes(block):
        if node.type == "field_expression" and node.start_byte not in rhs_bytes:
            field_name = zig_nodes._field_member_name(node, source)
            if field_name in state_names:
                found.add(field_name)
        elif node.type == "identifier" and node.start_byte not in declaration_bytes:
            if (field_name := bindings.get(zig_nodes._text(node, source))) is not None:
                found.add(field_name)
    return found


def _init_only_fields(
    struct_node: Any, source: bytes, cls: ZigClass
) -> list[tuple[str, int]]:
    """Return widget fields used only through the instance-init call graph."""
    functions = _function_nodes(struct_node, source)
    if "init" not in functions:
        return []
    graph = _call_graph(functions, source)
    init_reachable = _closure(graph, {"init"})
    external_roots: set[str] = set()
    external_roots.update(
        name
        for name in _addressed_local_names(struct_node, source, set(functions))
        if name != "init"
    )
    external_roots.update(
        name
        for name, node in functions.items()
        if zig_nodes._child_by_type(node, "pub") is not None and name != "init"
    )
    externally_reachable = _closure(graph, external_roots)
    state_names = {name for name, _, _ in cls.state_fields}
    state_lines = {name: line for name, _, line in cls.state_fields}
    child_names = {name for name, _ in cls.template_children}
    fields_by_function = {
        name: _used_fields(function, source, state_names)
        for name, function in functions.items()
    }
    found: list[tuple[str, int]] = []
    for field_name, field_type, _ in cls.state_fields:
        if field_name not in child_names or not _WIDGET_HANDLE_TYPE_RE.fullmatch(
            field_type
        ):
            continue
        users = {
            function_name
            for function_name, fields in fields_by_function.items()
            if field_name in fields
        }
        if not users or not users <= init_reachable:
            continue
        if any(name != "init" and name in externally_reachable for name in users):
            continue
        found.append((field_name, state_lines[field_name]))
    return found


def init_only_findings(struct_node: Any, source: bytes, cls: ZigClass) -> list[Finding]:
    """Flag template child fields that can be replaced by init-local handles."""
    return [
        Finding(
            name=f"{cls.name}.Private.{field_name}",
            line=line,
            rule_id="init-only-template-child",
            severity="blocker",
            unit=cls.name,
            canonical=(
                f"Remove `{field_name}` from `{cls.name}.Private` and its template "
                "binding; keep the template child as a local in `init` or its "
                "init-only helper."
            ),
        )
        for field_name, line in _init_only_fields(struct_node, source, cls)
    ]
