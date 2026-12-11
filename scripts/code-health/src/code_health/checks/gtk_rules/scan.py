"""Two-phase selection, Zig AST inspection, Blueprint sync, and boundary checks."""

from __future__ import annotations

import posixpath
import re
from dataclasses import dataclass, field
from pathlib import Path

from code_health.analysis.metrics import Unit, language_of, measure_file
from code_health.checks.gtk_rules.blp import analyze_blueprints
from code_health.checks.gtk_rules.gir import gir_repository, inherited_property
from code_health.checks.gtk_rules.report import (
    Occurrence,
    ScanState,
    mark_covered,
    mark_missing,
    record_finding,
)
from code_health.checks.gtk_rules.types import (
    BlpTemplate,
    Finding,
    ZigCall,
    ZigClass,
    ZigFileInfo,
    ZigProperty,
    ZigPubFn,
)
from code_health.checks.gtk_rules.zig_ast import analyze_zig
from code_health.core.config import GtkRulesLimits
from code_health.core.context import ScanContext
from code_health.paths.git import read_files_at
from code_health.paths.ignore import ignored_by_patterns

LANGUAGE = "zig"
_PROTOCOL_MEMBERS = frozenset(
    {
        "getGObjectType",
        "new",
        "create",
        "widget",
        "native",
        "run",
        "signals",
    }
)


_WIDGET_HANDLE_RE = re.compile(
    r"\*\s*(?:gtk|adw|webkit)\.(?!Application\b)[A-Z][A-Za-z0-9_]*"
)
_TREE_CRAWL_METHODS = frozenset(
    {
        "getFirstChild",
        "getLastChild",
        "getNextSibling",
        "getPrevSibling",
        "getAncestor",
        "observeChildren",
    }
)
_REMEDIATION_NOTE = (
    "See scripts/code-health/docs/gtk-rules.md for GTK rule details "
    "and refactoring examples."
)


@dataclass(slots=True)
class _Runner:
    """Shared scan state passed across check phases."""

    context: ScanContext
    config: GtkRulesLimits
    state: ScanState
    units_by_path: dict[str, list[Unit]] = field(default_factory=dict)

    def record(self, path: str, findings: list[Finding]) -> None:
        """Record every finding for path against its extracted units."""
        units = self.units_by_path.get(path, [])
        for finding in findings:
            record_finding(self.state, self.config, Occurrence(path, finding, units))


def scoped_paths(context: ScanContext, config: GtkRulesLimits) -> list[str]:
    """Return included Zig files selected by the configured exclusions."""
    return [
        path
        for path in context.head_paths
        if not ignored_by_patterns(path, config.exclude)
        and ignored_by_patterns(path, config.includes)
        and language_of(path) == LANGUAGE
    ]


def ui_paths(context: ScanContext, config: GtkRulesLimits) -> list[str]:
    """Return included Blueprint files selected by their extension."""
    if not config.includes:
        return []
    return [
        path
        for path in context.head_paths
        if not ignored_by_patterns(path, config.exclude)
        and ignored_by_patterns(path, config.includes)
        and path.endswith(".blp")
    ]


def _scan_zig_files(runner: _Runner) -> list[ZigFileInfo]:
    """Phase 1: parse each scoped Zig file once and record local findings."""
    paths = scoped_paths(runner.context, runner.config)
    if not paths:
        runner.state.notes.append("includes matched no Zig files")
    contents = read_files_at(runner.context.repo, runner.context.head_revision, paths)
    infos: list[ZigFileInfo] = []

    for path in paths:
        content = contents.get(path)
        if content is None:
            mark_missing(runner.state, LANGUAGE, path)
            runner.state.notes.append(f"read failed: {path}")
            continue
        metrics = measure_file(path, content, LANGUAGE)
        if metrics.parse_error is not None:
            mark_missing(runner.state, LANGUAGE, path)
            runner.state.notes.append(f"parse failed: {path}: {metrics.parse_error}")
            continue
        mark_covered(runner.state, LANGUAGE)
        info = analyze_zig(path, content)
        infos.append(info)
        runner.units_by_path[path] = metrics.units

        forbid = [Finding(name=call.callee, line=call.line) for call in info.calls]
        runner.record(path, forbid)
        runner.record(path, info.findings)

    if len(contents) < len(paths):
        missing_count = len(paths) - len(contents)
        runner.state.notes.append(f"{missing_count} file(s) could not be read")
    return infos


def _resolve_import(importer: str, target: str) -> str:
    """Resolve a relative Zig @import path against importer's directory."""
    if not target.endswith(".zig"):
        return target
    base = Path(importer).parent.as_posix()
    joined = target if base in ("", ".") else f"{base}/{target}"
    return posixpath.normpath(joined)


def _component_aliases(
    info: ZigFileInfo, classes_by_path: dict[str, list[ZigClass]]
) -> set[str]:
    """Return local import aliases in info that refer to other component files."""
    aliases: set[str] = set()
    for alias, raw_target in info.imports.items():
        resolved = _resolve_import(info.path, raw_target)
        if resolved != info.path and classes_by_path.get(resolved):
            aliases.add(alias)
    return aliases


def _state_component_fields(info: ZigFileInfo, aliases: set[str]) -> dict[str, str]:
    """Map Private field names whose type references an imported component alias."""
    return {
        field_name: alias
        for cls in info.classes
        for field_name, field_type, _ in cls.state_fields
        for alias in aliases
        if alias in field_type
    }


def _local_component_vars(
    info: ZigFileInfo, aliases: set[str], fields: dict[str, str]
) -> dict[tuple[str, str], str]:
    """Track per-function local variables bound to component instances."""
    bindings: dict[tuple[str, str], str] = {}
    for fn_name, var_name, rhs in info.local_vars:
        for alias in aliases:
            if f"{alias}.new(" in rhs or f"{alias}.create(" in rhs:
                bindings[(fn_name, var_name)] = alias
        for field_name, alias in fields.items():
            if f".{field_name}" in rhs:
                bindings[(fn_name, var_name)] = alias
    return bindings


def _disallowed_member_call(
    call_head: str,
    method: str,
    aliases: set[str],
    fields: dict[str, str],
) -> bool:
    """Return whether a member call bypasses the component action/signal protocol."""
    if method in _PROTOCOL_MEMBERS:
        return False
    if call_head in aliases:
        return True
    return any(
        call_head == field_name or call_head.endswith(f".{field_name}.?")
        for field_name in fields
    )


def _cross_widget_findings(info: ZigFileInfo, aliases: set[str]) -> list[Finding]:
    """Collect direct method calls in info that cross component boundaries."""
    fields = _state_component_fields(info, aliases)
    local_vars = _local_component_vars(info, aliases, fields)
    findings: list[Finding] = []
    for call in info.calls:
        if "." not in call.callee:
            continue
        head, method = call.callee.rsplit(".", 1)
        is_local = (call.fn_name, head) in local_vars
        if not (
            (is_local and method not in _PROTOCOL_MEMBERS)
            or _disallowed_member_call(head, method, aliases, fields)
        ):
            continue
        findings.append(
            Finding(
                name=call.callee,
                line=call.line,
                rule_id="cross-widget-call",
                unit=call.fn_name,
                canonical=(
                    "Communicate across custom widgets using `activateAction*` "
                    "or signals rather than calling public methods directly."
                ),
            )
        )
    return findings


def _check_non_protocol_pub_fns(runner: _Runner, infos: list[ZigFileInfo]) -> None:
    """Forbid non-protocol public methods on GObject component classes."""
    for info in infos:
        findings = [
            Finding(
                name=f"{cls.name}.{fn_name}",
                line=line,
                rule_id="non-protocol-pub-fn",
                unit=cls.name,
                canonical=(
                    f"Keep `{fn_name}` non-pub on {cls.name}; expose commands "
                    "via actions (`win.*`, `app.*`, `view.*`, `page.*`)."
                ),
            )
            for cls in info.classes
            for fn_name, line in cls.pub_fns
            if fn_name not in _PROTOCOL_MEMBERS
        ]
        if findings:
            runner.record(info.path, findings)


def _check_cross_widget_calls(runner: _Runner, infos: list[ZigFileInfo]) -> None:
    """Flag direct method calls across custom component boundaries."""
    classes_by_path = {info.path: info.classes for info in infos if info.classes}
    for info in infos:
        aliases = _component_aliases(info, classes_by_path)
        if aliases:
            runner.record(info.path, _cross_widget_findings(info, aliases))


def _contains_component_handle(type_text: str, component_names: set[str]) -> bool:
    """Return whether a Zig type expression names a custom component handle."""
    return any(
        re.search(rf"\*\s*{re.escape(name)}\b", type_text) for name in component_names
    )


def _contains_widget_handle(type_text: str, component_names: set[str]) -> bool:
    """Return whether a Zig type expression names a widget or component handle."""
    return bool(_WIDGET_HANDLE_RE.search(type_text)) or _contains_component_handle(
        type_text, component_names
    )


def _strip_self_param(params_text: str) -> str:
    """Drop a leading `self: *Self` or `_: *Self` parameter from a signature."""
    inner = params_text.strip()
    if inner.startswith("(") and inner.endswith(")"):
        inner = inner[1:-1]
    parts = [part.strip() for part in inner.split(",") if part.strip()]
    if parts and re.search(r":\s*\*\s*Self\b", parts[0]):
        parts = parts[1:]
    return ", ".join(parts)


def _pub_fn_handle_finding(sig: ZigPubFn, component_names: set[str]) -> Finding | None:
    """Check one public function signature for widget/component handle escape."""
    if sig.name in ("widget", "native"):
        return None
    params = _strip_self_param(sig.params_text)
    if sig.name in ("new", "create"):
        leaked = _contains_widget_handle(params, component_names)
    else:
        leaked = _contains_widget_handle(params, component_names) or (
            _contains_widget_handle(sig.return_type, component_names)
        )
    if not leaked:
        return None
    label = f"{sig.owner}.{sig.name}" if sig.owner != "<top-level>" else sig.name
    return Finding(
        name=label,
        line=sig.line,
        rule_id="widget-handle-escape",
        unit=sig.owner,
        canonical=(
            f"Do not pass or return widget/component handles via `{label}`; "
            "communicate via actions, signals, or properties."
        ),
    )


def _handle_escape_finding(name: str, line: int, unit: str, canonical: str) -> Finding:
    """Construct one `widget-handle-escape` finding."""
    return Finding(
        name=name,
        line=line,
        rule_id="widget-handle-escape",
        unit=unit,
        canonical=canonical,
    )


def _call_handle_finding(call: ZigCall, names_with_self: set[str]) -> Finding | None:
    """Check one defineSignal or defineProperty call for handle types."""
    if call.callee == "gobject.ext.defineSignal" and len(call.args) >= 4:
        leaked = _contains_widget_handle(
            call.args[2], names_with_self
        ) or _contains_widget_handle(call.args[3], names_with_self)
        if leaked:
            return _handle_escape_finding(
                call.callee,
                call.line,
                call.fn_name,
                "Do not pass widget/component pointers in `defineSignal`; "
                "emit primitive, string, or state values instead.",
            )
    elif call.callee == "gobject.ext.defineProperty" and len(call.args) >= 3:
        if _contains_component_handle(call.args[2], names_with_self):
            return _handle_escape_finding(
                call.callee,
                call.line,
                call.fn_name,
                "Do not expose custom component pointers via "
                "`defineProperty`; bind primitive or standard widget "
                "properties in `.blp`.",
            )
    return None


def _file_handle_findings(
    info: ZigFileInfo, classes_by_path: dict[str, list[ZigClass]]
) -> list[Finding]:
    """Collect all handle-escape findings inside one component Zig file."""
    component_names = _component_aliases(info, classes_by_path) | {
        cls.name for cls in info.classes
    }
    names_with_self = component_names | {"Self"}
    sigs = [sig for cls in info.classes for sig in cls.pub_fn_sigs] + info.pub_fn_sigs
    findings = [
        finding
        for sig in sigs
        if (finding := _pub_fn_handle_finding(sig, component_names)) is not None
    ]
    findings.extend(
        finding
        for call in info.calls
        if (finding := _call_handle_finding(call, names_with_self)) is not None
    )
    return findings


def _check_handle_escapes(runner: _Runner, infos: list[ZigFileInfo]) -> None:
    """Forbid widget/component pointers in public signatures, signals, properties."""
    classes_by_path = {info.path: info.classes for info in infos if info.classes}
    for info in infos:
        if not info.classes:
            continue
        if findings := _file_handle_findings(info, classes_by_path):
            runner.record(info.path, findings)


def _is_tree_crawl_callee(callee: str) -> bool:
    """Return whether callee invokes a GTK widget-tree traversal API."""
    method = callee.rsplit(".", 1)[-1]
    if method in _TREE_CRAWL_METHODS:
        return True
    return method == "getParent" and callee.startswith(("gtk.", "adw."))


def _check_tree_crawls(runner: _Runner, infos: list[ZigFileInfo]) -> None:
    """Forbid traversing widget hierarchies to grab child or ancestor handles."""
    for info in infos:
        findings = [
            Finding(
                name=call.callee,
                line=call.line,
                rule_id="widget-tree-crawl",
                unit=call.fn_name,
                canonical=(
                    f"Avoid `{call.callee}`; declare the needed child in `.blp` "
                    "or communicate via actions and signals."
                ),
            )
            for call in info.calls
            if _is_tree_crawl_callee(call.callee)
        ]
        if findings:
            runner.record(info.path, findings)


def _class_action_only_findings(cls: ZigClass, aliases: set[str]) -> list[Finding]:
    """Collect Rule C findings for one GObject class."""
    return [
        Finding(
            name=f"{cls.name}.Private.{field_name}",
            line=line,
            rule_id="action-only-component-field",
            unit=cls.name,
            canonical=(
                f"Change `{cls.name}.Private.{field_name}` from "
                f"`{field_type}` to `?*gtk.Widget` since it is only "
                "used with `.widget()` in `activateAction*`."
            ),
        )
        for field_name, field_type, line in cls.state_fields
        if field_name in cls.action_only_fields
        and any(alias in field_type for alias in aliases)
    ]


def _check_action_only_component_fields(
    runner: _Runner, infos: list[ZigFileInfo]
) -> None:
    """Require component-typed Private fields used only for actions to be Widget."""
    classes_by_path = {info.path: info.classes for info in infos if info.classes}
    for info in infos:
        aliases = _component_aliases(info, classes_by_path)
        if not aliases:
            continue
        findings = [
            finding
            for cls in info.classes
            for finding in _class_action_only_findings(cls, aliases)
        ]
        if findings:
            runner.record(info.path, findings)


def _normalize_zig_parent(parent_type: str | None) -> str | None:
    """Convert `adw.ApplicationWindow` -> `AdwApplicationWindow` for UI matching."""
    if not parent_type or "." not in parent_type:
        return parent_type
    parts = parent_type.split(".")
    return "".join(part[:1].upper() + part[1:] for part in parts)


def _check_translation_domains(runner: _Runner, templates: list[BlpTemplate]) -> None:
    """Ensure every Blueprint template with _() declares a consistent domain."""
    domains: set[str] = set()
    for tpl in templates:
        if not tpl.uses_translation:
            continue
        if not tpl.domain:
            runner.record(
                tpl.blp_path,
                [
                    Finding(
                        name=tpl.blp_path,
                        line=1,
                        rule_id="missing-translation-domain",
                        unit=tpl.blp_path,
                        canonical=(
                            'Declare `translation-domain "...";` in Blueprint files '
                            "that use `_()`."
                        ),
                    )
                ],
            )
            continue
        domains.add(tpl.domain)
    if len(domains) > 1:
        first = templates[0].blp_path
        runner.record(
            first,
            [
                Finding(
                    name=", ".join(sorted(domains)),
                    line=1,
                    rule_id="translation-domain-mismatch",
                    unit=first,
                    canonical=(
                        "Use one consistent translation-domain across .blp files."
                    ),
                )
            ],
        )


def _match_template(
    cls: ZigClass,
    by_ui_name: dict[str, BlpTemplate],
    by_class: dict[str, BlpTemplate],
) -> BlpTemplate | None:
    """Find the compiled Blueprint template corresponding to a ZigClass."""
    if cls.template_resource:
        ui_name = Path(cls.template_resource).name
        if ui_name in by_ui_name:
            return by_ui_name[ui_name]
    return by_class.get(cls.gtype_name)


def _sync_header_and_children(cls: ZigClass, tpl: BlpTemplate) -> list[Finding]:
    """Check template class/parent and bound child ids against Blueprint."""
    findings: list[Finding] = []
    if tpl.template_class and tpl.template_class != cls.gtype_name:
        findings.append(
            Finding(
                name=f"{cls.gtype_name} != {tpl.template_class}",
                line=cls.line,
                rule_id="template-class-mismatch",
                unit=cls.name,
                canonical=(
                    f"Align Zig GType `{cls.gtype_name}` with Blueprint "
                    f"template `{tpl.template_class}`."
                ),
            )
        )
    expected_parent = _normalize_zig_parent(cls.parent_type)
    if (
        tpl.template_parent
        and expected_parent
        and tpl.template_parent != expected_parent
    ):
        findings.append(
            Finding(
                name=f"{expected_parent} != {tpl.template_parent}",
                line=cls.line,
                rule_id="template-parent-mismatch",
                unit=cls.name,
                canonical=(
                    f"Align Zig `Parent` ({cls.parent_type}) with Blueprint "
                    f"template parent `{tpl.template_parent}`."
                ),
            )
        )

    state_names = {name for name, _, _ in cls.state_fields}
    for child_id, line in (*cls.template_children, *cls.lookup_children):
        if child_id not in tpl.object_ids:
            findings.append(
                Finding(
                    name=child_id,
                    line=line,
                    rule_id="missing-template-child",
                    unit=cls.name,
                    canonical=(
                        f"Add object `{child_id}` to `{tpl.blp_path}` or unbind it."
                    ),
                )
            )
    for child_id, line in cls.template_children:
        if child_id not in state_names:
            findings.append(
                Finding(
                    name=child_id,
                    line=line,
                    rule_id="unbound-template-child",
                    unit=cls.name,
                    canonical=f"Add `{child_id}` field to `{cls.name}.Private`.",
                )
            )
    return findings


def _sync_callbacks(
    runner: _Runner,
    zig_path: str,
    cls: ZigClass,
    tpl: BlpTemplate,
) -> None:
    """Verify two-way correspondence of template callbacks and UI signal handlers."""
    ui_handlers = set(tpl.signal_handlers)
    zig_callbacks = {cb for cb, _ in cls.bound_callbacks}
    runner.record(
        zig_path,
        [
            Finding(
                name=cb_name,
                line=line,
                rule_id="unused-template-callback",
                unit=cls.name,
                canonical=(
                    f"Bind `{cb_name}` in `{tpl.blp_path}` or remove "
                    "`bindTemplateCallback`."
                ),
            )
            for cb_name, line in cls.bound_callbacks
            if cb_name not in ui_handlers
        ],
    )
    runner.record(
        tpl.blp_path,
        [
            Finding(
                name=handler,
                line=1,
                rule_id="missing-template-callback",
                unit=tpl.blp_path,
                canonical=(
                    f"Bind signal handler `{handler}` in `{zig_path}` with "
                    "`class.bindTemplateCallback`."
                ),
            )
            for handler in tpl.signal_handlers
            if handler not in zig_callbacks
        ],
    )


def _check_bound_property(
    binding: tuple[str, str],
    props: tuple[dict[str, ZigProperty], set[str]],
    paths: tuple[str, str],
    owner: tuple[str, str | None],
) -> Finding | None:
    """Validate one Blueprint template property binding against Zig properties."""
    prop_name, flags = binding
    by_name, registered = props
    zig_path, blp_path = paths
    cls_name, parent_type = owner
    prop = by_name.get(prop_name)
    if prop is not None and prop.zig_name in registered:
        writable = prop.writable
        source = f"{cls_name}.properties.{prop.zig_name}"
    else:
        # `bind template.<prop>` also reaches properties GTK declares on the
        # parent GType, which the class inherits without any Zig declaration.
        inherited = inherited_property(parent_type, prop_name)
        if inherited is None:
            return Finding(
                name=prop_name,
                line=1,
                rule_id="missing-template-property",
                unit=blp_path,
                canonical=(
                    f"Declare `{prop_name}` in `{cls_name}.properties` and "
                    f"register it in `{zig_path}`."
                ),
            )
        writable = inherited.writable
        source = f"{inherited.owner}.{prop_name}"
    if "bidirectional" in flags.split("|") and not writable:
        return Finding(
            name=prop_name,
            line=1,
            rule_id="readonly-property-bidirectional-bind",
            unit=blp_path,
            canonical=(
                f"`{source}` is read-only; add a setter or drop "
                "`bidirectional` in Blueprint."
            ),
        )
    return None


def _sync_properties(
    runner: _Runner,
    zig_path: str,
    cls: ZigClass,
    tpl: BlpTemplate,
) -> None:
    """Verify Blueprint `bind template.<prop>` targets exist and support bidi."""
    props = (
        {prop.prop_name: prop for prop in cls.properties},
        {prop_name for prop_name, _ in cls.registered_properties},
    )
    blp_findings = [
        finding
        for prop_name, flags in tpl.bound_properties
        if (
            finding := _check_bound_property(
                (prop_name, flags),
                props,
                (zig_path, tpl.blp_path),
                (cls.name, cls.parent_type),
            )
        )
        is not None
    ]
    if blp_findings:
        runner.record(tpl.blp_path, blp_findings)


def _sync_zig_classes(
    runner: _Runner, infos: list[ZigFileInfo], templates: list[BlpTemplate]
) -> None:
    """Match every template-using ZigClass to its compiled Blueprint template."""
    by_ui_name = {tpl.ui_name: tpl for tpl in templates}
    by_class = {tpl.template_class: tpl for tpl in templates if tpl.template_class}
    for info in infos:
        for cls in info.classes:
            if not cls.template_resource:
                continue
            tpl = _match_template(cls, by_ui_name, by_class)
            if tpl is None:
                runner.record(
                    info.path,
                    [
                        Finding(
                            name=cls.template_resource,
                            line=cls.line,
                            rule_id="missing-ui-template",
                            unit=cls.name,
                            canonical=(
                                "Add Blueprint template matching "
                                f"`{cls.template_resource}` to `includes`."
                            ),
                        )
                    ],
                )
                continue
            runner.record(info.path, _sync_header_and_children(cls, tpl))
            _sync_callbacks(runner, info.path, cls, tpl)
            _sync_properties(runner, info.path, cls, tpl)


def _check_blueprints(runner: _Runner, infos: list[ZigFileInfo]) -> list[BlpTemplate]:
    """Compile included Blueprint files and cross-check against Zig classes."""
    paths = ui_paths(runner.context, runner.config)
    if not paths:
        return []
    contents = read_files_at(runner.context.repo, runner.context.head_revision, paths)
    for path in paths:
        if path in contents:
            mark_covered(runner.state, "blueprint")
        else:
            mark_missing(runner.state, "blueprint", path)
            runner.state.notes.append(f"read failed: {path}")

    templates, blp_findings, notes = analyze_blueprints(
        contents, runner.config.lint_rules, runner.config.severity
    )
    runner.state.notes.extend(notes)
    for finding in blp_findings:
        runner.record(finding.name, [finding])

    if not templates:
        return []
    _check_translation_domains(runner, templates)
    _sync_zig_classes(runner, infos, templates)
    if gir_repository() is None:
        runner.state.notes.append(
            "GIR files not found; inherited Blueprint bindings were not resolved"
        )
    return templates


def _action_prefix(full_name: str) -> str:
    """Return the prefix before the first dot in an action name."""
    return full_name.split(".", 1)[0] if "." in full_name else ""


def _owned_prefixes(infos: list[ZigFileInfo]) -> set[str]:
    """Determine action prefixes owned by components in the current scan."""
    prefixes = {reg.prefix for info in infos for reg in info.actions_registered}
    for info in infos:
        for cls in info.classes:
            if cls.parent_type and cls.parent_type.endswith("Application"):
                prefixes.add("app")
            elif cls.parent_type and cls.parent_type.endswith("Window"):
                prefixes.add("win")
    return prefixes


def _check_actions(
    runner: _Runner, infos: list[ZigFileInfo], templates: list[BlpTemplate]
) -> None:
    """Verify action references in Zig and Blueprint resolve to registered actions."""
    owned = _owned_prefixes(infos)
    if not owned:
        return
    registered = {
        f"{reg.prefix}.{reg.name}" for info in infos for reg in info.actions_registered
    }

    for info in infos:
        runner.record(
            info.path,
            [
                Finding(
                    name=use.full_name,
                    line=use.line,
                    rule_id="unregistered-action",
                    unit=use.fn_name,
                    canonical=(
                        f"Register action `{use.full_name}` or fix the action name."
                    ),
                )
                for use in info.actions_used
                if _action_prefix(use.full_name) in owned
                and use.full_name not in registered
            ],
        )

    for tpl in templates:
        runner.record(
            tpl.blp_path,
            [
                Finding(
                    name=action,
                    line=1,
                    rule_id="unregistered-action",
                    unit=tpl.blp_path,
                    canonical=(
                        f"Register action `{action}` referenced in `{tpl.blp_path}`."
                    ),
                )
                for action in tpl.action_names
                if _action_prefix(action) in owned and action not in registered
            ],
        )


def scan(
    context: ScanContext,
    config: GtkRulesLimits,
    state: ScanState,
) -> None:
    """Inspect Zig files and Blueprint templates for GTK coding rules."""
    runner = _Runner(context=context, config=config, state=state)
    infos = _scan_zig_files(runner)
    _check_non_protocol_pub_fns(runner, infos)
    _check_cross_widget_calls(runner, infos)
    _check_handle_escapes(runner, infos)
    _check_tree_crawls(runner, infos)
    _check_action_only_component_fields(runner, infos)
    templates = _check_blueprints(runner, infos)
    _check_actions(runner, infos, templates)
    if state.blockers or state.candidates:
        state.notes.append(_REMEDIATION_NOTE)
