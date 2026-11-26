"""Documentation-comment declarations for supported languages."""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any

from tree_sitter_language_pack import get_parser  # pyright: ignore[reportMissingImports]

DOC_TARGETS = {
    "python": {"function_definition", "class_definition"},
    "zig": {"function_declaration"},
    "ts": {
        "function_declaration",
        "class_declaration",
        "interface_declaration",
        "type_alias_declaration",
        "enum_declaration",
    },
    "tsx": {
        "function_declaration",
        "class_declaration",
        "interface_declaration",
        "type_alias_declaration",
        "enum_declaration",
    },
    "js": {
        "function_declaration",
        "class_declaration",
        "method_definition",
    },
}


ZIG_CONTAINERS = {
    "struct_declaration": "struct",
    "enum_declaration": "enum",
    "union_declaration": "union",
    "opaque_declaration": "opaque",
}


@dataclass(slots=True)
class Declaration:
    """One declaration that must carry a documentation comment."""

    name: str
    identity: str
    kind: str
    start_line: int
    documented: bool


@dataclass(slots=True)
class _ZigScope:
    """Traversal context for extracting Zig declarations."""

    names: tuple[str, ...] = ()
    in_container: bool = False
    in_block: bool = False


def _name(node: Any) -> str | None:
    """Return a declaration's name field, if present."""
    getter = getattr(node, "child_by_field_name", None)
    if not callable(getter):
        return None
    child = getter("name")
    return (
        child.text.decode("utf-8", errors="replace")  # pyright: ignore[reportAttributeAccessIssue]
        if child
        else None
    )


def _documented(node: Any, language: str) -> bool:
    """Return whether a declaration carries its language's doc comment."""
    if language == "python":
        body = getattr(node, "child_by_field_name", lambda _: None)("body")
        first = body.named_children[0] if body and body.named_children else None
        if first is None:
            return False
        if first.type == "string":
            return True
        return bool(
            first.type == "expression_statement"
            and first.named_children
            and first.named_children[0].type == "string"
        )
    anchor = node
    previous = getattr(anchor, "prev_named_sibling", None)
    while previous is None:
        anchor = getattr(anchor, "parent", None)
        if anchor is None or anchor.type != "export_statement":
            return False
        previous = getattr(anchor, "prev_named_sibling", None)
    if previous.type not in {"comment", "line_comment"}:
        return False
    text = previous.text.decode("utf-8", errors="replace").lstrip()
    if language in {"ts", "tsx", "js", "typescript", "javascript"}:
        return text.startswith("/**")
    return text.startswith("///")


def _zig_identifier(node: Any) -> str | None:
    """Return the first identifier text inside a Zig declaration node."""
    for child in node.named_children:
        if child.type == "identifier":
            return child.text.decode("utf-8", errors="replace")
    return None


def _zig_container_rhs(node: Any) -> tuple[Any, str] | tuple[None, None]:
    """Return a Zig variable declaration's container node and kind if present."""
    for child in node.named_children:
        kind = ZIG_CONTAINERS.get(child.type)
        if kind is not None:
            return child, kind
    return None, None


def _zig_documented(node: Any, allow_line: bool = False) -> bool:
    """Return whether a Zig declaration carries `///` (or `//` inside a block)."""
    previous = getattr(node, "prev_named_sibling", None)
    if previous is None or previous.type not in {"comment", "line_comment"}:
        return False
    text = previous.text.decode("utf-8", errors="replace").lstrip()
    if text.startswith("///"):
        return True
    return allow_line and text.startswith("//") and not text.startswith("//!")


def _zig_add(
    found: list[Declaration],
    kind: str,
    qname: str,
    meta: tuple[int, bool],
) -> None:
    """Append one Zig declaration record."""
    start_line, documented = meta
    found.append(
        Declaration(
            name=qname,
            identity=f"{kind}:{qname}",
            kind=kind,
            start_line=start_line,
            documented=documented,
        )
    )


def _zig_visit_children(
    node: Any,
    state: _ZigScope,
    found: list[Declaration],
) -> None:
    """Recurse into non-container Zig child nodes."""
    next_block = node.type == "block" or state.in_block
    for child in node.named_children:
        _zig_visit(child, _ZigScope(state.names, False, next_block), found)


def _zig_visit(node: Any, state: _ZigScope, found: list[Declaration]) -> None:
    """Collect Zig functions, containers, fields, and container member vars."""
    if node.type == "function_declaration":
        name = _zig_identifier(node)
        next_names = (*state.names, name) if name else state.names
        if name:
            qname = ".".join(next_names)
            _zig_add(
                found,
                "function",
                qname,
                (node.start_point[0] + 1, _zig_documented(node, state.in_block)),
            )
        for child in node.named_children:
            _zig_visit(child, _ZigScope(next_names, False, state.in_block), found)
        return
    if node.type == "container_field" and state.in_container:
        name = _zig_identifier(node)
        if name and name != "_":
            qname = ".".join((*state.names, name))
            _zig_add(
                found,
                "field",
                qname,
                (node.start_point[0] + 1, _zig_documented(node)),
            )
        return
    if node.type == "variable_declaration":
        _zig_visit_var(node, state, found)
        return
    if node.type in ZIG_CONTAINERS:
        for member in node.named_children:
            _zig_visit(member, _ZigScope(state.names, True, False), found)
        return
    _zig_visit_children(node, state, found)


def _zig_visit_var(node: Any, state: _ZigScope, found: list[Declaration]) -> None:
    """Extract a Zig container type or container-level member declaration."""
    name = _zig_identifier(node)
    container, ckind = _zig_container_rhs(node)
    if name and container is not None and ckind is not None:
        next_names = (*state.names, name)
        _zig_add(
            found,
            ckind,
            ".".join(next_names),
            (node.start_point[0] + 1, _zig_documented(node, state.in_block)),
        )
        for member in container.named_children:
            _zig_visit(member, _ZigScope(next_names, True, False), found)
        return
    if name and state.in_container:
        _zig_add(
            found,
            "member",
            ".".join((*state.names, name)),
            (node.start_point[0] + 1, _zig_documented(node)),
        )
    next_names = (*state.names, name) if name else state.names
    for child in node.named_children:
        _zig_visit(child, _ZigScope(next_names, False, state.in_block), found)


def declarations(content: str, language: str) -> list[Declaration]:
    """Return documentation declarations found in one source file."""
    targets = DOC_TARGETS.get(language)
    if not targets:
        return []
    parser_language = {"ts": "typescript", "js": "javascript"}.get(language, language)
    tree = get_parser(parser_language).parse(content.encode("utf-8"))
    found: list[Declaration] = []
    if language == "zig":
        _zig_visit(tree.root_node, _ZigScope(), found)
        return found

    def visit(node: Any, parent: Any = None) -> None:
        """Walk the subtree and record what the caller needs."""
        if node.type in targets:
            if (
                node.type == "function_definition"
                and parent is not None
                and parent.type == "block"
                and getattr(parent, "parent", None) is not None
                and parent.parent.type == "class_definition"
            ):
                return
            name = _name(node)
            if name:
                kind = node.type.replace("_declaration", "").replace("_definition", "")
                found.append(
                    Declaration(
                        name=name,
                        identity=f"{kind}:{name}",
                        kind=kind,
                        start_line=node.start_point[0] + 1,
                        documented=_documented(node, language),
                    )
                )
        for child in node.named_children:
            visit(child, node)

    visit(tree.root_node)
    return found


__all__ = ["Declaration", "declarations"]
