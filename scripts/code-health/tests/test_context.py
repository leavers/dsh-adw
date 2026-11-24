"""Filesystem and Git scan contexts."""

from __future__ import annotations

import subprocess
from pathlib import Path

from code_health.core.config import Config
from code_health.core.context import load_scan_context


def _git(repo: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
        text=True,
    )
    return result.stdout.strip()


def _repo(path: Path) -> None:
    _git(path, "init", "-q")
    _git(path, "config", "user.email", "test@example.com")
    _git(path, "config", "user.name", "Test")


def test_full_context_filters_vcs_and_dependencies(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.py").write_text("x = 1\n", encoding="utf-8")
    (tmp_path / "node_modules").mkdir()
    (tmp_path / "node_modules" / "x.js").write_text("x\n", encoding="utf-8")

    context = load_scan_context(tmp_path, Config())

    assert context.head_paths == ["src/a.py"]
    assert context.changes[0].path == "src/a.py"


def test_common_excludes_remove_paths(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "keep.py").write_text("x\n", encoding="utf-8")
    (tmp_path / "src" / "skip.py").write_text("x\n", encoding="utf-8")
    config = Config()
    config.common.excludes.append("src/skip.py")

    context = load_scan_context(tmp_path, config)

    assert context.head_paths == ["src/keep.py"]


def test_range_context_includes_modified_and_untracked(tmp_path: Path) -> None:
    _repo(tmp_path)
    (tmp_path / "a.py").write_text("x = 1\n", encoding="utf-8")
    _git(tmp_path, "add", "a.py")
    _git(tmp_path, "commit", "-qm", "base")
    base = _git(tmp_path, "rev-parse", "HEAD")
    (tmp_path / "a.py").write_text("x = 2\n", encoding="utf-8")
    (tmp_path / "b.py").write_text("y = 1\n", encoding="utf-8")

    context = load_scan_context(tmp_path, Config(), base=base)

    assert context.mode == "base"
    assert {change.path for change in context.changes} == {"a.py", "b.py"}
    assert context.head_paths == ["a.py", "b.py"]
