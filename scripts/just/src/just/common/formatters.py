"""Shared formatter registry used by both `format` and `check::format`."""

from __future__ import annotations

import sys
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path

from .cli import repo_root, ruff_cmds, run_cmd


@dataclass(frozen=True)
class FormatterSpec:
    """Definition of one repository formatter target."""

    name: str
    summary: str
    run: Callable[[bool, bool], int]


def _git_ls_files(pattern: Sequence[str]) -> list[str]:
    """Return tracked and non-ignored untracked paths matching `pattern`."""
    res = run_cmd(
        [
            "git",
            "ls-files",
            "-z",
            "--cached",
            "--others",
            "--exclude-standard",
            *pattern,
        ],
        capture=True,
    )
    if res.returncode != 0:
        if res.stderr:
            sys.stderr.write(res.stderr)
        return []
    return [entry for entry in res.stdout.split("\0") if entry]


def _run_step(cmd: Sequence[str | Path], *, capture: bool) -> tuple[int, str]:
    """Run one formatter subprocess, optionally capturing merged output."""
    res = run_cmd(cmd, capture=capture)
    output = (res.stdout or "") + (res.stderr or "") if capture else ""
    return res.returncode, output


def _run_sequence(
    cmds: Sequence[Sequence[str | Path]], *, check: bool, capture: bool
) -> int:
    """Execute one or more formatter commands, keeping per-step failure output."""
    failed = 0
    for cmd in cmds:
        rc, out = _run_step(cmd, capture=capture)
        if capture and out:
            stream = sys.stderr if rc != 0 else sys.stdout
            stream.write(out)
        if rc != 0:
            failed = 1
            if not check:
                return rc
    return failed


def _fmt_zig(check: bool, capture: bool) -> int:
    """Format or check Zig source files while excluding generated build directories."""
    cmd: list[str] = ["zig", "fmt"]
    if check:
        cmd.append("--check")
    for excluded in (
        ".zig-cache",
        "zig-out",
        "zig-pkg",
        "flatpak/build-dir",
        "flatpak/.flatpak-builder",
        "scripts/just/.venv",
        "scripts/screenshots/.venv",
    ):
        cmd.extend(["--exclude", excluded])
    cmd.append(".")
    return _run_sequence([cmd], check=check, capture=capture)


def _fmt_blp(check: bool, capture: bool) -> int:
    """Format or check tracked GTK Blueprint templates."""
    files = _git_ls_files(["*.blp"])
    if not files:
        return 0
    cmd = ["blueprint-compiler", "format"]
    if not check:
        cmd.append("--fix")
    cmd.extend(files)
    return _run_sequence([cmd], check=check, capture=capture)


def _fmt_py(check: bool, capture: bool) -> int:
    """Format or check Python files across all repository uv projects."""
    flag = ["--check"] if check else []
    return _run_sequence(ruff_cmds("format", *flag), check=check, capture=capture)


def _fmt_toml(check: bool, capture: bool) -> int:
    """Format or check TOML configuration files using tombi."""
    cmd = ["tombi", "format"]
    if check:
        cmd.append("--check")
    cmd.extend(
        [
            "--offline",
            "pyproject.toml",
            "scripts/just/pyproject.toml",
            "scripts/screenshots/pyproject.toml",
            ".code-health.toml",
        ]
    )
    return _run_sequence([cmd], check=check, capture=capture)


def _fmt_yaml(check: bool, capture: bool) -> int:
    """Format or check tracked YAML files using local biome."""
    files = _git_ls_files(["*.yml", "*.yaml"])
    if not files:
        return 0
    cmd = ["./node_modules/.bin/biome", "format"]
    if not check:
        cmd.append("--write")
    cmd.extend(files)
    return _run_sequence([cmd], check=check, capture=capture)


def _fmt_sh(check: bool, capture: bool) -> int:
    """Format or check shell scripts and Git hooks with shfmt."""
    root = repo_root()
    candidates: list[Path] = [
        Path("scripts/install.sh"),
        Path("scripts/i18n.sh"),
        *sorted(Path("scripts/ci").glob("*.sh")),
        *sorted(
            path
            for path in Path("scripts/just").rglob("*.sh")
            if ".venv" not in path.parts
        ),
        Path(".githooks/pre-commit"),
        Path(".githooks/pre-push"),
    ]
    files = [str(p) for p in candidates if (root / p).is_file()]
    if not files:
        return 0
    mode = "-d" if check else "-w"
    return _run_sequence(
        [["shfmt", mode, "-i", "2", "-ci", *files]], check=check, capture=capture
    )


def _fmt_just(check: bool, capture: bool) -> int:
    """Format or check the root justfile and all submodule justfiles."""
    root = repo_root()
    files = [Path("justfile"), *sorted(Path("scripts/just").glob("*.just"))]
    cmds = []
    for path in files:
        if not (root / path).is_file():
            continue
        cmd = ["just", "--fmt"]
        if check:
            cmd.append("--check")
        cmd.extend(["--justfile", str(path)])
        cmds.append(cmd)
    return _run_sequence(cmds, check=check, capture=capture)


def _fmt_dockerfile(check: bool, capture: bool) -> int:
    """Format or check the E2E and CI Dockerfiles."""
    flag = "--diff" if check else "--write"
    return _run_sequence(
        [
            [
                "dockerfmt",
                flag,
                "tests/common/sandbox/Dockerfile",
                "scripts/ci/fedora.Dockerfile",
            ]
        ],
        check=check,
        capture=capture,
    )


FORMATTERS: tuple[FormatterSpec, ...] = (
    FormatterSpec("zig", "Format all Zig sources.", _fmt_zig),
    FormatterSpec("blp", "Format GTK Blueprint UI files.", _fmt_blp),
    FormatterSpec(
        "py",
        "Format Python sources in the helper packages and E2E tests.",
        _fmt_py,
    ),
    FormatterSpec(
        "toml",
        "Format Python project files and the code-health config.",
        _fmt_toml,
    ),
    FormatterSpec("yaml", "Format tracked YAML workflow and config files.", _fmt_yaml),
    FormatterSpec("sh", "Format shell scripts and Git hooks.", _fmt_sh),
    FormatterSpec("just", "Format the root justfile and all module files.", _fmt_just),
    FormatterSpec("dockerfile", "Format the E2E and CI Dockerfiles.", _fmt_dockerfile),
)

FORMATTER_MAP: dict[str, FormatterSpec] = {spec.name: spec for spec in FORMATTERS}
