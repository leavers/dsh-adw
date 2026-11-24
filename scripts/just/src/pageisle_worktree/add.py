"""Create a worktree for a branch name or for a task prompt."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NoReturn

from . import gitutil as git
from .drain import drain

# Agent CLIs that can name a branch and then run as the session process.
HARNESSES = ("claude", "codex", "pi")
VALUE_OPTIONS = ("--harness", "--model", "--effort")
# Branch prefixes accepted by the repository's branch naming rule.
CATEGORIES = ("feat", "fix", "perf", "chore", "docs", "refactor", "test")
# Shape of a branch name returned by a harness.
BRANCH_TOKEN = re.compile(r"[a-z][a-z0-9-]*/[a-z0-9][a-z0-9-]*")
# Shape of one lowercase slug segment.
SLUG = re.compile(r"[a-z0-9][a-z0-9-]*\Z")
# Characters that need shell quoting when a directory is printed.
UNSAFE = re.compile(r"[^A-Za-z0-9_./:=+-]")
# Characters outside printable ASCII: such a task description needs a harness.
NON_PRINTABLE = re.compile(r"[^\x20-\x7e]")
# Whitespace also marks a leading-dash argument as a task description.
WHITESPACE = re.compile(r"\s")
# Usage block printed for malformed invocations.
USAGE = (
    "usage: worktree-add <branch|prompt> [--harness claude|codex|pi] "
    "[--model MODEL] [--effort LEVEL] [--go]"
)
# Instruction sent to the harness when the task must name the branch.
NAME_PROMPT = (
    "Create a git branch name for this task. Rules: reply with only the name, "
    "no quotes or explanation; use <category>/<slug> with category one of "
    "feat, fix, perf, chore, docs, refactor, test; lowercase ASCII letters, "
    "digits and hyphens only; at most 50 characters. Task: "
)


class Failure(Exception):
    """A failure that exits with status 1."""


class UsageError(Exception):
    """A malformed invocation; an empty message prints the usage block."""

    def __init__(self, message: str = "") -> None:
        """Keeps an optional detail next to the usage block."""
        super().__init__(message)
        self.message = message


def die(message: str) -> NoReturn:
    """Reports a failure and exits with status 1."""
    raise Failure(message)


def shell_quote(value: str) -> str:
    """Quotes a value for display in a POSIX shell command."""
    return "'" + value.replace("'", "'\\''") + "'"


def quote_arg(value: str) -> str:
    """Quotes only words that are not already safe to paste."""
    return shell_quote(value) if UNSAFE.search(value) else value


def branch_exists(branch: str) -> bool:
    """Reports whether a local or origin branch already uses the name."""
    return git.ref_exists(f"refs/heads/{branch}") or git.ref_exists(
        f"refs/remotes/origin/{branch}"
    )


def branch_token(text: str) -> str:
    """Extracts the first branch-shaped token from agent output."""
    match = BRANCH_TOKEN.search(text.replace("\r", ""))
    return match.group(0) if match else ""


def valid_branch(branch: str) -> bool:
    """Accepts names that follow the project branch convention and length."""
    category, _, slug = branch.partition("/")
    if category not in CATEGORIES or not slug:
        return False
    if not SLUG.fullmatch(slug):
        return False
    return len(branch) <= 50


def generate_name(harness: str, prompt: str) -> str:
    """Asks the selected CLI for a branch name using minimal thinking."""
    commands = {
        "claude": ["claude", "-p", "--effort", "low", "--", prompt],
        "codex": [
            "codex",
            "exec",
            "-c",
            'model_reasoning_effort="minimal"',
            "--",
            prompt,
        ],
        "pi": ["pi", "-p", "--thinking", "off", "--", prompt],
    }
    result = subprocess.run(
        commands[harness], text=True, capture_output=True, check=False
    )
    if result.stderr:
        sys.stderr.write(result.stderr)
    if result.returncode != 0:
        die(f"{harness} could not generate a branch name")
    return result.stdout


def choose_harness(harness: str) -> str:
    """Resolves the agent CLI, auto-detecting when none was requested."""
    if not harness:
        detected = next((name for name in HARNESSES if shutil.which(name)), "")
        if detected:
            return detected
        die("no supported agent CLI found (claude, codex, pi)")
    validate_harness(harness)
    return harness


def validate_harness(harness: str) -> None:
    """Refuses an unknown or missing agent CLI."""
    if harness not in HARNESSES:
        die(f"unsupported harness '{harness}' (claude, codex, pi)")
    if not shutil.which(harness):
        die(f"{harness} not found")


def generated_branch(harness: str, subject: str) -> str:
    """Generates, validates and de-duplicates a branch name for a prompt."""
    raw = generate_name(harness, NAME_PROMPT + subject)
    candidate = branch_token(raw)
    if valid_branch(candidate) and not branch_exists(candidate):
        return candidate
    raw = generate_name(harness, NAME_PROMPT + subject + rejection_feedback(raw))
    candidate = branch_token(raw)
    if valid_branch(candidate) and not branch_exists(candidate):
        return candidate
    return settled_branch(harness, candidate, raw)


def settled_branch(harness: str, candidate: str, raw: str) -> str:
    """Takes the last answer, numbered if needed, or reports it as unusable."""
    if valid_branch(candidate):
        return unique_branch(candidate)
    die(f"no usable branch name from {harness}; last answer: {raw}")


def rejection_feedback(raw: str) -> str:
    """Builds the retry instruction from a rejected answer."""
    lines = raw.splitlines()
    return (
        f" Previous answer rejected: {lines[0] if lines else ''}. Return one branch "
        "name that follows the rules and does not already exist."
    )


def unique_branch(branch: str) -> str:
    """Appends the first free numeric suffix when the name is taken."""
    if not branch_exists(branch):
        return branch
    suffix = 2
    while branch_exists(f"{branch}-{suffix}"):
        suffix += 1
    candidate = f"{branch}-{suffix}"
    if len(candidate) > 50:
        die(f"generated name exceeds 50 characters: {candidate}")
    return candidate


class Arguments:
    """Collects the parsed subject and the agent overrides."""

    def __init__(self) -> None:
        """Starts from the environment overrides."""
        self.harness = os.environ.get("AGENT_HARNESS", "")
        self.model = os.environ.get("AGENT_MODEL", "")
        self.effort = os.environ.get("AGENT_EFFORT", "")
        self.agent_flag = False
        self.go = False
        self.subject = ""

    def set_subject(self, value: str) -> None:
        """Records the single positional argument."""
        if self.subject:
            raise UsageError(f"unexpected argument {value}")
        self.subject = value


def parse_arguments(argv: list[str]) -> tuple[str, str, str, str, bool, bool]:
    """Returns subject, harness, model, effort, agent flag and go flag."""
    arguments = Arguments()
    index = 0
    while index < len(argv):
        index = read_argument(argv, index, arguments)
    if not arguments.subject:
        raise UsageError
    return (
        arguments.subject,
        arguments.harness,
        arguments.model,
        arguments.effort,
        arguments.agent_flag,
        arguments.go,
    )


def read_argument(argv: list[str], index: int, arguments: Arguments) -> int:
    """Consumes one argument and returns the index to read next."""
    argument = argv[index]
    if argument in VALUE_OPTIONS:
        return read_option(argv, index, arguments)
    if argument == "--go":
        arguments.go = True
    elif argument == "--":
        read_prompt(argv[index + 1 :], arguments)
        return len(argv)
    elif argument.startswith("--"):
        raise UsageError(f"unknown option {argument}")
    elif argument.startswith("-"):
        check_dashed(argument)
        arguments.set_subject(argument)
    else:
        arguments.set_subject(argument)
    return index + 1


def read_option(argv: list[str], index: int, arguments: Arguments) -> int:
    """Reads the value of a harness, model or effort option."""
    if index + 1 >= len(argv):
        raise UsageError
    arguments.agent_flag = True
    value = argv[index + 1]
    if argv[index] == "--harness":
        arguments.harness = value
    elif argv[index] == "--model":
        arguments.model = value
    else:
        arguments.effort = value
    return index + 1


def read_prompt(rest: list[str], arguments: Arguments) -> None:
    """Reads the prompt that follows `--` and refuses any extra value."""
    if len(rest) > 1:
        raise UsageError(f"unexpected argument {rest[1]}")
    if not rest:
        raise UsageError
    arguments.set_subject(rest[0])


def check_dashed(argument: str) -> None:
    """Accepts a dashed prompt but refuses an unknown short option."""
    if not (WHITESPACE.search(argument) or NON_PRINTABLE.search(argument)):
        raise UsageError(f"unknown option {argument}")


def add_arguments(harness: str, model: str, effort: str) -> list[str]:
    """Builds the CLI flags that follow the harness command."""
    extra: list[str] = []
    if model:
        extra += ["--model", model]
    if harness == "claude" and effort:
        extra += ["--effort", "low" if effort == "off" else effort]
    elif harness == "codex" and effort:
        extra += [
            "-c",
            f'model_reasoning_effort="{"minimal" if effort == "off" else effort}"',
        ]
    elif harness == "pi" and effort:
        extra += ["--thinking", effort]
    return extra


def run(argv: list[str]) -> int:
    """Creates the worktree and hands the terminal to the chosen shell or CLI."""
    subject, harness, model, effort, agent_flag, go = parse_arguments(argv)

    # A queued worktree is about to disappear; do not start new work from one.
    current = git.run_git("rev-parse", "--abbrev-ref", "HEAD")
    name = current.stdout.strip() if current.returncode == 0 else ""
    if name.startswith("dropped/"):
        die("this worktree is queued for removal; run worktree-add from another one")
    drain()

    prompt_mode = bool(re.search(r"\s", subject) or NON_PRINTABLE.search(subject))
    if not prompt_mode:
        if agent_flag or go:
            print(
                "worktree-add: --harness, --model, --effort and --go need a prompt "
                "argument (a prompt must contain a space or non-ASCII text)",
                file=sys.stderr,
            )
            return 2
        branch = subject
    else:
        harness = choose_harness(harness)
        branch = generated_branch(harness, subject)

    created = subprocess.run(
        [
            "git",
            "gtr",
            "new",
            branch,
            "--from-current",
            "--no-fetch",
            "--track",
            "none",
            "--yes",
        ],
        stdout=sys.stderr,
        check=False,
    )
    if created.returncode != 0:
        die(f"git gtr new {branch} failed")
    directory = Path(git.check_git("gtr", "go", branch).strip())

    if not prompt_mode:
        # Only an interactive terminal gets a subshell; scripts receive the path.
        if sys.stdin.isatty():
            os.chdir(directory)
            shell = os.environ.get("SHELL") or "sh"
            os.execvpe(shell, [shell, "-i"], os.environ)
        print(directory)
        return 0

    extra = add_arguments(harness, model, effort)
    if sys.stdin.isatty():
        os.chdir(directory)
        command = [harness, *extra]
        if go:
            command += ["--", subject]
        os.execvp(harness, command)

    print(directory)
    command = ["cd", quote_arg(str(directory)), "&&", harness]
    for argument in extra:
        command.append(quote_arg(argument))
    if go:
        command += ["--", quote_arg(subject)]
    print(" ".join(command))
    return 0


def main() -> int:
    """Runs the command and turns refusals into exit statuses."""
    try:
        return run(sys.argv[1:])
    except UsageError as error:
        if error.message:
            print(f"worktree-add: {error.message}", file=sys.stderr)
        else:
            print(USAGE, file=sys.stderr)
        return 2
    except (Failure, git.GitError) as error:
        print(f"worktree-add: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
