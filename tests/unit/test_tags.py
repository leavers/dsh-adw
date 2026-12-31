"""Validate pytest marker registry and tag coverage across `tests/`."""

from __future__ import annotations

import ast
import re
import tomllib
from pathlib import Path

import pytest

pytestmark = [
    pytest.mark.domain_infra,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]

ROOT = Path(__file__).resolve().parents[2]
TESTS_DIR = ROOT / "tests"
PYPROJECT = ROOT / "pyproject.toml"
REQUIRED_PREFIXES = ("domain_", "tier_", "focus_", "suite_")
FORBIDDEN_ENV_SKIP_TOKENS = (
    "is_flatpak",
    "GITHUB_ACTIONS",
    "GITHUB_JOB",
    "DSH_ADW_ARCHIVE_DIR",
    "xdg-desktop-portal-gnome",
)
# Helper decorators re-exported from `common.marks` that wrap `pytest.mark.*`.
MARKER_HELPERS = {"compositor", "sandbox", "requires"}
BUILTIN_MARKS = {
    "parametrize",
    "skip",
    "skipif",
    "xfail",
    "usefixtures",
    "filterwarnings",
}
BOOL_KEYWORDS = {"and", "or", "not"}


def _registered_markers() -> set[str]:
    data = tomllib.loads(PYPROJECT.read_text(encoding="utf-8"))
    raw = data["tool"]["pytest"]["ini_options"]["markers"]
    return {entry.split(":", 1)[0].split("(", 1)[0].strip() for entry in raw}


def _marker_name_from_expr(node: ast.expr) -> str | None:
    """Return marker name for `pytest.mark.foo`, `pytest.mark.foo(...)`, or helper."""
    target = node.func if isinstance(node, ast.Call) else node
    if isinstance(target, ast.Attribute) and isinstance(target.value, ast.Attribute):
        if (
            target.value.attr == "mark"
            and isinstance(target.value.value, ast.Name)
            and target.value.value.id == "pytest"
        ):
            return target.attr
    if isinstance(target, ast.Name) and target.id in MARKER_HELPERS:
        return target.id
    return None


def _pytestmark_value(stmt: ast.stmt) -> ast.expr | None:
    if isinstance(stmt, ast.Assign):
        if any(isinstance(t, ast.Name) and t.id == "pytestmark" for t in stmt.targets):
            return stmt.value
    elif (
        isinstance(stmt, ast.AnnAssign)
        and isinstance(stmt.target, ast.Name)
        and stmt.target.id == "pytestmark"
        and stmt.value is not None
    ):
        return stmt.value
    return None


def _markers_from_pytestmark(nodes: list[ast.stmt]) -> set[str]:
    found: set[str] = set()
    for stmt in nodes:
        value = _pytestmark_value(stmt)
        if value is None:
            continue
        items = value.elts if isinstance(value, (ast.List, ast.Tuple)) else [value]
        for item in items:
            name = _marker_name_from_expr(item)
            if name is not None:
                found.add(name)
    return found


def _decorator_markers(
    fn: ast.FunctionDef | ast.AsyncFunctionDef, inherited: set[str]
) -> set[str]:
    marks = set(inherited)
    for dec in fn.decorator_list:
        name = _marker_name_from_expr(dec)
        if name is not None:
            marks.add(name)
    return marks


def _class_test_markers(
    cls: ast.ClassDef, rel: Path, module_marks: set[str]
) -> list[tuple[str, set[str]]]:
    class_marks = module_marks | _markers_from_pytestmark(cls.body)
    found: list[tuple[str, set[str]]] = []
    for item in cls.body:
        if not isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        if item.name.startswith("test_"):
            marks = _decorator_markers(item, class_marks)
            found.append((f"{rel}::{cls.name}.{item.name}", marks))
    return found


def _collect_test_markers(path: Path) -> list[tuple[str, set[str]]]:
    tree = ast.parse(path.read_text(encoding="utf-8"), filename=str(path))
    rel = path.relative_to(ROOT)
    module_marks = _markers_from_pytestmark(tree.body)
    results: list[tuple[str, set[str]]] = []

    for stmt in tree.body:
        if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if stmt.name.startswith("test_"):
                marks = _decorator_markers(stmt, module_marks)
                results.append((f"{rel}::{stmt.name}", marks))
        elif isinstance(stmt, ast.ClassDef) and stmt.name.startswith("Test"):
            results.extend(_class_test_markers(stmt, rel, module_marks))
    return results


def _check_test_markers(nodeid: str, marks: set[str], allowed: set[str]) -> list[str]:
    issues: list[str] = []
    unknown = sorted(marks - allowed)
    if unknown:
        issues.append(f"{nodeid}: unregistered markers {unknown}")
    for prefix in REQUIRED_PREFIXES:
        if not any(m.startswith(prefix) for m in marks):
            issues.append(f"{nodeid}: missing {prefix}* marker")
    return issues


def _is_skip_call(node: ast.AST) -> bool:
    return (
        isinstance(node, ast.Call)
        and isinstance(node.func, ast.Attribute)
        and node.func.attr in {"skip", "skipif"}
    )


def _matched_tokens(text: str) -> list[str]:
    return [tok for tok in FORBIDDEN_ENV_SKIP_TOKENS if tok in text]


def _find_env_skips(rel: Path, source: str) -> list[str]:
    issues: list[str] = []
    tree = ast.parse(source, filename=str(rel))
    for node in ast.walk(tree):
        if _is_skip_call(node):
            snippet = ast.get_source_segment(source, node) or ""
            for token in _matched_tokens(snippet):
                issues.append(
                    f"{rel}:{node.lineno}: env-based skip referencing {token}"
                )
        if isinstance(node, ast.If) and any(
            _is_skip_call(child) for child in ast.walk(ast.Module(node.body, []))
        ):
            cond = ast.get_source_segment(source, node.test) or ""
            for token in _matched_tokens(cond):
                issues.append(
                    f"{rel}:{node.lineno}: env-based skip condition referencing {token}"
                )
    return issues


def _marker_expr_tokens(expr: str) -> set[str]:
    return {
        tok
        for tok in re.findall(r"[A-Za-z_][A-Za-z0-9_]*", expr)
        if tok not in BOOL_KEYWORDS
    }


def _extract_marker_exprs(text: str) -> list[str]:
    """Extract literal pytest `-m`, YAML `marker:`, and `marker_expr=` expressions."""
    patterns = (
        r'-m\s+(?:"([^"]+)"|\'([^\']+)\'|([A-Za-z0-9_$]+))',
        r'"-m",\s*"([^"]+)"',
        r'^\s*marker:\s*"?([^"\n]+)"?\s*$',
        r'marker_expr="([^"]+)"',
    )
    exprs: list[str] = []
    for pattern in patterns:
        for match in re.finditer(pattern, text, re.MULTILINE):
            value = next(g for g in match.groups() if g is not None).strip()
            # Skip variable placeholders and `python -m pytest` invocations.
            if "$" in value or value == "pytest":
                continue
            exprs.append(value)
    return exprs


def test_every_test_has_registered_tags_and_required_dimensions() -> None:
    """Every `test_*` under `tests/` uses registered markers and all 4 dimensions."""
    allowed = _registered_markers() | BUILTIN_MARKS
    test_files = sorted(TESTS_DIR.rglob("test_*.py"))
    assert test_files, "expected test_*.py files under tests/"

    problems: list[str] = []
    seen = 0
    for path in test_files:
        for nodeid, marks in _collect_test_markers(path):
            seen += 1
            problems.extend(_check_test_markers(nodeid, marks, allowed))

    assert seen > 0
    assert not problems, "\n".join(problems)


def test_no_legacy_ci_guards_or_env_skips() -> None:
    """Tests must not import `ci_guards`, use `@ci_config`, or skip on CI/env checks."""
    self_path = Path(__file__).resolve()
    problems: list[str] = []
    for path in sorted(TESTS_DIR.rglob("*.py")):
        if path.resolve() == self_path:
            continue
        source = path.read_text(encoding="utf-8")
        rel = path.relative_to(ROOT)
        if "ci_guards" in source or "@ci_config" in source:
            problems.append(f"{rel}: leftover ci_guards / @ci_config reference")
        problems.extend(_find_env_skips(rel, source))

    assert not problems, "\n".join(problems)


def test_workflow_marker_expressions_are_registered() -> None:
    """Any `-m` marker expression in CI workflows or `smoke.sh` uses valid markers."""
    registered = _registered_markers()
    targets = [
        ROOT / ".github/workflows/checks.yml",
        ROOT / ".github/workflows/release-verify.yml",
        ROOT / "scripts/ci/smoke.sh",
        ROOT / "scripts/just/src/just/common/matrix_test.py",
    ]
    problems: list[str] = []
    for path in targets:
        text = path.read_text(encoding="utf-8")
        for expr in _extract_marker_exprs(text):
            unknown = sorted(_marker_expr_tokens(expr) - registered)
            if unknown:
                rel = path.relative_to(ROOT)
                problems.append(f"{rel}: unknown markers {unknown} in -m {expr!r}")

    assert not problems, "\n".join(problems)
