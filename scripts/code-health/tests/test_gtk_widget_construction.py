"""GTK widget-construction findings and exclusions."""

from __future__ import annotations

from pathlib import Path

from code_health.checks.gtk_widget_construction import invoke
from code_health.core.config import Config, parse_config
from code_health.core.context import load_scan_context

from .support import gtk


def _config(**overrides: object) -> Config:
    """Build a config for the GTK widget-construction check."""
    return parse_config({"gtk-widget-construction": gtk(**overrides)})


def _scan(repo: Path, config: Config):
    """Scan a temporary repo with the GTK check."""
    return invoke(load_scan_context(repo, config))


def test_blocker_is_mapped_to_the_smallest_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert result.blockers[0].kind == "gtk-widget-construction"
    assert "build" in result.blockers[0].detail
    assert result.blockers[0].id.startswith("gtk-widget-construction|")


def test_allow_if_skips_the_whole_file(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "// template.defineClass\npub fn build() void {\n"
        "    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(**{"allow-if": "template.defineClass"}))

    assert result.blockers == []
    assert result.notes == []


def test_empty_exclude_excludes_nothing(tmp_path: Path) -> None:
    (tmp_path / "src" / "skip").mkdir(parents=True)
    (tmp_path / "src" / "skip" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(exclude=[]))

    assert len(result.blockers) == 1


def test_non_empty_exclude_skips_matching_files(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(exclude=["src/a.zig"]))

    assert result.blockers == []


def test_scope_limits_files(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    for name in ("a.zig", "b.zig"):
        (tmp_path / "src" / name).write_text(
            "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
            encoding="utf-8",
        )

    result = _scan(tmp_path, _config(scope=["src/a.zig"]))

    assert len(result.blockers) == 1
    assert "src/a.zig" in result.blockers[0].detail


def test_warning_is_a_candidate_and_does_not_block(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(severity="warning"))

    assert result.blockers == []
    assert len(result.candidates) == 1
    assert result.candidates[0].severity == "warning"
    assert result.candidates[0].state == "existing"


def test_top_level_call_uses_a_placeholder_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "const button = gtk.Button.new();\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert "<top-level>" in result.blockers[0].detail


def test_empty_scope_reports_a_note(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(scope=[]))

    assert result.blockers == []
    assert result.notes == ["scope matched no files"]
