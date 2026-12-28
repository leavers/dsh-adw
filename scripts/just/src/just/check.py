"""Formatting, linting, version-sync, static build, and code-health checks."""

from __future__ import annotations

import json
import os
import re
import sys
import xml.etree.ElementTree as ET

from .common.cli import (
    RecipeHelp,
    dispatch_module,
    passthrough_recipe,
    repo_root,
    ruff_cmds,
    run_cmd,
    simple_recipe,
)
from .common.formatters import FORMATTERS

_DSH_ZIG_RE = re.compile(r'const dsh_version = "([^"]+)"')
_ZON_VERSION_RE = re.compile(r'\.version\s*=\s*"([^"]+)"')
_ISO_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def _check_format() -> int:
    """Verify every registered formatter without modifying files."""
    failed = 0
    for spec in FORMATTERS:
        if spec.run(True, False) != 0:
            failed = 1
    if failed:
        print(
            "Formatting check failed. Run 'just format::all' to format the files.",
            file=sys.stderr,
        )
    return failed


def _check_py() -> int:
    """Run ruff lint and ty type checks across all Python helper projects."""
    cmds = (
        *ruff_cmds("check"),
        ["uv", "run", "--locked", "--directory", "scripts/just", "ty", "check"],
        ["uv", "run", "--locked", "--directory", "scripts/screenshots", "ty", "check"],
    )
    for cmd in cmds:
        rc = run_cmd(cmd).returncode
        if rc != 0:
            return rc
    return 0


def _check_dsh_version() -> int:
    """Ensure flatpak/package.json and src/connect/builtin_dsh.zig pin the same dsh version."""
    root = repo_root()
    package_data = json.loads((root / "flatpak/package.json").read_text("utf-8"))
    raw_dep = str(package_data.get("dependencies", {}).get("@deepseek-ai/dsh", ""))
    packaged = raw_dep.removeprefix("^")

    zig_text = (root / "src/connect/builtin_dsh.zig").read_text("utf-8")
    match = _DSH_ZIG_RE.search(zig_text)
    fetched = match.group(1) if match else ""

    if not packaged or packaged != fetched:
        print(
            f"dsh version drift: package.json has '{packaged}', builtin_dsh.zig has '{fetched}'",
            file=sys.stderr,
        )
        return 1
    return 0


def _check_metainfo_version() -> int:
    """Ensure the latest AppStream release matches build.zig.zon and carries an ISO date."""
    root = repo_root()
    zon_text = (root / "build.zig.zon").read_text("utf-8")
    match = _ZON_VERSION_RE.search(zon_text)
    expected = match.group(1) if match else ""

    metainfo = ET.parse(root / "data/io.github.leavers.dsh-adw.metainfo.xml").getroot()
    first = metainfo.find("./releases/release")
    actual = first.attrib.get("version", "") if first is not None else ""
    date = first.attrib.get("date", "") if first is not None else ""

    if not expected or actual != expected:
        print(
            f"metainfo version drift: build.zig.zon has '{expected}', "
            f"latest <release> has '{actual}'",
            file=sys.stderr,
        )
        return 1
    if not _ISO_DATE_RE.match(date):
        print(
            f"metainfo release {actual} is missing a valid YYYY-MM-DD date (got '{date}')",
            file=sys.stderr,
        )
        return 1
    return 0


def _check_static() -> int:
    """Run Python static checks, version checks, and Zig/Flatpak build checks."""
    for fn in (_check_py, _check_dsh_version, _check_metainfo_version):
        rc = fn()
        if rc != 0:
            return rc
    cpu_args = (f"-Dcpu={cpu}",) if (cpu := os.environ.get("DSH_ADW_ZIG_CPU")) else ()
    for cmd in (
        ("zig", "build", *cpu_args),
        (
            "zig",
            "build",
            "-Dflatpak=true",
            *cpu_args,
            "--prefix",
            "/tmp/dsh-adw-flatpak-check",
        ),
    ):
        rc = run_cmd(cmd).returncode
        if rc != 0:
            return rc
    return 0


_HANDLERS = {
    "format": simple_recipe(
        RecipeHelp(
            "check",
            "format",
            "Verify Zig, Blueprint, Python, TOML, YAML, shell, Dockerfile, and justfile formatting.",
            examples=("just check::format",),
        ),
        _check_format,
    ),
    "py": simple_recipe(
        RecipeHelp(
            "check",
            "py",
            "Lint Python sources and type-check the helper packages.",
            examples=("just check::py",),
        ),
        _check_py,
    ),
    "dsh-version": simple_recipe(
        RecipeHelp(
            "check",
            "dsh-version",
            "Verify that the Flatpak dsh dependency matches the tarball installer version.",
            examples=("just check::dsh-version",),
        ),
        _check_dsh_version,
    ),
    "metainfo-version": simple_recipe(
        RecipeHelp(
            "check",
            "metainfo-version",
            "Verify that the latest metainfo release entry matches build.zig.zon.",
            examples=("just check::metainfo-version",),
        ),
        _check_metainfo_version,
    ),
    "static": simple_recipe(
        RecipeHelp(
            "check",
            "static",
            "Run Python checks, version checks, Zig build, and Flatpak build check.",
            examples=("just check::static",),
        ),
        _check_static,
    ),
    "health": passthrough_recipe(
        RecipeHelp(
            "check",
            "health",
            "Run the repository structure and quality checker.",
            examples=(
                "just check::health check",
                "just check::health check gtk-rules",
            ),
        ),
        ["uv", "run", "--locked", "code-health", "--allow-rules"],
        arg_name="CODE_HEALTH_ARGS",
        arg_help="Subcommand and flags forwarded to `code-health`.",
    ),
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch a `check` module recipe."""
    return dispatch_module("check", _HANDLERS, recipe, argv)
