"""Entry point for `uv run --locked --project scripts/just -m dsh_just`."""

from __future__ import annotations

import sys

from . import app, check, i18n, test, worktree
from . import format as fmt

_MODULES = {
    "app": app.dispatch,
    "check": check.dispatch,
    "format": fmt.dispatch,
    "i18n": i18n.dispatch,
    "test": test.dispatch,
    "worktree": worktree.dispatch,
}


def main(argv: list[str] | None = None) -> int:
    """Dispatch `<module> <recipe> [args...]` from a `scripts/just/*.just` module."""
    args = sys.argv[1:] if argv is None else argv
    if len(args) < 2:
        print("usage: dsh_just <module> <recipe> [args...]", file=sys.stderr)
        return 2
    module, recipe, *rest = args
    handler = _MODULES.get(module)
    if handler is None:
        known = ", ".join(sorted(_MODULES))
        print(
            f"unknown module: {module} (expected one of: {known})",
            file=sys.stderr,
        )
        return 2
    return handler(recipe, rest)


if __name__ == "__main__":
    raise SystemExit(main())
