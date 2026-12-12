"""Shared argparse builders and subprocess execution helpers."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import NoReturn

RecipeHandler = Callable[[list[str]], int]


@dataclass(frozen=True)
class RecipeHelp:
    """Help metadata for one `just <module>::<recipe>` command."""

    module: str
    recipe: str
    summary: str
    examples: Sequence[str] = ()
    epilog_note: str = ""


def repo_root() -> Path:
    """Return the repository root directory (PWD set by `scripts/just/*.just`)."""
    return Path.cwd()


def make_parser(spec: RecipeHelp) -> argparse.ArgumentParser:
    """Build an ArgumentParser whose usage and examples match `just <module>::<recipe>`."""
    sections: list[str] = []
    if spec.examples:
        sections.append("examples:\n" + "\n".join(f"  {ex}" for ex in spec.examples))
    if spec.epilog_note:
        sections.append(spec.epilog_note.strip())
    return argparse.ArgumentParser(
        prog=f"just {spec.module}::{spec.recipe}",
        description=spec.summary,
        epilog="\n\n".join(sections) or None,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )


def strip_passthrough_dash(args: list[str]) -> list[str]:
    """Drop a leading `--` separator when forwarding arguments to an underlying CLI."""
    if args and args[0] == "--":
        return args[1:]
    return args


def ruff_cmds(subcommand: str, *extra: str) -> list[list[str]]:
    """Return the ruff commands covering all Python projects in the repository."""
    return [
        [
            "uv",
            "run",
            "--locked",
            "ruff",
            subcommand,
            *extra,
            "tests",
            "scripts/ci/smoke",
        ],
        [
            "uv",
            "run",
            "--locked",
            "--directory",
            "scripts/just",
            "ruff",
            subcommand,
            *extra,
        ],
        [
            "uv",
            "run",
            "--project",
            "scripts/code-health",
            "--frozen",
            "ruff",
            subcommand,
            *extra,
            "scripts/code-health/src",
            "scripts/code-health/tests",
        ],
    ]


def run_cmd(
    cmd: Sequence[str | Path],
    *,
    cwd: Path | None = None,
    env: Mapping[str, str] | None = None,
    capture: bool = False,
) -> subprocess.CompletedProcess[str]:
    """Run a command, returning a CompletedProcess without raising on non-zero exit."""
    argv = [str(part) for part in cmd]
    if env is not None:
        merged_env = {**os.environ, **env}
    elif argv and argv[0] == "uv" and "VIRTUAL_ENV" in os.environ:
        # Nested `uv run` targeting another project warns if our VIRTUAL_ENV leaks.
        merged_env = {k: v for k, v in os.environ.items() if k != "VIRTUAL_ENV"}
    else:
        merged_env = None
    try:
        return subprocess.run(
            argv,
            cwd=cwd,
            env=merged_env,
            text=True,
            capture_output=capture,
            check=False,
        )
    except FileNotFoundError:
        message = f"missing required executable: {argv[0]}\n"
        if capture:
            return subprocess.CompletedProcess(argv, 127, stdout="", stderr=message)
        sys.stderr.write(message)
        return subprocess.CompletedProcess(argv, 127)


def exec_cmd(cmd: Sequence[str | Path]) -> NoReturn:
    """Replace the current process with `cmd`, exiting 127 if the binary is missing."""
    argv = [str(part) for part in cmd]
    try:
        os.execvp(argv[0], argv)
    except FileNotFoundError:
        print(f"missing required executable: {argv[0]}", file=sys.stderr)
        raise SystemExit(127)


def simple_recipe(spec: RecipeHelp, action: Callable[[], int]) -> RecipeHandler:
    """Wrap a zero-argument recipe with strict `--help` and unknown-arg validation."""

    def handler(argv: list[str]) -> int:
        """Parse `--help` / reject unexpected arguments, then invoke `action`."""
        make_parser(spec).parse_args(argv)
        return action()

    return handler


def passthrough_recipe(
    spec: RecipeHelp,
    base_cmd: Sequence[str],
    arg_name: str = "ARGS",
    arg_help: str = "Arguments forwarded to the underlying command.",
) -> RecipeHandler:
    """Wrap a recipe that intercepts `--help` locally and forwards remaining arguments."""

    def handler(argv: list[str]) -> int:
        """Show local `--help` or forward remaining arguments to `base_cmd`."""
        note = f"arguments:\n  {arg_name}  {arg_help}"
        if spec.epilog_note:
            note = f"{note}\n\n{spec.epilog_note.strip()}"
        parser = make_parser(
            RecipeHelp(
                spec.module,
                spec.recipe,
                spec.summary,
                examples=spec.examples,
                epilog_note=note,
            )
        )
        parser.usage = f"just {spec.module}::{spec.recipe} [-h] [{arg_name} ...]"
        _, unknown = parser.parse_known_args(argv)
        forwarded = strip_passthrough_dash(unknown)
        return run_cmd([*base_cmd, *forwarded]).returncode

    return handler


def dispatch_module(
    module: str,
    handlers: Mapping[str, RecipeHandler],
    recipe: str,
    argv: list[str],
) -> int:
    """Dispatch `<recipe>` within `<module>`."""
    handler = handlers.get(recipe)
    if handler is None:
        known = ", ".join(sorted(handlers))
        print(
            f"unknown {module} recipe: {recipe} (expected one of: {known})",
            file=sys.stderr,
        )
        return 2
    return handler(argv)
