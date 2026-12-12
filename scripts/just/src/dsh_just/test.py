"""GNOME end-to-end tests and Flatpak smoke verification commands."""

from __future__ import annotations

from pathlib import Path

from .common.cli import RecipeHelp, dispatch_module, passthrough_recipe

_HANDLERS = {
    "e2e-prepare": passthrough_recipe(
        RecipeHelp(
            "test",
            "e2e-prepare",
            "Prepare offline GNOME E2E dependencies.",
            examples=(
                "just test::e2e-prepare",
                "just test::e2e-prepare --host",
            ),
        ),
        ["uv", "run", "--locked", "pytest", "--e2e-prepare"],
        arg_name="PYTEST_ARGS",
        arg_help="Optional pytest flags (pass `--host` for the local toolchain).",
    ),
    "e2e": passthrough_recipe(
        RecipeHelp(
            "test",
            "e2e",
            "Run GNOME end-to-end tests in an isolated Wayland session.",
            examples=(
                "just test::e2e",
                "just test::e2e --host",
                "just test::e2e --show",
                "just test::e2e -k tab",
            ),
        ),
        ["uv", "run", "--locked", "pytest"],
        arg_name="PYTEST_ARGS",
        arg_help="Optional pytest flags (`--host` to run locally, `--show` to watch, `-k` to filter).",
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
