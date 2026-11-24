"""Command-line interface for the Python code-health rewrite."""

from __future__ import annotations

import os
import re
import sys
from concurrent.futures.process import BrokenProcessPool
from dataclasses import dataclass, field
from pathlib import Path

from code_health.core.config import load_config
from code_health.core.context import load_scan_context
from code_health.core.errors import ConfigError, GitError, UsageError
from code_health.core.report import build_report, exit_code, render_human
from code_health.dimensions import (
    DIMENSION_DESCRIPTIONS,
    DIMENSIONS,
    is_dimension,
    run_dimensions,
)

HELP = """code-health — deterministic structural checks

Usage:
  code-health [PATH]
  code-health check [PATH]
  code-health <check> [PATH]

Commands:
  check                 run every check (default)
  <check>               run one check by its command name

Options:
  --base <REV>          compare against a Git revision
  --head <REV>          compare two revisions
  --metrics <NAME>      run selected checks with check (repeatable)
  --output <FILE>       write the report to a file
  --format json         print JSON instead of text
  -h, --help            show this help

Exit codes:
  0  no new or worsened findings
  1  findings or blockers require action
  2  usage, configuration, Git revision or worker error
  4  parse coverage is incomplete

Configuration:
  reads code-health.toml from the current directory; see README.md.

Examples:
  code-health
  code-health check --base main
  code-health readability ../repo
  code-health gtk-components

Dimensions:
"""


@dataclass(slots=True)
class Options:
    """Parsed command-line options."""

    command: str = "check"
    path: Path | None = None
    base: str | None = None
    head: str | None = None
    output: Path | None = None
    format: str | None = None
    metrics: list[str] = field(default_factory=list)
    help: bool = False


def _value(argv: list[str], index: int, flag: str) -> tuple[str, int]:
    """Read a required flag value."""
    if index + 1 >= len(argv) or argv[index + 1].startswith("-"):
        raise UsageError(f"{flag} requires a value")
    return argv[index + 1], index + 2


def _assign_positionals(options: Options, positionals: list[str]) -> None:
    """Map positional arguments to a command and target path."""
    if not positionals:
        return
    first = positionals[0]
    if first == "check" or is_dimension(first):
        options.command = first
        options.path = Path(positionals[1]) if len(positionals) > 1 else None
        if len(positionals) > 2:
            raise UsageError(f"unexpected argument {positionals[2]}")
        return
    path = Path(first)
    if path.is_dir():
        options.command = "check"
        options.path = path
        if len(positionals) > 1:
            raise UsageError(f"unexpected argument {positionals[1]}")
        return
    if re.fullmatch(r"[a-z0-9][a-z0-9-]*", first):
        options.command = first
        options.path = Path(positionals[1]) if len(positionals) > 1 else None
        if len(positionals) > 2:
            raise UsageError(f"unexpected argument {positionals[2]}")
        return
    raise UsageError(f"unknown command {first}")


VALUE_OPTIONS = {
    "--base": "base",
    "--head": "head",
    "--output": "output",
    "--format": "format",
}


def _set_value(options: Options, name: str, raw: str) -> None:
    """Store one string-valued option."""
    setattr(options, name, Path(raw) if name == "output" else raw)


def parse_args(argv: list[str]) -> Options:
    """Parse arguments without argparse so the contract stays explicit."""
    options = Options()
    positionals: list[str] = []
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument in ("-h", "--help"):
            options.help = True
            index += 1
            continue
        name, separator, inline = argument.partition("=")
        if name in VALUE_OPTIONS:
            raw, index = (inline, index + 1) if separator else _value(argv, index, name)
            _set_value(options, VALUE_OPTIONS[name], raw)
            continue
        if name == "--metrics":
            raw, index = (inline, index + 1) if separator else _value(argv, index, name)
            options.metrics.append(raw)
            continue
        if argument.startswith("-"):
            raise UsageError(f"unknown option {argument}")
        positionals.append(argument)
        index += 1

    if options.format not in (None, "json"):
        raise UsageError("--format must be json")
    _assign_positionals(options, positionals)
    return options


def _selected_dimensions(options: Options) -> tuple[str, ...]:
    """Resolve the dimensions selected by the command and --metrics."""
    if options.command != "check":
        if options.metrics:
            raise UsageError(f"--metrics is not supported with {options.command}")
        return (options.command,)
    if not options.metrics:
        return DIMENSIONS
    selected: list[str] = []
    for name in options.metrics:
        if not is_dimension(name):
            raise UsageError(f"unknown check {name}")
        if name not in selected:
            selected.append(name)
    return tuple(selected)


def _success_banner() -> str:
    """Return the clean-run banner, colored green on interactive terminals."""
    message = "All checks passed!"
    if sys.stdout.isatty() and not os.environ.get("NO_COLOR"):
        return f"\x1b[1;32m{message}\x1b[0m\n"
    return f"{message}\n"


def run(options: Options) -> int:
    """Load configuration, scan, render and return the exit code."""
    config = load_config(Path.cwd())
    dimensions = _selected_dimensions(options)
    target = options.path or Path.cwd()
    if not target.is_dir():
        raise UsageError(f"{target} is not a directory")
    try:
        context = load_scan_context(target, config, options.base, options.head)
    except ValueError as error:
        raise UsageError(str(error)) from error
    results = run_dimensions(context, dimensions)
    report = build_report(options.command, context, results)
    text = report.to_json() if options.format == "json" else render_human(report)
    if options.output is not None:
        options.output.write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text or _success_banner())
    return exit_code(report)


def _print_help() -> int:
    """Print the command and check help text."""
    sys.stdout.write(HELP)
    for name in DIMENSIONS:
        description = DIMENSION_DESCRIPTIONS.get(name, name)
        sys.stdout.write(f"  {name}: {description}\n")
    return 0


def main(argv: list[str] | None = None) -> int:
    """Run the CLI and translate project errors into exit codes."""
    try:
        options = parse_args(sys.argv[1:] if argv is None else argv)
        if options.help:
            return _print_help()
        return run(options)
    except UsageError as error:
        sys.stderr.write(f"code-health: {error}\nRun code-health --help.\n")
        return 2
    except (ConfigError, GitError) as error:
        sys.stderr.write(f"code-health: {error}\n")
        return 2
    except BrokenProcessPool as error:
        sys.stderr.write(f"code-health: worker process failed: {error}\n")
        return 2
    except OSError as error:
        sys.stderr.write(f"code-health: {error}\n")
        return 2
