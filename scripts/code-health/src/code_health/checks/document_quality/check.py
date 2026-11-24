"""Markdown documentation size and link checks."""

from __future__ import annotations

import re
from dataclasses import dataclass

from code_health.core.context import ScanContext
from code_health.core.models import Blocker, Candidate, CheckResult
from code_health.paths.git import FileChange, read_at
from code_health.paths.ignore import ignored_by_patterns
from code_health.paths.segments import normalize_segments

_TOKEN = re.compile(r"\s+|[A-Za-z0-9'’_-]+|[^\sA-Za-z0-9'’_-]")
_LINK = re.compile(r"(?<!!)\[[^\]]*\]\(([^)]+)\)")
_FENCE = re.compile(r"```.*?```|~~~.*?~~~", re.S)
_INLINE_CODE = re.compile(r"`[^`\n]*`")
_TASK = re.compile(r"^\s*- \[[ xX]\] ")
_HEADING = re.compile(r"^## ")
_TAGS = re.compile(r"^\s+- \*\*Tags\*\*:")


def _is_cjk(character: str) -> bool:
    """Return whether one character is CJK or a Japanese/Korean script."""
    code = ord(character)
    return (
        0x3040 <= code <= 0x30FF
        or 0x3400 <= code <= 0x4DBF
        or 0x4E00 <= code <= 0x9FFF
        or 0xAC00 <= code <= 0xD7AF
        or 0xF900 <= code <= 0xFAFF
    )


def readme_units(content: str) -> int:
    """Count one unit per Latin word or symbol, half per CJK character."""
    count = 0.0
    for token in _TOKEN.findall(content):
        if token.isspace():
            continue
        if len(token) == 1 and _is_cjk(token):
            count += 0.5
        else:
            count += 1
    return round(count)


def _flush_block(output: list[str], block: list[str] | None, draft: bool) -> None:
    """Append a finished task block unless it was marked draft."""
    if block is not None and not draft:
        output.extend(block)


def strip_draft_tasks(content: str) -> str:
    """Drop task blocks whose Tags line marks them as draft."""
    output: list[str] = []
    block: list[str] | None = None
    draft = False
    for line in content.split("\n"):
        task = bool(_TASK.match(line))
        heading = bool(_HEADING.match(line))
        if task or heading:
            _flush_block(output, block, draft)
            block = None
            draft = False
        if task:
            block = [line]
            continue
        if heading:
            output.append(line)
            continue
        if block is None:
            output.append(line)
            continue
        block.append(line)
        draft = draft or bool(
            _TAGS.match(line) and ("*draft*" in line or "_draft_" in line)
        )
    _flush_block(output, block, draft)
    return "\n".join(output)


def _relative_href(path: str, href: str) -> str | None:
    """Resolve a relative Markdown link, ignoring external/dynamic URLs."""
    if not href or re.match(r"^[a-z][a-z0-9+.-]*:|#", href, re.IGNORECASE):
        return None
    if re.search(r"[{}<>$]|\.\.\.", href):
        return None
    clean = href.split("#")[0]
    if not clean:
        return None
    try:
        decoded = unquote(clean)
    except ValueError:
        decoded = clean
    if decoded.startswith("/"):
        base = decoded[1:]
    else:
        parent = path.split("/")[:-1]
        base = "/".join([*parent, decoded])
    return normalize_segments(base)


def unquote(value: str) -> str:
    """Decode percent escapes without turning malformed input into an error."""
    from urllib.parse import unquote as decode

    return decode(value)


def broken_links(path: str, content: str, files: set[str]) -> list[str]:
    """Return Markdown links that point at missing paths."""
    broken: list[str] = []
    seen: set[str] = set()
    text = _INLINE_CODE.sub("", _FENCE.sub("", content))
    for match in _LINK.finditer(text):
        href = match.group(1).strip().split()[0]
        resolved = _relative_href(path, href)
        if resolved is None or resolved.startswith(".agents/local/"):
            continue
        if resolved in seen:
            continue
        seen.add(resolved)
        exists = resolved in files or any(
            file.startswith(f"{resolved}/") for file in files
        )
        if not exists:
            broken.append(f"{path} -> {href}")
    return broken


def _nonblank(content: str) -> int:
    """Count nonblank physical lines."""
    return sum(1 for line in content.split("\n") if line.strip())


@dataclass(slots=True)
class SignalInput:
    """One document and the limits used to evaluate it."""

    path: str
    content: str
    base_content: str | None
    before: int
    after: int
    readme_limit: int
    check_growth: bool


def _document_signals(data: SignalInput) -> list[Candidate]:
    """Return README growth and length candidates for one file."""
    candidates: list[Candidate] = []
    if (
        re.search(r"(^|/)(AGENTS|README)\.md$", data.path)
        and data.check_growth
        and data.after > data.before
    ):
        candidates.append(
            Candidate(
                id=f"doc-growth|{data.path}|-",
                category="doc-growth",
                path=data.path,
                value=data.after - data.before,
                limit=0,
                state="introduced",
                detail=(
                    f"documentation grew by {data.after - data.before} nonblank lines"
                ),
            )
        )
    if re.search(r"(^|/)README\.md$", data.path):
        units = readme_units(data.content)
        if units > data.readme_limit:
            base_units = readme_units(data.base_content) if data.base_content else 0
            candidates.append(
                Candidate(
                    id=f"doc-length|{data.path}|-",
                    category="doc-length",
                    path=data.path,
                    value=units,
                    limit=data.readme_limit,
                    state=(
                        "existing" if base_units > data.readme_limit else "introduced"
                    ),
                    detail=f"{units} units (limit {data.readme_limit})",
                )
            )
    return candidates


def _base_document(context: ScanContext, change: FileChange) -> str | None:
    """Read the base version of a changed document."""
    if not context.base_revision:
        return None
    return read_at(context.repo, context.base_revision, change.from_path or change.path)


def _document_result(
    context: ScanContext, change: FileChange, files: set[str]
) -> CheckResult:
    """Evaluate one changed Markdown file."""
    if not change.path.endswith(".md") or ignored_by_patterns(
        change.path, context.config.document_quality.excludes
    ):
        return CheckResult()
    content = read_at(context.repo, context.head_revision, change.path)
    if content is None:
        return CheckResult()
    checked = strip_draft_tasks(content) if change.path == "TASKS.md" else content
    blockers = [
        Blocker(id=f"broken-link|{broken}", kind="broken-link", detail=broken)
        for broken in broken_links(change.path, checked, files)
    ]
    base_content = _base_document(context, change)
    candidates = _document_signals(
        SignalInput(
            path=change.path,
            content=content,
            base_content=base_content,
            before=_nonblank(base_content) if base_content else 0,
            after=_nonblank(content),
            readme_limit=context.config.document_quality.max_readme_units,
            check_growth=context.mode != "full",
        )
    )
    return CheckResult(candidates=candidates, blockers=blockers)


def invoke(context: ScanContext) -> CheckResult:
    """Check Markdown links and README size on changed files."""
    files = set(context.all_head_paths)
    candidates: list[Candidate] = []
    blockers: list[Blocker] = []
    for change in context.changes:
        result = _document_result(context, change, files)
        candidates.extend(result.candidates)
        blockers.extend(result.blockers)
    return CheckResult(candidates=candidates, blockers=blockers)
