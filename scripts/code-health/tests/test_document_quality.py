"""Document size and link checks."""

from __future__ import annotations

from pathlib import Path

from code_health.checks.document_quality import invoke
from code_health.checks.document_quality.check import readme_units, strip_draft_tasks
from code_health.core.config import Config
from code_health.core.context import load_scan_context


def test_readme_units_counts_cjk_half() -> None:
    """CJK characters weigh half of a Latin word."""
    assert readme_units("hello world") == 2
    assert readme_units("hello 世界") == 2


def test_draft_tasks_are_removed_before_links() -> None:
    """Draft task blocks do not contribute broken links."""
    content = (
        "- [ ] Draft item\n"
        "  - **Tags**: *draft*\n"
        "  - [missing](docs/missing.md)\n"
        "\n"
        "- [ ] Real item\n"
        "  - [ok](docs/present.md)\n"
    )
    stripped = strip_draft_tasks(content)
    assert "docs/missing.md" not in stripped
    assert "docs/present.md" in stripped


def test_broken_links_and_readme_length(tmp_path: Path) -> None:
    """A missing relative link is a blocker; an oversized README is a candidate."""
    (tmp_path / "docs").mkdir()
    (tmp_path / "docs" / "present.md").write_text("ok\n", encoding="utf-8")
    (tmp_path / "README.md").write_text(
        "[ok](docs/present.md)\n[bad](docs/missing.md)\n",
        encoding="utf-8",
    )
    config = Config()
    config.document_quality.max_readme_units = 1

    result = invoke(load_scan_context(tmp_path, config))

    assert [blocker.kind for blocker in result.blockers] == ["broken-link"]
    assert any(candidate.category == "doc-length" for candidate in result.candidates)


def test_links_inside_code_and_images_are_ignored(tmp_path: Path) -> None:
    """Code fences, inline code, images, and titles do not resolve as links."""
    (tmp_path / "docs").mkdir()
    (tmp_path / "docs" / "present.md").write_text("ok\n", encoding="utf-8")
    (tmp_path / "README.md").write_text(
        "```md\n[fenced](docs/missing.md)\n```\n"
        "`[inline](docs/missing.md)`\n"
        "![image](docs/missing.png)\n"
        '[title](docs/present.md "T")\n',
        encoding="utf-8",
    )

    result = invoke(load_scan_context(tmp_path, Config()))

    assert result.blockers == []
