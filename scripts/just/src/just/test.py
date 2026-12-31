"""GNOME end-to-end tests and Flatpak smoke verification commands."""

from __future__ import annotations

import os
from pathlib import Path

from .common.cli import (
    RecipeHelp,
    dispatch_module,
    make_parser,
    passthrough_recipe,
    run_cmd,
    strip_passthrough_dash,
)

_UNIT_TESTS_SPEC = RecipeHelp(
    "test",
    "unit-tests",
    "Run Zig and Python unit tests across the repository.",
    examples=("just test::unit-tests", "just test::unit-tests --enforce-duration"),
)

_CI_SPEC = RecipeHelp(
    "test",
    "ci",
    "Run fast PR CI GUI/CLI tests in headless Weston/Mutter.",
    examples=(
        "just test::ci",
        "just test::ci --sandbox direct",
        "just test::ci tests/ci/test_chat.py",
    ),
    epilog_note=(
        "arguments:\n"
        "  PYTEST_ARGS  Optional pytest flags (`--sandbox direct|bwrap|podman`, `-k`, paths)."
    ),
)


def _run_unit_tests(argv: list[str]) -> int:
    """Run Zig unit tests and Python unit tests across helper projects."""
    parser = make_parser(_UNIT_TESTS_SPEC)
    parser.add_argument("--enforce-duration", action="store_true")
    options = parser.parse_args(argv)
    duration_flag = ["--enforce-duration"] if options.enforce_duration else []
    zig_cmd = ["zig", "build", "test"]
    if cpu := os.environ.get("DSH_ADW_ZIG_CPU"):
        zig_cmd.append(f"-Dcpu={cpu}")
    tests_root = str((Path.cwd() / "tests").resolve())
    cmds = (
        (
            [
                "uv",
                "run",
                "--locked",
                "--directory",
                "scripts/just",
                "python",
                "-m",
                "common.duration_guard.unittest_runner",
                "discover",
                "-s",
                "tests",
                "-v",
                *duration_flag,
            ],
            {"PYTHONPATH": tests_root},
        ),
        (
            [
                "uv",
                "run",
                "--locked",
                "pytest",
                "tests/unit",
                "-c",
                "pyproject.toml",
                "--noconftest",
                "-p",
                "common.duration_guard.plugin",
                "-p",
                "no:cacheprovider",
                "-q",
                *duration_flag,
            ],
            {"PYTHONPATH": tests_root},
        ),
        (zig_cmd, None),
    )
    failed = 0
    for cmd, env in cmds:
        if run_cmd(cmd, env=env).returncode != 0:
            failed = 1
    return failed


def _has_xdist_flag(args: list[str]) -> bool:
    """Return True when the caller already specified a pytest-xdist worker flag."""
    for arg in args:
        if (
            arg in ("-n", "-nauto")
            or arg.startswith("--numprocesses")
            or (arg.startswith("-n") and arg[2:].isdigit())
        ):
            return True
    return False


def _run_ci(argv: list[str]) -> int:
    """Run pytest on `tests/ci` (parallel by default when targeting multiple files)."""
    parser = make_parser(_CI_SPEC)
    parser.usage = "just test::ci [-h] [PYTEST_ARGS ...]"
    _, unknown = parser.parse_known_args(argv)
    forwarded = strip_passthrough_dash(unknown)
    explicit_targets = [
        arg
        for arg in forwarded
        if not arg.startswith("-")
        and ("/" in arg or "::" in arg or arg.endswith(".py"))
    ]
    targets = (
        []
        if explicit_targets
        else [
            "tests/ci",
            "--ignore=tests/ci/package",
            "--ignore=tests/ci/flatpak",
            "--ignore=tests/ci/matrix",
        ]
    )
    parallel: list[str] = []
    if not _has_xdist_flag(forwarded) and (
        not explicit_targets or len(explicit_targets) > 1
    ):
        parallel = ["-n", "2", "--dist", "loadfile"]
    return run_cmd(
        ["uv", "run", "--locked", "pytest", *targets, *parallel, *forwarded]
    ).returncode


_HANDLERS = {
    "unit-tests": _run_unit_tests,
    "ci": _run_ci,
    "e2e-prepare": passthrough_recipe(
        RecipeHelp(
            "test",
            "e2e-prepare",
            "Prepare offline GNOME E2E dependencies.",
            examples=(
                "just test::e2e-prepare",
                "just test::e2e-prepare --sandbox bwrap",
            ),
        ),
        ["uv", "run", "--locked", "pytest", "--e2e-prepare"],
        arg_name="PYTEST_ARGS",
        arg_help="Optional pytest flags (pass `--sandbox bwrap` for the local toolchain).",
    ),
    "e2e": passthrough_recipe(
        RecipeHelp(
            "test",
            "e2e",
            "Run GNOME end-to-end tests in an isolated Wayland session.",
            examples=(
                "just test::e2e",
                "just test::e2e --sandbox bwrap",
                "just test::e2e --show",
                "just test::e2e --show --narrate tests/e2e/session/test_runtime_loss.py",
                "just test::e2e --step tests/e2e/session/test_runtime_loss.py",
                "just test::e2e -k tab",
            ),
        ),
        ["uv", "run", "--locked", "pytest"],
        arg_name="PYTEST_ARGS",
        arg_help=(
            "Optional pytest flags (`--sandbox bwrap` to run locally, `--show` to watch, "
            "`--narrate` with `--show` for captions, `--step` for terminal stepping, `-k` to filter)."
        ),
    ),
    "matrix": passthrough_recipe(
        RecipeHelp(
            "test",
            "matrix",
            "Run dsh compatibility matrix integration tests.",
            examples=(
                "just test::matrix",
                "just test::matrix --sandbox direct",
            ),
        ),
        [
            "uv",
            "run",
            "--locked",
            "pytest",
            "tests/ci/matrix/test_matrix_compat.py",
            "--sandbox",
            "direct",
        ],
        arg_name="PYTEST_ARGS",
        arg_help="Optional pytest flags.",
    ),
    "flatpak-smoke": passthrough_recipe(
        RecipeHelp(
            "test",
            "flatpak-smoke",
            "Run the installed Flatpak image in a private headless session.",
            examples=(
                "just test::flatpak-smoke",
                "just test::flatpak-smoke builtin-dsh 'ss -ltn | grep 1308'",
            ),
        ),
        ["sh", str(Path(__file__).resolve().with_name("flatpak_session.sh"))],
        arg_name="SESSION_ARGS",
        arg_help="Optional <mode> [command] arguments forwarded to flatpak_session.sh.",
    ),
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch a `test` module recipe."""
    return dispatch_module("test", _HANDLERS, recipe, argv)
