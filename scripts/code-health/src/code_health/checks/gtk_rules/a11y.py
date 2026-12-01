"""Accessibility naming check over compiled Blueprint widgets.

A control a screen reader stops on must carry the text it reads out, on the
control itself, in a label inside it, or in the row around it. Media widgets are
left to the `missing_descriptive_text` Blueprint lint rule, so the two checks
cover disjoint widget sets.
"""

from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from pathlib import Path

from code_health.checks.gtk_rules.types import Finding, Severity

RULE_ID = "blp-a11y-name"

# Controls an assistive technology stops on. `GtkButton` is left out because the
# upstream `missing_descriptive_text` lint rule already owns it.
_CONTROLS = frozenset(
    {
        "GtkCheckButton",
        "GtkDropDown",
        "GtkEditableLabel",
        "GtkEntry",
        "GtkFontDialogButton",
        "GtkLinkButton",
        "GtkMenuButton",
        "GtkPasswordEntry",
        "GtkScale",
        "GtkSearchEntry",
        "GtkSpinButton",
        "GtkSwitch",
        "GtkToggleButton",
    }
)
# Rows announce their title, which also names the controls inside them.
_ROWS = frozenset(
    {
        "AdwActionRow",
        "AdwButtonRow",
        "AdwComboRow",
        "AdwEntryRow",
        "AdwExpanderRow",
        "AdwPasswordEntryRow",
        "AdwPreferencesRow",
        "AdwSpinRow",
        "AdwSwitchRow",
    }
)
# Properties an assistive technology reads as the control's name.
_NAME_PROPERTIES = ("label", "text", "tooltip-text", "tooltip", "placeholder-text")
# Objects whose text names the control that wraps them.
_TEXT_OBJECTS = frozenset({"GtkLabel", "GtkInscription", "AdwButtonContent"})


# Objects whose label names the controls inside them.
_LABELLED_ANCESTORS = frozenset({"GtkExpander"})


def _properties(elem: ET.Element) -> dict[str, str]:
    """Collect the properties set on one object.

    A property filled from a binding is set as far as a static check can tell.
    """
    values: dict[str, str] = {}
    for prop in elem:
        if prop.tag != "property" or not (name := prop.get("name")):
            continue
        bound = prop.get("bind-source") or prop.get("template-source")
        values[name] = (prop.text or "").strip() or ("<bound>" if bound else "")
    return values


def _accessible_names(elem: ET.Element) -> set[str]:
    """Collect the accessibility properties and relations set on one object."""
    return {
        prop.get("name") or ""
        for block in elem
        if block.tag == "accessibility"
        for prop in block
    }


def _has_text(elem: ET.Element) -> bool:
    """Return whether a label inside the control carries the name."""
    return any(
        child.get("class") in _TEXT_OBJECTS
        and any(_properties(child).get(prop) for prop in ("label", "text"))
        for child in elem.iter("object")
    )


def _walks(elem: ET.Element, ancestors: tuple[ET.Element, ...] = ()):
    """Yield every object together with the objects enclosing it."""
    for child in elem:
        if child.tag == "object":
            yield child, ancestors
            inner = (*ancestors, child)
        else:
            inner = ancestors
        yield from _walks(child, inner)


def _skipped(props: dict[str, str], ancestors: tuple[ET.Element, ...]) -> bool:
    """Return whether the check cannot judge this control.

    `menu-model` popovers build their rows from GtkModelButton, which lost its
    accessible name in GTK 4.12, and an explicit role means the author already
    decided how the widget is exposed. A control the template hides is filled in
    by code, which usually sets its text too.
    """
    return (
        "accessible-role" in props
        or props.get("visible") in {"false", "0"}
        or any("menu-model" in _properties(a) for a in ancestors)
    )


def _named(elem: ET.Element, ancestors: tuple[ET.Element, ...]) -> bool:
    """Return whether the control carries a name from any of its sources."""
    props = _properties(elem)
    if _accessible_names(elem) & {"label", "labelled-by"}:
        return True
    if any(props.get(prop) for prop in _NAME_PROPERTIES) or _has_text(elem):
        return True
    return any(_names_inside(ancestor) for ancestor in ancestors)


def _names_inside(elem: ET.Element) -> bool:
    """Return whether an enclosing widget labels what it contains."""
    props = _properties(elem)
    if elem.get("class") in _ROWS:
        return any(props.get(prop) for prop in ("title", "subtitle"))
    return elem.get("class") in _LABELLED_ANCESTORS and bool(props.get("label"))


def _line_of(source: str, ident: str) -> int:
    """Return the line that declares an object id, or the top of the file."""
    if not ident:
        return 1
    match = re.search(rf"\b{re.escape(ident)}\s*\{{", source)
    return source.count("\n", 0, match.start()) + 1 if match else 1


def analyze_a11y(
    blp_path: str,
    ui_path: Path,
    severity: Severity,
    source: str = "",
) -> list[Finding]:
    """Report controls that a screen reader would reach without a name."""
    root = ET.fromstring(ui_path.read_text(encoding="utf-8"))
    findings: list[Finding] = []
    for elem, ancestors in _walks(root):
        widget = elem.get("class") or ""
        if widget not in _CONTROLS or _named(elem, ancestors):
            continue
        if _skipped(_properties(elem), ancestors):
            continue
        ident = elem.get("id") or ""
        label = f"{widget} {ident}".strip()
        findings.append(
            Finding(
                name=blp_path,
                line=_line_of(source, ident),
                rule_id=RULE_ID,
                severity=severity,
                unit=label,
                canonical=(
                    f"{label} reaches a screen reader without a name; add"
                    " accessibility { label | labelled-by } or a tooltip"
                ),
            )
        )
    return findings
