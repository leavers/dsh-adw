"""Check that the installed package put its files where the app expects them."""

from __future__ import annotations

from pathlib import Path
from subprocess import run

import pytest

SCHEMA = "io.github.leavers.dsh-adw"
SHARE = Path("/usr/share")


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


def test_icons_and_translations_are_present() -> None:
    """The icon theme and both catalogs land under share.

    Ubuntu's base image excludes ``*.mo`` through dpkg's path-exclude, so the
    catalogs are only asserted where the distribution keeps them; the archive
    itself is checked by ``just package::check`` on every build.
    """
    icons = list(SHARE.glob(f"icons/hicolor/*/apps/{SCHEMA}.svg"))
    assert icons, "no icon installed"
    catalogs = list(SHARE.glob("locale/*/LC_MESSAGES/dsh-adw.mo"))
    if not catalogs:
        pytest.skip("this image installs no translation catalogs")
    assert {path.parent.parent.name for path in catalogs} == {"en", "zh_CN"}
