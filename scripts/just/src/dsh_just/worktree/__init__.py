"""Worktree creation, switching, removal, and deferred cleanup commands."""

from __future__ import annotations

from argparse import Namespace

from ..common.cli import RecipeHelp, dispatch_module, make_parser
from . import add, drain, remove, switch


def parse_add(argv: list[str]) -> Namespace:
    """Parse the arguments of `just worktree::add`.

    Everything after `--` is one value, so a task prompt may contain options.
    """
    parser = make_parser(
        RecipeHelp(
            "worktree",
            "add",
            "Create a worktree from the current local branch without fetching, then start the agent or a shell in it.",
            examples=(
                "just worktree::add feat/my-change",
                "just worktree::add feat/my-change --shell",
                'just worktree::add "fix the login page layout"',
                'just worktree::add "fix the login page layout" --go',
                "just worktree::add -- fix --login redirect",
            ),
        )
    )
    parser.add_argument(
        "subject",
        nargs="+",
        help="Branch name (<category>/<slug>) or a task prompt for the agent to name.",
    )
    parser.add_argument(
        "--harness",
        default="",
        choices=add.HARNESSES,
        help="Agent CLI to start in the new worktree (default: AGENT_HARNESS, then the first CLI found).",
    )
    parser.add_argument(
        "--model",
        default="",
        help="Model override forwarded to the agent CLI.",
    )
    parser.add_argument(
        "--effort",
        default="",
        help="Reasoning effort override forwarded to the agent CLI.",
    )
    parser.add_argument(
        "--go",
        action="store_true",
        help="Send the prompt text to the agent automatically on startup.",
    )
    parser.add_argument(
        "--shell",
        action="store_true",
        help="Enter a subshell in the worktree, or print its path, instead of starting the agent.",
    )
    arguments = parser.parse_args(argv)
    # `--` keeps its usual meaning: everything after it is one value.
    arguments.subject = " ".join(arguments.subject)
    return arguments


def _add_handler(argv: list[str]) -> int:
    """Create a worktree and start the agent or a shell in it."""
    return add.cli(parse_add(argv))


def _switch_handler(argv: list[str]) -> int:
    """Parse arguments for `just worktree::switch` and run the worktree switcher."""
    parsed = make_parser(
        RecipeHelp(
            "worktree",
            "switch",
            "Pick a worktree with fzf and enter it.",
            examples=("just worktree::switch",),
        )
    ).parse_args(argv)
    return switch.cli(parsed)


def _remove_handler(argv: list[str]) -> int:
    """Parse arguments for `just worktree::remove` and remove or queue a worktree."""
    parser = make_parser(
        RecipeHelp(
            "worktree",
            "remove",
            "Mark a worktree and its local branch for deletion, or remove immediately from outside.",
            examples=(
                "just worktree::remove feat/my-change",
                "just worktree::remove feat/my-change --no-confirm",
            ),
        )
    )
    parser.add_argument(
        "target",
        nargs="?",
        default="",
        help="Branch name or worktree path (opens fzf picker when omitted in a TTY).",
    )
    parser.add_argument(
        "--no-confirm",
        action="store_true",
        help="Skip the interactive confirmation prompt when removing from outside the target.",
    )
    return remove.cli(parser.parse_args(argv))


def _drain_handler(argv: list[str]) -> int:
    """Parse arguments for `just worktree::drain` and drain queued removals."""
    parsed = make_parser(
        RecipeHelp(
            "worktree",
            "drain",
            "Delete worktrees previously queued for removal by just worktree::remove.",
            examples=("just worktree::drain",),
        )
    ).parse_args(argv)
    return drain.cli(parsed)


_HANDLERS = {
    "add": _add_handler,
    "switch": _switch_handler,
    "remove": _remove_handler,
    "drain": _drain_handler,
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch a `worktree` module recipe."""
    return dispatch_module("worktree", _HANDLERS, recipe, argv)
