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


@dataclass(slots=True)
class Declaration:
    """One declaration that must carry a documentation comment."""

    name: str
    identity: str
    kind: str
    start_line: int
    documented: bool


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


def declarations(content: str, language: str) -> list[Declaration]:
    """Return documentation declarations found in one source file."""
    targets = DOC_TARGETS.get(language)
    if not targets:
        return []
    parser_language = {"ts": "typescript", "js": "javascript"}.get(language, language)
    tree = get_parser(parser_language).parse(content.encode("utf-8"))
    found: list[Declaration] = []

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
