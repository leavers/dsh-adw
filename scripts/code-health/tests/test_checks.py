"""Smoke coverage for the migrated check modules."""

from __future__ import annotations

from pathlib import Path

from code_health.checks.comment_coverage import invoke as comment_coverage
from code_health.checks.dependency_direction import invoke as dependency_direction
from code_health.checks.directory_structure import invoke as directory_structure
from code_health.checks.duplication import invoke as duplication
from code_health.checks.parameter_sanity import invoke as parameter_sanity
from code_health.checks.readability import invoke as readability
from code_health.core.config import parse_config
from code_health.core.context import load_scan_context


def _context(repo: Path):
    """Load a full scan context with default limits."""
    return load_scan_context(repo, parse_config({}))


def _parameter_context(repo: Path):
    """Load a context covering the language fixtures."""
    return load_scan_context(
        repo,
        parse_config(
            {
                "parameter-sanity": {
                    "includes": ["src/**/*.py", "src/**/*.ts", "src/**/*.zig"]
                }
            }
        ),
    )


def test_parameter_sanity_reports_python_named_destinations(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.py").write_text(
        "def build(width: int, height: int, depth: int):\n"
        '    return {"width": width, "height": height, "depth": depth}\n',
        encoding="utf-8",
    )

    candidates = parameter_sanity(_parameter_context(tmp_path)).candidates

    assert len(candidates) == 1
    assert candidates[0].blocking
    assert "keyword-only" in candidates[0].detail


def test_parameter_sanity_reports_typescript_object_destinations(
    tmp_path: Path,
) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.ts").write_text(
        "function build(width: number, height: number, depth: number) {\n"
        "    return { width, height, depth };\n"
        "}\n",
        encoding="utf-8",
    )

    candidates = parameter_sanity(_parameter_context(tmp_path)).candidates

    assert len(candidates) == 1
    assert "options object" in candidates[0].detail


def test_parameter_sanity_reports_zig_struct_destinations(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.zig").write_text(
        "fn build(width: i32, height: i32, depth: i32) void {\n"
        "    const options = .{ .width = width, .height = height, .depth = depth };\n"
        "    _ = options;\n"
        "}\n",
        encoding="utf-8",
    )

    candidates = parameter_sanity(_parameter_context(tmp_path)).candidates

    assert len(candidates) == 1
    assert "options struct" in candidates[0].detail


def test_parameter_sanity_skips_symmetric_and_ambiguous_groups(
    tmp_path: Path,
) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.py").write_text(
        "def matches(left: int, middle: int, right: int):\n"
        "    return left == middle == right\n\n"
        "def arithmetic(a: int, b: int, c: int):\n"
        "    return a + b + c\n",
        encoding="utf-8",
    )

    assert parameter_sanity(_parameter_context(tmp_path)).candidates == []


def test_parameter_sanity_requires_three_parameters(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.py").write_text(
        "def connect(read_ms: int, write_ms: int):\n"
        '    return {"read_ms": read_ms, "write_ms": write_ms}\n',
        encoding="utf-8",
    )

    assert parameter_sanity(_parameter_context(tmp_path)).candidates == []


def _write_default_fixture(tmp_path: Path, calls: str) -> None:
    """Write a render function and its call-site fixture."""
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "sample.py").write_text(
        "def render(text: str, extreme: bool):\n"
        "    result = text\n"
        "    if extreme:\n"
        "        result = result.upper()\n"
        "    return result\n\n"
        f"{calls}",
        encoding="utf-8",
    )


def test_parameter_sanity_reports_repeated_default_value(tmp_path: Path) -> None:
    _write_default_fixture(tmp_path, 'render("a", False)\nrender("b", False)\n')

    candidates = parameter_sanity(_parameter_context(tmp_path)).candidates

    assert len(candidates) == 1
    assert "extreme" in candidates[0].detail


def test_parameter_sanity_accepts_python_keyword_literals(tmp_path: Path) -> None:
    _write_default_fixture(
        tmp_path,
        'render(text="a", extreme=False)\nrender(text="b", extreme=False)\n',
    )

    candidates = parameter_sanity(_parameter_context(tmp_path)).candidates

    assert len(candidates) == 1


def test_parameter_sanity_skips_mixed_default_calls(tmp_path: Path) -> None:
    _write_default_fixture(tmp_path, 'render("a", False)\nrender("b", True)\n')

    assert parameter_sanity(_parameter_context(tmp_path)).candidates == []


def test_readability_reports_long_function(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    body = "\n".join(f"    value_{index} = {index}" for index in range(90))
    (tmp_path / "src" / "a.py").write_text(f"def work():\n{body}\n", encoding="utf-8")

    candidates = readability(_context(tmp_path)).candidates

    assert any(c.category == "function-size" for c in candidates)


def test_comment_coverage_requires_python_docstring(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.py").write_text(
        "def work():\n    return 1\n", encoding="utf-8"
    )
    (tmp_path / "src" / "b.py").write_text(
        'def work():\n    """Do work."""\n    return 1\n', encoding="utf-8"
    )

    candidates = comment_coverage(_context(tmp_path)).candidates

    assert [c.path for c in candidates] == ["src/a.py"]


def test_comment_coverage_checks_zig_containers_and_members(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "good.zig").write_text(
        'const std = @import("std");\n'
        "/// Opaque handle.\n"
        "pub const Handle = opaque {};\n"
        "/// Padding-only C struct.\n"
        "pub const Raw = extern struct { _: u8 = 0 };\n"
        "/// Window widget.\n"
        "pub const Window = struct {\n"
        "    /// Private state.\n"
        "    const Private = struct {\n"
        "        /// Child stack.\n"
        "        stack: ?*u8 = null,\n"
        "        /// Type offset.\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    /// Mode enum.\n"
        "    const Mode = enum {\n"
        "        /// Idle state.\n"
        "        idle,\n"
        "    };\n"
        "    /// Parent type.\n"
        "    pub const Parent = u8;\n"
        "    /// Initializes state.\n"
        "    fn init() void {}\n"
        "};\n"
        'test "local helper" {\n'
        "    // Test-local helper uses plain comment.\n"
        "    const Local = struct {\n"
        "        /// Local field.\n"
        "        value: u8,\n"
        "    };\n"
        "    _ = Local{ .value = 1 };\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "bad.zig").write_text(
        "pub const First = struct {\n"
        "    const Private = struct {\n"
        "        value: u8,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "};\n"
        "pub const Second = union(enum) {\n"
        "    value: u8,\n"
        "    const Kind = enum { a };\n"
        "};\n",
        encoding="utf-8",
    )

    candidates = comment_coverage(_context(tmp_path)).candidates

    assert [(c.unit, c.detail) for c in candidates] == [
        ("First", "struct has no `///`"),
        ("First.Private", "struct has no `///`"),
        ("First.Private.value", "field has no `///`"),
        ("First.Private.offset", "member has no `///`"),
        ("Second", "union has no `///`"),
        ("Second.value", "field has no `///`"),
        ("Second.Kind", "enum has no `///`"),
        ("Second.Kind.a", "field has no `///`"),
    ]


def test_duplication_finds_cross_file_blocks(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    block = "\n".join(f"value_{index} = compute({index})" for index in range(6))
    (tmp_path / "src" / "a.py").write_text(block + "\n", encoding="utf-8")
    (tmp_path / "src" / "b.py").write_text(block + "\n", encoding="utf-8")

    candidates = duplication(_context(tmp_path)).candidates

    assert len(candidates) == 1
    assert candidates[0].path == "src/a.py"


def test_dependency_direction_reports_new_cycles(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.py").write_text("from .b import value\n", encoding="utf-8")
    (tmp_path / "src" / "b.py").write_text("from .a import value\n", encoding="utf-8")

    result = dependency_direction(_context(tmp_path))

    assert len(result.blockers) == 1
    assert "src/a.py" in result.blockers[0].detail


def test_readability_reports_long_scope(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    body = "\n".join(f"        value_{index} = {index}" for index in range(30))
    source = f"def work(flag):\n    if flag:\n{body}\n"
    (tmp_path / "src" / "a.py").write_text(source, encoding="utf-8")

    candidates = readability(_context(tmp_path)).candidates

    assert any(c.category == "scope-size" for c in candidates)


def test_readability_reports_cognitive_complexity(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    lines = ["def work(flag):", "    if flag:"]
    lines.extend(f"    {'    ' * index}if flag:" for index in range(1, 12))
    lines.append(f"    {'    ' * 12}return 1")
    (tmp_path / "src" / "a.py").write_text("\n".join(lines) + "\n", encoding="utf-8")

    candidates = readability(_context(tmp_path)).candidates

    assert any(c.category == "complexity" for c in candidates)


def test_readability_allows_nesting_at_limit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    at_limit = "\n".join(f"{'    ' * depth}if flag:" for depth in range(1, 4))
    over = "\n".join(f"{'    ' * depth}if flag:" for depth in range(1, 5))
    source = (
        f"def at_limit(flag):\n{at_limit}\n{'    ' * 4}return 1\n"
        f"def over(flag):\n{over}\n{'    ' * 5}return 1\n"
    )
    (tmp_path / "src" / "a.py").write_text(source, encoding="utf-8")

    candidates = readability(_context(tmp_path)).candidates

    nesting = [c for c in candidates if c.category == "nesting"]
    assert [c.unit for c in nesting] == ["over"]
    assert nesting[0].value == 4
    assert nesting[0].limit == 3


def test_readability_ignores_python_parameter_separators(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    source = (
        "class Sample:\n"
        "    def at_limit(self, a, b, *, flag):\n"
        "        return a\n"
        "    def positional(self, a, /, b, *, flag):\n"
        "        return a\n"
        "    def over(self, a, b, c, *, flag):\n"
        "        return a\n"
    )
    (tmp_path / "src" / "a.py").write_text(source, encoding="utf-8")

    candidates = readability(_context(tmp_path)).candidates

    parameters = [c for c in candidates if c.category == "parameters"]
    assert [c.unit for c in parameters] == ["over"]
    assert parameters[0].value == 5


def test_duplication_respects_markers(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    block = "\n".join(f"value_{index} = compute({index})" for index in range(6))
    marked = (
        f"# code-health-duplication-start\n{block}\n# code-health-duplication-end\n"
    )
    (tmp_path / "src" / "a.py").write_text(marked, encoding="utf-8")
    (tmp_path / "src" / "b.py").write_text(block + "\n", encoding="utf-8")

    assert duplication(_context(tmp_path)).candidates == []


def test_duplication_is_introduced_without_a_range(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    block = "\n".join(f"value_{index} = compute({index})" for index in range(6))
    (tmp_path / "src" / "a.py").write_text(block + "\n", encoding="utf-8")
    (tmp_path / "src" / "b.py").write_text(block + "\n", encoding="utf-8")

    candidates = duplication(_context(tmp_path)).candidates

    assert [candidate.state for candidate in candidates] == ["introduced"]


def test_duplication_keeps_language_families_separate(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    block = "\n".join(f"value_{index} = compute({index})" for index in range(6))
    (tmp_path / "src" / "a.py").write_text(block + "\n", encoding="utf-8")
    (tmp_path / "src" / "b.rs").write_text(block + "\n", encoding="utf-8")

    assert duplication(_context(tmp_path)).candidates == []


def test_duplication_ignores_zig_imports(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    imports = "\n".join(
        f'const mod{index} = @import("mod{index}");' for index in range(6)
    )
    for name in ("a.zig", "b.zig"):
        (tmp_path / "src" / name).write_text(imports + "\n", encoding="utf-8")

    assert duplication(_context(tmp_path)).candidates == []


def test_directory_structure_counts_typescript(tmp_path: Path) -> None:
    (tmp_path / "src" / "feature").mkdir(parents=True)
    (tmp_path / "src" / "feature" / "a.ts").write_text("export {};\n", encoding="utf-8")

    candidates = directory_structure(_context(tmp_path)).candidates

    assert [candidate.path for candidate in candidates] == ["src/feature"]


def test_dependency_direction_resolves_absolute_python_imports(tmp_path: Path) -> None:
    (tmp_path / "src" / "pkg").mkdir(parents=True)
    (tmp_path / "src" / "pkg" / "a.py").write_text(
        "from pkg.b import value\n", encoding="utf-8"
    )
    (tmp_path / "src" / "pkg" / "b.py").write_text(
        "from pkg.a import value\n", encoding="utf-8"
    )

    result = dependency_direction(_context(tmp_path))

    assert len(result.blockers) == 1


def test_readability_marks_unparsable_files_incomplete(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.py").write_text("def broken(\n", encoding="utf-8")

    result = readability(_context(tmp_path))

    assert result.coverage is not None
    assert result.coverage.missing == ["src/a.py"]


def test_code_growth_notes_missing_range(tmp_path: Path) -> None:
    from code_health.checks.code_growth import invoke as code_growth

    result = code_growth(_context(tmp_path))

    assert result.notes == ["requires --base or --head"]
