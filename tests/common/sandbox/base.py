"""Abstract sandbox contract for preparing caches and running pytest."""

from __future__ import annotations

from abc import ABC, abstractmethod


class BaseSandbox(ABC):
    """Prepare dependencies or run pytest inside an isolated outer boundary."""

    name: str

    @abstractmethod
    def run(self, prepare: bool, show: bool, args: tuple[str, ...]) -> int:
        """Prepare caches or execute pytest with `args` and return its exit code."""
