"""CLI parsing, rendering and exit codes."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Literal, cast

import pytest

from code_health.cli import _selected_dimensions, main, parse_args
from code_health.core.context import ScanContext
from code_health.core.models import (
    Blocker,
    Candidate,
    CheckResult,
    Coverage,
    State,
)
from code_health.core.report import Report, exit_code, render_human


def test_parse_defaults_to_check() -> None:
    assert parse_args([]).command == "check"


def test_parse_directory_positional() -> None:
    options = parse_args(["."])
    assert options.command == "check"
    assert options.path == Path(".")


def test_parse_check_and_path() -> None:
    options = parse_args(["gtk-rules", "../repo"])
    assert options.command == "gtk-rules"
    assert options.path == Path("../repo")


def test_check_rejects_a_third_positional() -> None:
    assert main(["gtk-rules", ".", "extra"]) == 2


def test_help_prints_dimensions(capsys) -> None:
    assert main(["--help"]) == 0
    output = capsys.readouterr().out
    assert "gtk-rules" in output
    assert "readability" in output


def test_unknown_command_exits_two(capsys) -> None:
    assert main(["nope"]) == 2
    assert "unknown check" in capsys.readouterr().err


def test_json_report_contains_every_dimension(
    tmp_path: Path, monkeypatch, capsys
) -> None:
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("CODE_HEALTH_SERIAL", raising=False)
    (tmp_path / "sample.py").write_text("x = 1\n", encoding="utf-8")

    assert main(["--format", "json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["command"] == "check"
    assert len(report["dimensions"]) == 8
    assert report["status"] == "complete"


def test_parallel_matches_serial_and_preserves_order(
    tmp_path: Path, monkeypatch, capsys
) -> None:
    monkeypatch.chdir(tmp_path)
    (tmp_path / "sample.py").write_text("x = 1\n", encoding="utf-8")
    monkeypatch.delenv("CODE_HEALTH_SERIAL", raising=False)

    assert main(["--format", "json"]) == 0
    parallel = json.loads(capsys.readouterr().out)
    monkeypatch.setenv("CODE_HEALTH_SERIAL", "1")
    assert main(["--format", "json"]) == 0
    serial = json.loads(capsys.readouterr().out)

    assert list(parallel["dimensions"]) == list(serial["dimensions"])
    assert parallel["dimensions"] == serial["dimensions"]


def test_metrics_limits_dimensions(tmp_path: Path, monkeypatch, capsys) -> None:
    monkeypatch.chdir(tmp_path)
    assert main(["--metrics", "gtk-rules", "--format", "json"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert list(report["dimensions"]) == ["gtk-rules"]


def test_metrics_deduplicates_and_rejects_unknown(capsys) -> None:
    options = parse_args(["--metrics", "readability", "--metrics", "readability"])
    assert _selected_dimensions(options) == ("readability",)
    assert main(["--metrics", "nope"]) == 2
    assert "unknown check nope" in capsys.readouterr().err


def test_dimensions_are_discovered_in_order() -> None:
    from code_health.dimensions import DIMENSION_DESCRIPTIONS, DIMENSIONS

    assert DIMENSIONS[:3] == (
        "readability",
        "parameter-sanity",
        "comment-coverage",
    )
    assert "gtk-rules" in DIMENSIONS
    assert set(DIMENSIONS) <= set(DIMENSION_DESCRIPTIONS)


def test_metrics_is_rejected_for_a_single_dimension(capsys) -> None:
    assert main(["readability", "--metrics", "readability"]) == 2
    assert "--metrics" in capsys.readouterr().err


def test_format_is_validated(capsys) -> None:
    assert main(["--format", "yaml"]) == 2
    assert "--format" in capsys.readouterr().err


def test_clean_run_prints_success_banner(tmp_path: Path, monkeypatch, capsys) -> None:
    monkeypatch.chdir(tmp_path)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")
    assert main([]) == 0
    assert capsys.readouterr().out == "All checks passed!\n"


def test_clean_run_uses_green_on_tty(tmp_path: Path, monkeypatch, capsys) -> None:
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("NO_COLOR", raising=False)
    monkeypatch.setattr("sys.stdout.isatty", lambda: True)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")
    assert main([]) == 0
    assert capsys.readouterr().out == "\x1b[1;32mAll checks passed!\x1b[0m\n"

    monkeypatch.setenv("NO_COLOR", "1")
    assert main([]) == 0
    assert capsys.readouterr().out == "All checks passed!\n"


def test_output_writes_a_file(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.chdir(tmp_path)
    output = tmp_path / "report.txt"
    assert main(["--output", str(output)]) == 0
    assert output.read_text(encoding="utf-8") == ""


def _report(result: CheckResult) -> Report:
    return Report(
        command="check",
        repo=".",
        range_mode="full",
        base=None,
        head=None,
        status="complete",
        dimensions={"gtk-rules": result},
    )


def _candidate(state: State, severity: Literal["warning"] | None = None) -> Candidate:
    """Build one candidate with the fields the report tests need."""
    return Candidate(
        id="c",
        category="gtk-rules",
        path="a.zig",
        value=1,
        limit=0,
        state=state,
        detail="detail",
        severity=severity,
    )


def test_existing_candidate_does_not_fail() -> None:
    candidate = _candidate("existing")
    assert exit_code(_report(CheckResult(candidates=[candidate]))) == 0


def test_introduced_candidate_fails() -> None:
    candidate = _candidate("introduced")
    assert exit_code(_report(CheckResult(candidates=[candidate]))) == 1


def test_blocker_fails() -> None:
    blocker = Blocker(id="b", kind="gtk-rules", detail="detail")
    assert exit_code(_report(CheckResult(blockers=[blocker]))) == 1


def test_blocking_existing_candidate_fails() -> None:
    candidate = Candidate(
        id="c",
        category="parameter-sanity",
        path="a.py",
        value=3,
        limit=2,
        state="existing",
        detail="detail",
        blocking=True,
    )
    assert exit_code(_report(CheckResult(candidates=[candidate]))) == 1


def test_incomplete_coverage_exits_four() -> None:
    result = CheckResult(coverage=Coverage(missing=["a.zig"]))
    report = _report(result)
    report.status = "incomplete"
    assert exit_code(report) == 4


def test_warning_is_rendered_as_warning() -> None:
    candidate = _candidate("existing", "warning")
    assert "[warning]" in render_human(_report(CheckResult(candidates=[candidate])))


def test_clean_report_renders_nothing() -> None:
    assert render_human(_report(CheckResult())) == ""


def test_notes_without_findings_render_nothing() -> None:
    result = CheckResult(notes=["requires --base or --head"])
    assert render_human(_report(result)) == ""


def test_incomplete_coverage_is_still_rendered() -> None:
    result = CheckResult(
        notes=["parse failed: a.zig"],
        coverage=Coverage(missing=["a.zig"]),
    )
    text = render_human(_report(result))
    assert "gtk-rules" in text
    assert "incomplete parse coverage: a.zig" in text
    assert "no findings" not in text


def test_missing_target_directory_exits_two(tmp_path: Path) -> None:
    assert main(["check", str(tmp_path / "missing")]) == 2


def test_output_error_exits_two(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.chdir(tmp_path)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")
    assert main(["--output", "/nonexistent/code-health.json"]) == 2


def test_parse_accepts_equals_values() -> None:
    options = parse_args(["--base=main", "--format=json"])
    assert options.base == "main"
    assert options.format == "json"


def test_unparsable_file_exits_four(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.chdir(tmp_path)
    (tmp_path / "a.py").write_text("def broken(\n", encoding="utf-8")
    assert main(["readability", "."]) == 4


def test_serial_flag_accepts_only_truthy_values(monkeypatch) -> None:
    from code_health.dimensions import _serial_requested

    monkeypatch.setenv("CODE_HEALTH_SERIAL", "0")
    assert not _serial_requested()
    monkeypatch.setenv("CODE_HEALTH_SERIAL", "true")
    assert _serial_requested()


def test_broken_worker_pool_exits_two(tmp_path: Path, monkeypatch) -> None:
    from concurrent.futures.process import BrokenProcessPool

    monkeypatch.chdir(tmp_path)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")

    def boom(*_):
        raise BrokenProcessPool("boom")

    monkeypatch.setattr("code_health.cli.run_dimensions", boom)
    assert main(["check", "."]) == 2


def test_check_failure_exits_two(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.setenv("CODE_HEALTH_SERIAL", "1")
    monkeypatch.chdir(tmp_path)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")

    def boom(*_):
        raise RuntimeError("bug")

    monkeypatch.setattr("code_health.dimensions.run_dimension", boom)
    assert main(["check", "."]) == 2


def test_worker_wraps_unexpected_errors(monkeypatch) -> None:
    from code_health import dimensions
    from code_health.core.errors import ConfigError

    def boom(*_):
        raise RuntimeError("bug")

    monkeypatch.setattr(dimensions, "_WORKER_CONTEXT", object())
    monkeypatch.setattr(dimensions, "run_dimension", boom)
    with pytest.raises(ConfigError, match="check readability failed"):
        dimensions._run_worker("readability")


def test_run_dimensions_uses_parallel_branch(monkeypatch) -> None:
    from code_health import dimensions

    calls = []

    def parallel(context, selected):
        calls.append((context, selected))
        return {}

    monkeypatch.setattr(dimensions, "_run_parallel", parallel)
    monkeypatch.setattr(dimensions, "_serial_requested", lambda: False)
    assert dimensions.run_dimensions(cast(ScanContext, object()), ("a", "b")) == {}
    assert calls
