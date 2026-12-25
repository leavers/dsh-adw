"""Gettext catalog update and verification commands."""

from __future__ import annotations

from .common.cli import RecipeHelp, dispatch_module, run_cmd, simple_recipe

_HANDLERS = {
    "update": simple_recipe(
        RecipeHelp(
            "i18n",
            "update",
            "Extract translatable strings and merge them into the native catalogs.",
            examples=("just i18n::update",),
        ),
        lambda: run_cmd(["sh", "scripts/i18n.sh", "update"]).returncode,
    ),
    "check": simple_recipe(
        RecipeHelp(
            "i18n",
            "check",
            "Verify that the gettext template and catalogs are current and well formed.",
            examples=("just i18n::check",),
        ),
        lambda: run_cmd(["sh", "scripts/i18n.sh", "check"]).returncode,
    ),
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch an `i18n` module recipe."""
    return dispatch_module("i18n", _HANDLERS, recipe, argv)
