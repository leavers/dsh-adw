"""Source code formatting commands."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor

from .common.cli import RecipeHandler, RecipeHelp, dispatch_module, simple_recipe
from .common.formatters import FORMATTERS, FormatterSpec


def _format_all() -> int:
    """Run all formatters concurrently and report non-zero if any failed."""
    with ThreadPoolExecutor(max_workers=len(FORMATTERS)) as pool:
        futures = [pool.submit(spec.run, False, True) for spec in FORMATTERS]
        return 1 if any(future.result() != 0 for future in futures) else 0


def _make_handler(spec: FormatterSpec) -> RecipeHandler:
    """Build a recipe handler for one individual formatter target."""

    def action() -> int:
        """Execute `spec` in write mode."""
        return spec.run(False, False)

    return simple_recipe(
        RecipeHelp(
            "format",
            spec.name,
            spec.summary,
            examples=(f"just format::{spec.name}",),
        ),
        action,
    )


_HANDLERS = {
    "all": simple_recipe(
        RecipeHelp(
            "format",
            "all",
            "Format Zig, Blueprint, Python, TOML, YAML, shell, Dockerfile, and justfile sources.",
            examples=("just format::all",),
        ),
        _format_all,
    ),
    **{spec.name: _make_handler(spec) for spec in FORMATTERS},
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch a `format` module recipe."""
    return dispatch_module("format", _HANDLERS, recipe, argv)
