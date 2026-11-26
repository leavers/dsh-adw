"""Parse and run the Python commands used by the root justfile."""

import os
from argparse import ArgumentParser, ArgumentTypeError

from .worktree import add, drain, remove


def nonempty_subject(subject: str) -> str:
    """Reject an empty branch or prompt before dispatch."""
    if not subject:
        raise ArgumentTypeError("worktree-add requires a nonempty branch or prompt")
    return subject


def build_parser() -> ArgumentParser:
    """Describe the worktree commands, their options and environment defaults."""
    parser = ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    create = commands.add_parser(
        "worktree-add", help="create a worktree and start an agent", allow_abbrev=False
    )
    create.set_defaults(handler=add.cli)
    create.add_argument("subject", metavar="BRANCH_OR_PROMPT", type=nonempty_subject)
    create.add_argument(
        "--harness",
        metavar="{" + ",".join(add.HARNESSES) + "}",
        default=os.environ.get("AGENT_HARNESS", ""),
    )
    create.add_argument("--model", default=os.environ.get("AGENT_MODEL", ""))
    create.add_argument("--effort", default=os.environ.get("AGENT_EFFORT", ""))
    create.add_argument(
        "--go", action="store_true", help="send the prompt to the agent"
    )

    delete = commands.add_parser(
        "worktree-remove",
        help="remove a worktree and its local branch",
        description="Queue removal when run inside the target worktree.",
        epilog="Removal deletes uncommitted files in the worktree.",
        allow_abbrev=False,
    )
    delete.set_defaults(handler=remove.cli)
    delete.add_argument("target", nargs="?", default="", metavar="BRANCH_OR_PATH")
    delete.add_argument(
        "--no-confirm",
        action="store_true",
        help="remove without asking, even from inside the target worktree",
    )
    commands.add_parser("worktree-drain", help="remove queued worktrees").set_defaults(
        handler=drain.cli
    )
    return parser


def main() -> int:
    """Dispatch a validated command without starting Git for help or syntax errors."""
    args = build_parser().parse_args()
    return args.handler(args)


if __name__ == "__main__":
    raise SystemExit(main())
