"""Configuration parsing and validation."""

from __future__ import annotations

from pathlib import Path

import pytest  # pyright: ignore[reportMissingImports]

from code_health.core.config import Config, load_config, parse_config
from code_health.core.errors import ConfigError

from .support import gtk


def test_defaults_are_loaded_without_a_file(tmp_path: Path) -> None:
    config = load_config(tmp_path)

    assert config.readability.max_function_lines == 80
    assert config.duplication.min_lines == 6
    assert config.gtk_components.scope == []
    assert config.gtk_components.ui_scope == []


def test_gtk_parameters_parse_and_normalize_hyphens() -> None:
    config = parse_config(
        {
            "gtk-components": gtk(
                **{
                    "ui-scope": ["src/ui/*.blp"],
                    "lint-rules": ["use_adw_bin"],
                    "ignore-rules": ["missing-dispose"],
                }
            )
        }
    )

    parsed = config.gtk_components
    assert parsed.ui_scope == ["src/ui/*.blp"]
    assert parsed.lint_rules == ["use_adw_bin"]
    assert parsed.ignore_rules == ["missing-dispose"]
    assert parsed.exclude == []
    assert parsed.severity == "blocker"


def test_unknown_top_level_key_is_rejected() -> None:
    with pytest.raises(ConfigError, match="extra"):
        parse_config({"readability": {}, "extra": 1})


def test_unknown_check_field_is_rejected() -> None:
    with pytest.raises(ConfigError, match="unknown"):
        parse_config({"gtk-components": gtk(extra=1)})


def test_invalid_severity_is_rejected() -> None:
    with pytest.raises(ConfigError):
        parse_config({"gtk-components": gtk(severity="sometimes")})


def test_empty_lint_rules_entry_is_rejected() -> None:
    with pytest.raises(ConfigError, match="lint_rules"):
        parse_config({"gtk-components": gtk(**{"lint-rules": [" "]})})


def test_integer_fields_reject_floats() -> None:
    with pytest.raises(ConfigError, match="integer"):
        parse_config({"readability": {"max-function-lines": 80.5}})


def test_load_config_reads_toml(tmp_path: Path) -> None:
    (tmp_path / "code-health.toml").write_text(
        "[duplication]\nmin-lines = 4\n", encoding="utf-8"
    )

    assert load_config(tmp_path).duplication.min_lines == 4


def test_missing_file_uses_defaults(tmp_path: Path) -> None:
    assert isinstance(load_config(tmp_path), Config)
