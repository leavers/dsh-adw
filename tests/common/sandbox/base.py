"""Abstract sandbox contract for preparing caches and running pytest."""

from __future__ import annotations

from abc import ABC, abstractmethod
from collections.abc import Mapping
from dataclasses import dataclass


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
