"""Detect template child handles that only mirror a bindable widget property."""

from __future__ import annotations

import re
from dataclasses import dataclass
from typing import Any

from code_health.checks.gtk_rules.types import FieldCalls, Finding, ZigClass
from code_health.checks.gtk_rules.zig_nodes import (
    _child_by_type,
    _children_by_type,
    _collect_fn_bindings,
    _field_member_name,
    _text,
    _walk_nodes,
)

_WIDGET_FIELD_TYPE_RE = re.compile(r"^\?\*(?:gtk|adw)\.[A-Za-z0-9_]+$")
_MIRROR_SETTER_RE = re.compile(
    r"^(?:gtk|adw)\.[A-Z][A-Za-z0-9_]*\.(set[A-Z][A-Za-z0-9_]*)$"
)

# Placement setters move a widget in the tree; they are layout, not a value.
_STRUCTURAL_PROPERTIES = frozenset(
    {
        "child",
        "content",
        "parent",
        "next-sibling",
        "prev-sibling",
        "start-child",
        "end-child",
        "top-bar",
        "bottom-bar",
    }
)


def _unwrap_single_arg(node: Any) -> Any:
    """Strip `.?` and parentheses from a call argument node."""
    cur = node
    while cur.type in ("null_coercion_expression", "parenthesized_expression"):
        named = [child for child in cur.children if child.is_named]
        if len(named) != 1:
            break
        cur = named[0]
    return cur


def _mirrored_property(setter: str) -> str:
    """Derive the GObject property name from a setter callee name."""
    match = _MIRROR_SETTER_RE.match(setter)
    assert match is not None
    camel = match.group(1)[3:]
    return re.sub(r"(?<!^)(?=[A-Z])", "-", camel).lower()


def _camel(prop: str) -> str:
    """Convert a GObject property name back to its setter suffix."""
    return "".join(part[:1].upper() + part[1:] for part in prop.split("-"))


def _mirror_setter_target(
    callee: str, arguments: Any, source: bytes, bindings: dict[str, str]
) -> tuple[str, str] | None:
    """Return `(field, property)` when the call sets a property on a handle."""
    if not _MIRROR_SETTER_RE.match(callee):
        return None
    args = [child for child in arguments.children if child.is_named]
    if not args:
        return None
    first = _unwrap_single_arg(args[0])
    if first.type == "field_expression":
        field_name = _field_member_name(first, source)
    elif first.type == "identifier":
        field_name = bindings.get(_text(first, source))
    else:
        field_name = None
    if field_name is None:
        return None
    prop = _mirrored_property(callee)
    return None if prop in _STRUCTURAL_PROPERTIES else (field_name, prop)


def _referenced_fields(
    node: Any, source: bytes, state_names: set[str], bindings: dict[str, str]
) -> set[str]:
    """Collect Private fields referenced anywhere inside a subtree."""
    found: set[str] = set()
    for child in _walk_nodes(node):
        if child.type == "field_expression":
            name = _field_member_name(child, source)
            if name in state_names:
                found.add(name)
        elif child.type == "identifier":
            name = bindings.get(_text(child, source))
            if name is not None:
                found.add(name)
    return found


@dataclass(slots=True)
class _MirrorScan:
    """Per-block state for collecting handle-field usage."""

    source: bytes
    state_names: set[str]
    bindings: dict[str, str]
    decl_bytes: set[int]
    rhs_bytes: set[int]
    calls: dict[str, FieldCalls]

    def _note_other(self, field_name: str, callee: str) -> None:
        """Record one use that disqualifies a field from being a mirror."""
        self.calls.setdefault(field_name, FieldCalls()).other_uses.append(callee)

    def record_call(self, node: Any) -> None:
        """Record a call as either a mirror setter or a disqualifying use."""
        fn_node = node.child_by_field_name("function")
        arguments = node.child_by_field_name("arguments")
        if fn_node is None or arguments is None:
            return
        callee = _text(fn_node, self.source)
        target = _mirror_setter_target(callee, arguments, self.source, self.bindings)
        if target is not None:
            field_name, prop = target
            self.calls.setdefault(field_name, FieldCalls()).setters.append(prop)
            return
        if _MIRROR_SETTER_RE.match(callee):
            return
        # `handle.append(x)` and `C.private(self).f.?.show()` are method calls.
        names = _referenced_fields(
            arguments, self.source, self.state_names, self.bindings
        )
        names |= _referenced_fields(
            fn_node, self.source, self.state_names, self.bindings
        )
        for field_name in names:
            self._note_other(field_name, callee)

    def record_stray_field(self, node: Any) -> None:
        """Record a field read that is neither a call nor an unpack value."""
        if node.type != "field_expression" or node.start_byte in self.rhs_bytes:
            return
        parent_type = node.parent.type if node.parent is not None else ""
        if parent_type in (
            "call_expression",
            "null_coercion_expression",
            "field_expression",
        ):
            return
        field_name = _field_member_name(node, self.source)
        if field_name in self.state_names:
            self._note_other(field_name, "value")

    def record_stray_alias(self, node: Any) -> None:
        """Record an unpacked alias used for anything other than an argument."""
        if node.type != "identifier" or node.start_byte in self.decl_bytes:
            return
        parent_type = node.parent.type if node.parent is not None else ""
        if parent_type in ("arguments", "field_expression"):
            return
        field_name = self.bindings.get(_text(node, self.source))
        if field_name is not None:
            self._note_other(field_name, "value")


def collect_field_calls(
    struct_node: Any, source: bytes, state_names: set[str]
) -> dict[str, FieldCalls]:
    """Collect setter calls and disqualifying uses for every Private field."""
    calls: dict[str, FieldCalls] = {}
    for fn_node in _children_by_type(struct_node, "function_declaration"):
        block = _child_by_type(fn_node, "block")
        if block is None:
            continue
        bindings, decl_bytes, rhs_bytes = _collect_fn_bindings(
            block, source, state_names
        )
        scan = _MirrorScan(source, state_names, bindings, decl_bytes, rhs_bytes, calls)
        for node in _walk_nodes(block):
            if node.type == "call_expression":
                scan.record_call(node)
            else:
                scan.record_stray_field(node)
                scan.record_stray_alias(node)
    return calls


@dataclass(slots=True)
class _Mirror:
    """One template child handle judged against the mirror criterion."""

    field_name: str
    line: int
    prop: str


def _mirrors(struct_node: Any, source: bytes, cls: ZigClass) -> list[_Mirror]:
    """Return every Private field that has the mirror shape."""
    state_names = {name for name, _, _ in cls.state_fields}
    if not state_names:
        return []
    state_types = {name: type_text for name, type_text, _ in cls.state_fields}
    children = dict(cls.template_children)
    found: list[_Mirror] = []
    for field_name, calls in collect_field_calls(
        struct_node, source, state_names
    ).items():
        if field_name not in children:
            continue
        if not _WIDGET_FIELD_TYPE_RE.match(state_types.get(field_name, "")):
            continue
        props = set(calls.setters)
        if len(props) != 1 or calls.other_uses:
            continue
        found.append(_Mirror(field_name, children[field_name], props.pop()))
    return found


def mirror_findings(struct_node: Any, source: bytes, cls: ZigClass) -> list[Finding]:
    """Flag template children whose only use is one property-setting call."""
    return [
        Finding(
            name=f"{cls.name}.Private.{mirror.field_name}",
            line=mirror.line,
            rule_id="mirrored-child-field",
            severity="blocker",
            unit=cls.name,
            canonical=(
                f"Remove `{mirror.field_name}` from `{cls.name}.Private` and "
                f"`template_children`; bind the widget's `{mirror.prop}` from a "
                f"property instead of calling `set{_camel(mirror.prop)}`."
            ),
        )
        for mirror in _mirrors(struct_node, source, cls)
    ]
