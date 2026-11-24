"""Zig call expressions used by the GTK widget-construction check."""

from __future__ import annotations

from typing import Any

from tree_sitter_language_pack import (  # pyright: ignore[reportMissingImports]
    get_parser,
)


def _callee(node: Any) -> str | None:
    """Return the called function name when the node exposes one."""
    function = node.child_by_field_name("function")
    if function is None or function.text is None:
        return None
    return function.text.decode("utf-8", errors="replace")


def zig_callees(content: str) -> list[tuple[str, int]]:
    """Return `(callee, 1-based line)` for every Zig call expression."""
    parser = get_parser("zig")
    tree = parser.parse(content.encode("utf-8"))
    found: list[tuple[str, int]] = []
    stack = [tree.root_node]
    while stack:
        node = stack.pop()
        if node.type == "call_expression" and (name := _callee(node)) is not None:
            found.append((name, node.start_point[0] + 1))
        stack.extend(reversed(node.children))
    return found
