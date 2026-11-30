"""Low-level Tree-sitter helpers shared by the Zig GTK checks."""

from __future__ import annotations

from collections.abc import Iterator
from typing import Any


def _text(node: Any, source: bytes) -> str:
    """Decode one AST node slice as UTF-8."""
    return source[node.start_byte : node.end_byte].decode("utf-8", errors="replace")


def _child_by_type(node: Any, node_type: str) -> Any | None:
    """Return the first direct child matching node_type."""
    for child in node.children:
        if child.type == node_type:
            return child
    return None


def _children_by_type(node: Any, node_type: str) -> list[Any]:
    """Return all direct children matching node_type."""
    return [child for child in node.children if child.type == node_type]


def _walk_nodes(root: Any) -> Iterator[Any]:
    """Yield every AST node in pre-order traversal."""
    stack = [root]
    while stack:
        node = stack.pop()
        yield node
        stack.extend(reversed(node.children))


def _var_parts(var_node: Any, source: bytes) -> tuple[str | None, Any | None]:
    """Extract `(name, rhs_node)` from a Zig variable_declaration."""
    ident = _child_by_type(var_node, "identifier")
    if ident is None:
        return None, None
    seen_eq = False
    for child in var_node.children:
        if child.type == "=":
            seen_eq = True
        elif seen_eq and child.is_named:
            return _text(ident, source), child
    return _text(ident, source), None


def _field_member_name(node: Any, source: bytes) -> str | None:
    """Return the member name accessed by a `field_expression`, if any."""
    if node.type != "field_expression":
        return None
    named = [child for child in node.children if child.is_named]
    if len(named) >= 2 and named[-1].type == "identifier":
        return _text(named[-1], source)
    return None


def _rhs_field_expression(rhs: Any) -> Any | None:
    """Unwrap `expr.field` or `expr.field orelse ...` on a variable RHS."""
    if rhs.type == "field_expression":
        return rhs
    if rhs.type == "binary_expression":
        if any(child.type == "orelse" for child in rhs.children):
            named = [child for child in rhs.children if child.is_named]
            if named and named[0].type == "field_expression":
                return named[0]
    return None


def _if_payload_binding(if_node: Any, source: bytes) -> tuple[Any, str] | None:
    """Extract `(condition_field_expr, payload_var)` from `if (x.f) |v|`."""
    cond = next(
        (c for c in if_node.children if c.type == "field_expression"),
        None,
    )
    payload = _child_by_type(if_node, "payload")
    if cond is None or payload is None:
        return None
    ident = _child_by_type(payload, "identifier")
    if ident is None:
        return None
    return cond, _text(ident, source)


def _node_field_binding(
    node: Any, source: bytes, state_names: set[str]
) -> tuple[str, str, int, int] | None:
    """Extract `(var_name, field_name, ident_byte, field_byte)` from one AST node."""
    if node.type == "variable_declaration":
        ident = _child_by_type(node, "identifier")
        _, rhs = _var_parts(node, source)
        field_node = _rhs_field_expression(rhs) if rhs is not None else None
        if ident is None or field_node is None:
            return None
        var_name = _text(ident, source)
        field_name = _field_member_name(field_node, source)
        if var_name == "_" or field_name not in state_names:
            return None
        return var_name, field_name, ident.start_byte, field_node.start_byte

    if node.type == "if_statement":
        parsed = _if_payload_binding(node, source)
        if parsed is None:
            return None
        cond_node, var_name = parsed
        field_name = _field_member_name(cond_node, source)
        if field_name not in state_names:
            return None
        payload = _child_by_type(node, "payload")
        ident = _child_by_type(payload, "identifier")
        ident_byte = ident.start_byte if ident is not None else -1
        return var_name, field_name, ident_byte, cond_node.start_byte

    return None


def _collect_fn_bindings(
    block: Any,
    source: bytes,
    state_names: set[str],
) -> tuple[dict[str, str], set[int], set[int]]:
    """Collect `(var -> field)` bindings and declaration/RHS spans in a block."""
    var_to_field: dict[str, str] = {}
    decl_ident_bytes: set[int] = set()
    rhs_field_bytes: set[int] = set()
    for node in _walk_nodes(block):
        if binding := _node_field_binding(node, source, state_names):
            var_name, field_name, ident_byte, field_byte = binding
            var_to_field[var_name] = field_name
            if ident_byte >= 0:
                decl_ident_bytes.add(ident_byte)
            rhs_field_bytes.add(field_byte)
    return var_to_field, decl_ident_bytes, rhs_field_bytes
