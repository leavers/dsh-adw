"""Abstract sandbox contract for preparing caches and running pytest."""

from __future__ import annotations

import os
from abc import ABC, abstractmethod
from collections.abc import Mapping
from dataclasses import dataclass

GITHUB_ENV_KEYS = ("GITHUB_ACTIONS", "GITHUB_JOB")


def github_env(environ: Mapping[str, str] = os.environ) -> dict[str, str]:
    """Forward native GitHub CI identity variables into an isolated sandbox."""
    return {key: environ[key] for key in GITHUB_ENV_KEYS if key in environ}


@dataclass(frozen=True)
class RunOptions:
    """One sandbox preparation or test invocation."""

    prepare: bool = False
    show: bool = False
    args: tuple[str, ...] = ()
    extra_env: Mapping[str, str] | None = None
    interactive: bool = False


class BaseSandbox(ABC):
    """Prepare dependencies or run pytest inside an isolated outer boundary."""

    name: str

    @abstractmethod
    def run(self, options: RunOptions) -> int:
        """Prepare caches or execute pytest with `options` and return its exit code."""
