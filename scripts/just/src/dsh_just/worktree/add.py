"""Create a worktree for a branch name or for a task prompt."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from argparse import Namespace
from pathlib import Path
from typing import NoReturn

from . import gitutil as git
from .drain import drain

# Agent CLIs that can name a branch and then run as the session process.
HARNESSES = ("claude", "codex", "pi", "agy")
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
# Instruction sent to the harness when the task must name the branch.
NAME_PROMPT = (
    "Create a git branch name for this task. Rules: reply with only the name, "
    "no quotes or explanation; use <category>/<slug> with category one of "
    "feat, fix, perf, chore, docs, refactor, test; lowercase ASCII letters, "
    "digits and hyphens only; at most 50 characters. Task: "
)


class Failure(Exception):
    """A failure that exits with status 1."""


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
        "agy": ["agy", "--effort", "low", "-p", prompt],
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
    """Resolves the agent CLI: the flag, the local setting, then a probe."""
    if not harness:
        harness = os.environ.get("AGENT_HARNESS", "").strip()
    if not harness:
        detected = next((name for name in HARNESSES if shutil.which(name)), "")
        if detected:
            return detected
        die(f"no supported agent CLI found ({', '.join(HARNESSES)})")
    validate_harness(harness)
    return harness


def validate_harness(harness: str) -> None:
    """Refuses an unknown or missing agent CLI."""
    if harness not in HARNESSES:
        die(f"unsupported harness '{harness}' ({', '.join(HARNESSES)})")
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


def add_arguments(harness: str, model: str, effort: str) -> list[str]:
    """Builds the CLI flags that follow the harness command."""
    extra: list[str] = []
    if model:
        extra += ["--model", model]
    if not effort:
        return extra
    if harness in ("claude", "agy"):
        extra += ["--effort", "low" if effort == "off" else effort]
    elif harness == "codex":
        extra += [
            "-c",
            f'model_reasoning_effort="{"minimal" if effort == "off" else effort}"',
        ]
    elif harness == "pi":
        extra += ["--thinking", effort]
    return extra


def launch_command(
    harness: str, extra: list[str], subject: str, include_prompt: bool
) -> list[str]:
    """Builds the harness invocation for TTY exec or shell display."""
    command = [harness, *extra]
    if not include_prompt:
        return command
    if harness == "agy":
        return [*command, "-i", subject]
    return [*command, "--", subject]


# Untracked local agent state copied into each new worktree via
# `shutil.copytree(..., symlinks=True)` so symlinks into dotfiles stay live.
LOCAL_DIRS = (".agents/local", ".agents/skills", ".pi")
# Untracked local Kata bindings symlinked from the main worktree so `kata` works
# inside each worktree without duplicating configuration files.
LOCAL_LINKS = (".kata.toml", ".kata.local.toml")


def worktrees_dir() -> Path:
    """Resolves the parent directory for new worktrees relative to the main worktree."""
    main = git.main_worktree()
    for key in ("worktrees.dir", "gtr.worktrees.dir"):
        configured = git.run_git("config", "--get", key)
        value = configured.stdout.strip()
        if configured.returncode == 0 and value:
            path = Path(value).expanduser()
            return path if path.is_absolute() else (main / path).resolve()
    return (main.parent / ".worktrees" / main.name).resolve()


def worktree_path(branch: str) -> Path:
    """Maps a branch name to its worktree directory using '-' for '/'."""
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", branch).strip("-") or "worktree"
    return worktrees_dir() / slug


def create_worktree(branch: str) -> Path:
    """Creates a worktree for a new or existing local branch using native git."""
    directory = worktree_path(branch)
    if directory.exists():
        die(f"worktree path already exists: {directory}")
    directory.parent.mkdir(parents=True, exist_ok=True)
    args = ["worktree", "add"]
    if not git.ref_exists(f"refs/heads/{branch}"):
        args += ["-b", branch, str(directory), "HEAD"]
    else:
        args += [str(directory), branch]
    created = subprocess.run(["git", *args], stdout=sys.stderr, check=False)
    if created.returncode != 0:
        die(f"git {' '.join(args)} failed")
    return directory


def copy_local_dirs(directory: Path) -> None:
    """Copies untracked agent directories while preserving symlinks into dotfiles."""
    source_root = git.main_worktree()
    for name in LOCAL_DIRS:
        source = source_root / name
        target = directory / name
        if not source.is_dir() or target.exists():
            continue
        try:
            shutil.copytree(source, target, symlinks=True)
        except OSError as error:
            print(f"worktree::add: cannot copy {source}: {error}", file=sys.stderr)


def link_local_files(directory: Path) -> None:
    """Symlinks untracked local Kata files from the main worktree."""
    source_root = git.main_worktree()
    for name in LOCAL_LINKS:
        source = source_root / name
        target = directory / name
        if not source.is_file() or target.exists() or target.is_symlink():
            continue
        try:
            target.symlink_to(source)
        except OSError as error:
            print(f"worktree::add: cannot link {source}: {error}", file=sys.stderr)


def enter_shell(directory: Path) -> int:
    """Enters an interactive shell in the new worktree, or prints its path."""
    if not sys.stdin.isatty():
        print(directory)
        return 0
    os.chdir(directory)
    shell = os.environ.get("SHELL") or "sh"
    os.execvp(shell, [shell, "-i"])
    return 0


def run(arguments: Namespace) -> int:
    """Creates the worktree and hands the terminal to the agent CLI or a shell."""
    subject, go, shell = arguments.subject, arguments.go, arguments.shell
    if shell and go:
        print(
            "worktree::add: --go and --shell contradict each other",
            file=sys.stderr,
        )
        return 2
    prompt_mode = bool(WHITESPACE.search(subject) or NON_PRINTABLE.search(subject))
    if not prompt_mode and go:
        print(
            "worktree::add: --go needs a prompt argument (a prompt must contain a "
            "space or non-ASCII text)",
            file=sys.stderr,
        )
        return 2
    # A queued worktree is about to disappear; do not start new work from one.
    current = git.run_git("rev-parse", "--abbrev-ref", "HEAD")
    name = current.stdout.strip() if current.returncode == 0 else ""
    if name.startswith("dropped/"):
        die("this worktree is queued for removal; run worktree::add from another one")
    drain()

    harness = choose_harness(arguments.harness)
    branch = generated_branch(harness, subject) if prompt_mode else subject

    directory = create_worktree(branch)
    copy_local_dirs(directory)
    link_local_files(directory)

    if shell:
        return enter_shell(directory)

    extra = add_arguments(harness, arguments.model, arguments.effort)
    command = launch_command(harness, extra, subject, prompt_mode and go)
    if sys.stdin.isatty():
        os.chdir(directory)
        os.execvp(harness, command)

    print(directory)
    quoted = [quote_arg(part) for part in command]
    print(" ".join(["cd", quote_arg(str(directory)), "&&", *quoted]))
    return 0


def cli(arguments: Namespace) -> int:
    """Runs the command and turns refusals into exit statuses."""
    try:
        return run(arguments)
    except (Failure, git.GitError) as error:
        print(f"worktree::add: {error}", file=sys.stderr)
        return 1
