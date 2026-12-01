"""Shared result types for all checks."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Literal

Category = Literal[
    "function-size",
    "file-size",
    "complexity",
    "nesting",
    "parameters",
    "scope-size",
    "history",
    "documentation",
    "directory",
    "docs",
    "doc-growth",
    "doc-length",
    "dependency-cycle",
    "broken-link",
    "duplication",
    "gtk-rules",
    "parameter-sanity",
]
State = Literal["introduced", "worsened", "existing"]
BlockerKind = Literal["dependency-cycle", "broken-link", "gtk-rules"]


@dataclass(slots=True)
class Candidate:
    """A review candidate produced by one dimension."""

    id: str
    category: Category
    path: str
    value: int | float
    limit: int | float
    state: State
    detail: str
    unit: str | None = None
    severity: Literal["warning"] | None = None
    blocking: bool = False

    def to_dict(self) -> dict[str, object]:
        """Return the JSON-compatible form."""
        result: dict[str, object] = {
            "id": self.id,
            "category": self.category,
            "path": self.path,
            "value": self.value,
            "limit": self.limit,
            "state": self.state,
            "detail": self.detail,
        }
        if self.unit is not None:
            result["unit"] = self.unit
        if self.severity is not None:
            result["severity"] = self.severity
        if self.blocking:
            result["blocking"] = True
        return result


@dataclass(slots=True)
class Blocker:
    """A finding that always fails the command."""

    id: str
    kind: BlockerKind
    detail: str

    def to_dict(self) -> dict[str, str]:
        """Return the JSON-compatible form."""
        return {"id": self.id, "kind": self.kind, "detail": self.detail}


@dataclass(slots=True)
class Coverage:
    """Parse coverage for the files inspected by a dimension."""

    languages: dict[str, dict[str, int]] = field(default_factory=dict)
    missing: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, object]:
        """Return the JSON-compatible form."""
        return {
            "languages": {
                language: {
                    "files": bucket.get("files", 0),
                    "missing": bucket.get("missing", 0),
                }
                for language, bucket in self.languages.items()
            },
            "missing": self.missing,
        }


@dataclass(slots=True)
class CheckResult:
    """Output of one dimension."""

    candidates: list[Candidate] = field(default_factory=list)
    blockers: list[Blocker] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)
    coverage: Coverage | None = None

    def to_dict(self) -> dict[str, object]:
        """Return the JSON-compatible form."""
        result: dict[str, object] = {
            "candidates": [item.to_dict() for item in self.candidates],
            "blockers": [item.to_dict() for item in self.blockers],
            "notes": self.notes,
        }
        if self.coverage is not None:
            result["coverage"] = self.coverage.to_dict()
        return result


def candidate_id(category: Category, path: str, unit: str | None = None) -> str:
    """Build the stable identifier for one finding."""
    return f"{category}|{path}|{unit or '-'}"
