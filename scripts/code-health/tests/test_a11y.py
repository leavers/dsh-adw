"""Accessibility naming findings over compiled Blueprint widgets."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from code_health.checks.gtk_rules import invoke
from code_health.checks.gtk_rules.blp import _run_lint
from code_health.core.config import Config, parse_config
from code_health.core.context import load_scan_context

from .support import gtk

# The `child:` line of every generated template is its fourth line.
_DECLARATION_LINE = 4

pytestmark = pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint a11y tests",
)


def _scan_blueprint(tmp_path: Path, body: str):
    """Scan one Blueprint template and return the findings."""
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "panel.blp").write_text(
        f"using Gtk 4.0;\nusing Adw 1;\ntemplate $DshPanel: Adw.Bin {{\n{body}}}\n",
        encoding="utf-8",
    )
    config: Config = parse_config(
        {"gtk-rules": gtk(**{"includes": ["src/**/*.zig", "src/ui/*.blp"]})}
    )
    return invoke(load_scan_context(tmp_path, config))


def _a11y_details(result) -> str:
    """Return the accessibility findings as one searchable string."""
    return "\n".join(
        item.detail for item in result.blockers if "blp-a11y-name" in item.detail
    )


def test_tooltip_names_a_menu_button(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: MenuButton {\n"
        '    icon-name: "open-menu-symbolic";\n'
        '    tooltip-text: _("Main Menu");\n'
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_label_inside_the_control_names_it(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: MenuButton {\n"
        "    child: Adw.ButtonContent {\n"
        '      icon-name: "emblem-ok-symbolic";\n'
        '      label: _("Done");\n'
        "    };\n"
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_row_title_names_the_controls_inside(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: Adw.ActionRow {\n"
        '    title: _("Hide the Header Bar");\n'
        "    [suffix]\n"
        "    Switch {\n"
        '      valign: "center";\n'
        "    };\n"
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_unnamed_menu_button_is_reported(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: MenuButton menu_button {\n"
        '    icon-name: "open-menu-symbolic";\n'
        "  };\n",
    )

    details = _a11y_details(result)
    assert "GtkMenuButton menu_button reaches a screen reader without a name" in details
    assert f"at src/ui/panel.blp:{_DECLARATION_LINE};" in details


def test_menu_model_popover_is_skipped(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: MenuButton menu_button {\n"
        '    tooltip-text: _("Main Menu");\n'
        "    popover: PopoverMenu {\n"
        "      menu-model: panel_menu {\n"
        "        section {\n"
        "          item {\n"
        '            label: _("Preferences");\n'
        '            action: "win.preferences";\n'
        "          }\n"
        "        }\n"
        "      };\n"
        "    };\n"
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_explicit_role_and_hidden_controls_are_skipped(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: Adw.Bin {\n"
        "    child: Button {\n"
        '      icon-name: "list-add-symbolic";\n'
        "      accessible-role: checkbox;\n"
        "    };\n"
        "    [suffix]\n"
        "    Button submit_button {\n"
        '      icon-name: "go-next-symbolic";\n'
        "      visible: false;\n"
        "    };\n"
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_accessibility_block_names_the_control(tmp_path: Path) -> None:
    result = _scan_blueprint(
        tmp_path,
        "  child: Button copy_button {\n"
        '    icon-name: "edit-copy-symbolic";\n'
        "    accessibility {\n"
        '      label: _("Copy Link");\n'
        "    }\n"
        "  };\n",
    )

    assert _a11y_details(result) == ""


def test_missing_lint_command_emits_a_note(tmp_path: Path) -> None:
    # blueprint-compiler before 0.20 has no `lint` subcommand and exits 2 with a
    # usage error, which must not read as "nothing to report".
    compiler = tmp_path / "blueprint-compiler"
    compiler.write_text("#!/bin/sh\nexit 2\n", encoding="utf-8")
    compiler.chmod(0o755)
    (tmp_path / "in").mkdir()
    (tmp_path / "in" / "panel.blp").write_text("", encoding="utf-8")

    findings, note = _run_lint(str(compiler), tmp_path / "in", ["any_rule"], "blocker")

    assert findings == []
    assert note is not None
    assert "upgrade blueprint-compiler to 0.20 or later" in note
