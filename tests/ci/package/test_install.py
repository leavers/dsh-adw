"""Check that the installed package put its files where the app expects them."""

from __future__ import annotations

from pathlib import Path
from subprocess import run

import pytest

SCHEMA = "io.github.leavers.dsh-adw"
SHARE = Path("/usr/share")

pytestmark = [
    pytest.mark.domain_packaging,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_package,
]


def test_binary_reports_a_version() -> None:
    """The packaged binary runs and knows its own version."""
    result = run(["dsh-adw", "--version"], capture_output=True, text=True, check=True)
    assert result.stdout.startswith("dsh-adw "), result.stdout


def test_desktop_entry_and_schema_are_installed() -> None:
    """The launcher and the settings schema reach the system directories."""
    assert (SHARE / f"applications/{SCHEMA}.desktop").is_file()
    assert (SHARE / f"metainfo/{SCHEMA}.metainfo.xml").is_file()
    assert (SHARE / f"glib-2.0/schemas/{SCHEMA}.gschema.xml").is_file()
    listings = run(
        ["gsettings", "list-keys", SCHEMA], capture_output=True, text=True, check=True
    )
    assert "default-mode" in listings.stdout


def test_schema_cache_holds_our_schema() -> None:
    """The package omits gschemas.compiled, so the distribution must rebuild it.

    Shipping our own copy would overwrite the system cache with a file holding
    only our schema, which breaks every other app on the machine. The cache
    existing here and naming our schema proves the trigger ran, not that we
    shipped it: ``just package::check`` asserts the archive has no copy.
    """
    compiled = SHARE / "glib-2.0/schemas/gschemas.compiled"
    if compiled.exists():
        assert SCHEMA.encode() in compiled.read_bytes()


def test_icons_are_present() -> None:
    """The icon theme lands under share."""
    icons = list(SHARE.glob(f"icons/hicolor/*/apps/{SCHEMA}.svg"))
    assert icons, "no icon installed"


@pytest.mark.suite_package_locales
def test_translations_are_present() -> None:
    """Both translation catalogs land under share on images keeping `*.mo` files."""
    catalogs = list(SHARE.glob("locale/*/LC_MESSAGES/dsh-adw.mo"))
    assert catalogs, "no translation catalogs installed"
    assert {path.parent.parent.name for path in catalogs} == {"en", "zh_CN"}
