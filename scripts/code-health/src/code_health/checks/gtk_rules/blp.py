"""Blueprint compilation, lint, and XML metadata extraction."""

from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

from code_health.checks.gtk_rules.a11y import analyze_a11y
from code_health.checks.gtk_rules.types import BlpTemplate, Finding, Severity

_ANSI_RE = re.compile(r"\x1b(?:\][^\x1b\x07]*(?:\x07|\x1b\\)|\[[0-9;]*[mK])")
_LINT_LOC_RE = re.compile(r"^at\s+(.+?)\s+line\s+(\d+)\s+column\s+\d+:")
_LINT_MSG_RE = re.compile(r"^(?:warning|error):\s+(.+?)(?:\s{2,}\S+)?$")


def _strip_ansi(text: str) -> str:
    """Remove ANSI color and hyperlink escape sequences."""
    return _ANSI_RE.sub("", text)


def _write_inputs(root: Path, files: dict[str, str]) -> list[str]:
    """Write snapshot Blueprint files into a temporary directory."""
    written: list[str] = []
    for rel_path in sorted(files):
        target = root / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(files[rel_path], encoding="utf-8")
        written.append(str(target))
    return written


def _collect_property_meta(
    elem: ET.Element,
    template_class: str | None,
    action_names: list[str],
    bound_properties: list[tuple[str, str]],
) -> None:
    """Record action-name and template property bindings from a UI property tag."""
    if elem.attrib.get("name") == "action-name" and elem.text and elem.text.strip():
        action_names.append(elem.text.strip())
    if (
        template_class
        and elem.attrib.get("bind-source") == template_class
        and (bind_prop := elem.attrib.get("bind-property"))
    ):
        bound_properties.append((bind_prop, elem.attrib.get("bind-flags", "")))


def _parse_ui_xml(blp_path: str, ui_path: Path) -> BlpTemplate:
    """Extract template metadata, objects, signals, and actions from .ui XML."""
    root = ET.fromstring(ui_path.read_text(encoding="utf-8"))
    template = root.find("template")
    template_class = template.attrib.get("class") if template is not None else None
    template_parent = template.attrib.get("parent") if template is not None else None

    object_ids: dict[str, int] = {}
    signal_handlers: list[str] = []
    action_names: list[str] = []
    bound_properties: list[tuple[str, str]] = []
    uses_translation = False

    for elem in root.iter():
        if elem.attrib.get("translatable") == "yes":
            uses_translation = True
        if elem.tag == "object" and (obj_id := elem.attrib.get("id")):
            object_ids[obj_id] = 1
        elif elem.tag == "signal" and (handler := elem.attrib.get("handler")):
            signal_handlers.append(handler)
        elif elem.tag == "closure" and (handler := elem.attrib.get("function")):
            signal_handlers.append(handler)
        elif (
            elem.tag == "lookup"
            and template_class
            and (elem.text or "").strip() == template_class
            and (prop_name := elem.attrib.get("name"))
        ):
            bound_properties.append((prop_name, ""))
        elif elem.tag == "property":
            _collect_property_meta(elem, template_class, action_names, bound_properties)

    return BlpTemplate(
        blp_path=blp_path,
        ui_name=ui_path.name,
        domain=root.attrib.get("domain"),
        uses_translation=uses_translation,
        template_class=template_class,
        template_parent=template_parent,
        object_ids=object_ids,
        signal_handlers=signal_handlers,
        action_names=action_names,
        bound_properties=bound_properties,
    )


def _run_lint(
    compiler: str,
    in_root: Path,
    lint_rules: list[str],
    severity: Severity,
) -> tuple[list[Finding], str | None]:
    """Run allowlisted `blueprint-compiler lint` rules and convert to findings."""
    if not lint_rules:
        return [], None
    input_paths = sorted(str(path) for path in in_root.rglob("*.blp"))
    cmd = [compiler, "lint"]
    for rule in lint_rules:
        cmd.extend(["-r", rule])
    cmd.extend(input_paths)
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    findings = _parse_lint_diagnostics(
        _strip_ansi(proc.stdout + "\n" + proc.stderr), in_root, severity
    )
    # A blueprint-compiler older than 0.20 has no `lint` subcommand and exits
    # without a diagnostic location, which would turn these checks off silently.
    if proc.returncode == 0 or findings:
        return findings, None
    note = (
        "blueprint-compiler lint reported no findings but exited "
        f"{proc.returncode}; upgrade blueprint-compiler to 0.20 or later"
    )
    return findings, note


def _parse_lint_diagnostics(
    output: str, in_root: Path, severity: Severity
) -> list[Finding]:
    """Parse blueprint-compiler lint text output into per-location findings."""
    findings: list[Finding] = []
    pending_msg: str | None = None
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if msg_match := _LINT_MSG_RE.match(line):
            pending_msg = msg_match.group(1).strip()
            continue
        if loc_match := _LINT_LOC_RE.match(line):
            raw_path = Path(loc_match.group(1))
            try:
                rel = raw_path.relative_to(in_root).as_posix()
            except ValueError:
                rel = raw_path.as_posix()
            line_no = int(loc_match.group(2))
            message = pending_msg or "Blueprint lint diagnostic"
            findings.append(
                Finding(
                    name=rel,
                    line=line_no,
                    rule_id="blp-lint",
                    severity=severity,
                    unit=rel,
                    canonical=message,
                )
            )
            pending_msg = None
    return findings


def analyze_blueprints(
    files: dict[str, str],
    lint_rules: list[str],
    severity: Severity,
) -> tuple[list[BlpTemplate], list[Finding], list[str]]:
    """Compile snapshot Blueprint files and extract templates and lint findings."""
    if not files:
        return [], [], []
    compiler = shutil.which("blueprint-compiler")
    if compiler is None:
        return [], [], ["blueprint-compiler not found; skipped Blueprint checks"]

    templates: list[BlpTemplate] = []
    findings: list[Finding] = []
    notes: list[str] = []

    with tempfile.TemporaryDirectory(prefix="code-health-blp-") as tmp_dir:
        in_root = Path(tmp_dir) / "in"
        out_root = Path(tmp_dir) / "out"
        in_root.mkdir()
        out_root.mkdir()
        input_paths = _write_inputs(in_root, files)

        proc = subprocess.run(
            [compiler, "batch-compile", str(out_root), str(in_root), *input_paths],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            err = _strip_ansi(proc.stderr or proc.stdout).strip()
            first = sorted(files)[0]
            findings.append(
                Finding(
                    name=first,
                    line=1,
                    rule_id="blp-compile-error",
                    severity="blocker",
                    unit=first,
                    canonical=f"blueprint-compiler batch-compile failed: {err}",
                )
            )
            return templates, findings, notes

        for blp_path in sorted(files):
            ui_path = out_root / Path(blp_path).with_suffix(".ui")
            if ui_path.is_file():
                templates.append(_parse_ui_xml(blp_path, ui_path))
                findings.extend(
                    analyze_a11y(blp_path, ui_path, severity, files[blp_path])
                )

        lint_findings, lint_note = _run_lint(compiler, in_root, lint_rules, severity)
        findings.extend(lint_findings)
        if lint_note:
            notes.append(lint_note)

    return templates, findings, notes
