"""Errors with CLI-visible exit semantics."""


class UsageError(Exception):
    """Invalid command-line usage."""


class ConfigError(Exception):
    """Malformed code-health.toml."""


class GitError(Exception):
    """A Git command failed."""
