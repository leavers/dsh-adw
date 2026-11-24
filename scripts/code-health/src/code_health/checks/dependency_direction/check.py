"""Import-direction checks for supported source languages."""

from __future__ import annotations

import re
from dataclasses import dataclass

from code_health.analysis.metrics import language_of
from code_health.core.context import ScanContext
from code_health.core.models import Blocker, CheckResult
from code_health.paths.git import read_files_at
from code_health.paths.ignore import ignored_by_patterns

TS_IMPORT = re.compile(r"""(?:from\s+|require\(\s*|import\(\s*)["']([^"']+)["']""")
PY_FROM = re.compile(r"^\s*from\s+(\.*)([\w.]*)\s+import\s+", re.M)
PY_IMPORT = re.compile(r"^\s*import\s+([\w.]+)", re.M)
ZIG_IMPORT = re.compile(r"""@import\(\s*"([^"]+)"\s*\)""")
TS_EXTENSIONS = (".ts", ".tsx", ".js", ".mjs", ".cjs")


@dataclass(slots=True, frozen=True)
class Edge:
    """One resolved file dependency."""

    source: str
    target: str


def _join(directory: str, relative: str) -> str | None:
    """Join a repository-relative path, rejecting climbs past the root."""
    parts = [part for part in directory.split("/") if part]
    for part in relative.replace("\\", "/").split("/"):
        if part in {"", "."}:
            continue
        if part != "..":
            parts.append(part)
            continue
        if not parts:
            return None
        parts.pop()
    return "/".join(parts)


def _resolve_ts(source: str, specifier: str, known: set[str]) -> str | None:
    """Resolve one relative TS/JS specifier."""
    if not specifier.startswith("."):
        return None
    base = _join(source.rsplit("/", 1)[0] if "/" in source else "", specifier)
    if base is None:
        return None
    for candidate in (
        base,
        *(f"{base}{ext}" for ext in TS_EXTENSIONS),
        *(f"{base}/index{ext}" for ext in TS_EXTENSIONS),
    ):
        if candidate in known:
            return candidate
    return None


def _python_prefixes(source: str, dots: int, module: str) -> list[str | None]:
    """Return candidate module prefixes for one Python import."""
    directory = source.rsplit("/", 1)[0] if "/" in source else ""
    if dots:
        for _ in range(dots - 1):
            directory = directory.rsplit("/", 1)[0] if "/" in directory else ""
        prefix = _join(directory, module.replace(".", "/")) if module else directory
        return [prefix]
    parts = module.split(".") if module else []
    roots = [directory]
    while roots[-1]:
        roots.append(roots[-1].rsplit("/", 1)[0] if "/" in roots[-1] else "")
    return [_join(root, "/".join(parts)) for root in roots if parts]


def _known_module(prefix: str, known: set[str]) -> str | None:
    """Return a module file for one prefix, if it exists."""
    for candidate in (f"{prefix}.py", f"{prefix}/__init__.py"):
        if candidate in known:
            return candidate
    return None


def _resolve_python(source: str, dots: int, module: str, known: set[str]) -> str | None:
    """Resolve one Python import, relative or absolute."""
    for prefix in _python_prefixes(source, dots, module):
        if prefix is None:
            continue
        if (match := _known_module(prefix, known)) is not None:
            return match
    return None


def _resolve_zig(source: str, specifier: str, known: set[str]) -> str | None:
    """Resolve one Zig @import path against local and ancestor directories."""
    if not specifier.endswith(".zig"):
        return None
    directory = source.rsplit("/", 1)[0] if "/" in source else ""
    if specifier.startswith("."):
        candidate = _join(directory, specifier)
        return candidate if candidate in known else None
    while True:
        candidate = _join(directory, specifier)
        if candidate in known:
            return candidate
        if not directory:
            return None
        directory = directory.rsplit("/", 1)[0] if "/" in directory else ""


def _ts_edges(source: str, content: str, known: set[str]) -> list[Edge]:
    """Resolve TS/JS imports for one file."""
    return [
        Edge(source, target)
        for specifier in TS_IMPORT.findall(content)
        if (target := _resolve_ts(source, specifier, known))
    ]


def _python_edges(source: str, content: str, known: set[str]) -> list[Edge]:
    """Resolve Python imports for one file."""
    edges = [
        Edge(source, target)
        for dots, module in PY_FROM.findall(content)
        if (target := _resolve_python(source, len(dots), module, known))
    ]
    edges.extend(
        Edge(source, target)
        for module in PY_IMPORT.findall(content)
        if (target := _resolve_python(source, 0, module, known))
    )
    return edges


def _zig_edges(source: str, content: str, known: set[str]) -> list[Edge]:
    """Resolve Zig imports for one file."""
    return [
        Edge(source, target)
        for specifier in ZIG_IMPORT.findall(content)
        if (target := _resolve_zig(source, specifier, known))
    ]


def _language_edges(source: str, content: str, known: set[str]) -> list[Edge]:
    """Build dependency edges for one language."""
    language = language_of(source)
    if language in {"ts", "tsx", "js"}:
        return _ts_edges(source, content, known)
    if language == "python":
        return _python_edges(source, content, known)
    if language == "zig":
        return _zig_edges(source, content, known)
    return []


def _edges(contents: dict[str, str], known: set[str]) -> list[Edge]:
    """Build all dependency edges for a snapshot."""
    return [
        edge
        for source, content in contents.items()
        for edge in _language_edges(source, content, known)
    ]


def _cycles(edges: list[Edge]) -> list[list[str]]:
    """Return unique strongly connected components with at least two nodes."""
    adjacency: dict[str, set[str]] = {}
    for edge in edges:
        adjacency.setdefault(edge.source, set()).add(edge.target)
    index: dict[str, int] = {}
    low: dict[str, int] = {}
    stack: list[str] = []
    on_stack: set[str] = set()
    components: list[list[str]] = []
    counter = 0

    def visit(node: str) -> None:
        """Walk the subtree and record what the caller needs."""
        nonlocal counter
        index[node] = low[node] = counter
        counter += 1
        stack.append(node)
        on_stack.add(node)
        for target in adjacency.get(node, set()):
            if target not in index:
                visit(target)
                low[node] = min(low[node], low[target])
            elif target in on_stack:
                low[node] = min(low[node], index[target])
        if low[node] != index[node]:
            return
        component: list[str] = []
        while stack:
            item = stack.pop()
            on_stack.discard(item)
            component.append(item)
            if item == node:
                break
        if len(component) > 1:
            components.append(sorted(component))

    for node in adjacency:
        if node not in index:
            visit(node)
    return components


def _key(component: list[str]) -> str:
    """Canonical text for one cycle component."""
    return " -> ".join([*component, component[0]])


def invoke(context: ScanContext) -> CheckResult:
    """Report new import cycles against the base snapshot."""
    excludes = context.config.dependency_direction.excludes
    head_paths = [
        path for path in context.head_paths if not ignored_by_patterns(path, excludes)
    ]
    head_contents = read_files_at(context.repo, context.head_revision, head_paths)
    base_contents: dict[str, str] = {}
    if context.base_revision:
        base_paths = [
            path
            for path in context.base_paths
            if not ignored_by_patterns(path, excludes)
        ]
        base_contents = read_files_at(context.repo, context.base_revision, base_paths)
    head_cycles = _cycles(_edges(head_contents, set(head_paths)))
    base_cycles = {
        _key(component)
        for component in _cycles(_edges(base_contents, set(base_contents)))
    }
    ignored = set(context.config.dependency_direction.ignore_cycles)
    changed = {change.path for change in context.changes} if context.has_range else None
    blockers: list[Blocker] = []
    for component in head_cycles:
        text = _key(component)
        if changed is not None and not any(path in changed for path in component):
            continue
        if text in base_cycles or any(pattern in text for pattern in ignored):
            continue
        blockers.append(
            Blocker(
                id=f"dependency-cycle|{text}",
                kind="dependency-cycle",
                detail=f"cycle: {text}",
            )
        )
    return CheckResult(blockers=sorted(blockers, key=lambda blocker: blocker.id))


__all__ = ["invoke"]
