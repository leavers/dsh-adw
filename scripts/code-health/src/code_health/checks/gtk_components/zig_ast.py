"""Single-pass Tree-sitter Zig AST extractor for GTK component checks."""

from __future__ import annotations

import re
from collections.abc import Iterator
from dataclasses import dataclass, field
from typing import Any

from tree_sitter_language_pack import (  # pyright: ignore[reportMissingImports]
    get_parser,
)

from code_health.checks.gtk_components.types import (
    Finding,
    ZigActionReg,
    ZigActionUse,
    ZigCall,
    ZigClass,
    ZigFileInfo,
    ZigProperty,
)

_WINDOW_TYPE_RE = re.compile(r"\b(?:gtk\.|adw\.)?(?:Application)?Window\b")
_FIELD_NAME_RE = re.compile(r"\.name\s*=\s*\"([^\"]+)\"")
_IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')
_PROP_REF_RE = re.compile(r'\bproperties\.(@"[^"]+"|[A-Za-z_][A-Za-z0-9_]*\b)')
_LEGACY_CLASS_CALLEES = frozenset(
    {
        "gtk.ext.impl_helpers.bindTemplateChildPrivate",
        "gtk.Widget.Class.bindTemplateCallbackFull",
    }
)


@dataclass(slots=True)
class _ClassScan:
    """Accumulator for calls inside one GObject class body."""

    cls: ZigClass
    info: ZigFileInfo
    group_prefixes: dict[str, str] = field(default_factory=dict)
    pending_actions: list[tuple[str, str, int]] = field(default_factory=list)


def _text(node: Any, source: bytes) -> str:
    """Decode one AST node slice as UTF-8."""
    return source[node.start_byte : node.end_byte].decode("utf-8", errors="replace")


def _unquote(raw: str) -> str | None:
    """Return string literal contents when raw is a plain Zig double-quoted string."""
    stripped = raw.strip()
    if len(stripped) >= 2 and stripped.startswith('"') and stripped.endswith('"'):
        return stripped[1:-1]
    return None


def _ident_name(raw: str) -> str:
    """Strip Zig `@"..."` identifier quoting when present."""
    stripped = raw.strip()
    if len(stripped) >= 3 and stripped.startswith('@"') and stripped.endswith('"'):
        return stripped[2:-1]
    return stripped


def _child_by_type(node: Any, node_type: str) -> Any | None:
    """Return the first direct child matching node_type."""
    for child in node.children:
        if child.type == node_type:
            return child
    return None


def _children_by_type(node: Any, node_type: str) -> list[Any]:
    """Return all direct children matching node_type."""
    return [child for child in node.children if child.type == node_type]


def _walk_with_fn(
    root: Any, source: bytes, initial_fn: str
) -> Iterator[tuple[Any, str]]:
    """Yield `(node, enclosing_fn_name)` in pre-order traversal."""
    stack: list[tuple[Any, str]] = [(root, initial_fn)]
    while stack:
        node, fn_name = stack.pop()
        next_fn = fn_name
        if node.type == "function_declaration":
            ident = _child_by_type(node, "identifier")
            if ident is not None:
                next_fn = _text(ident, source)
        yield node, fn_name
        for child in reversed(node.children):
            stack.append((child, next_fn))


def _call_args(call_node: Any, source: bytes) -> list[str]:
    """Extract named argument strings from a Zig call_expression."""
    arguments = call_node.child_by_field_name("arguments")
    if arguments is None:
        return []
    return [
        _text(child, source).strip() for child in arguments.children if child.is_named
    ]


def _assigned_target(call_node: Any, source: bytes) -> str | None:
    """Return the assigned identifier when a call initializes a variable."""
    parent = call_node.parent
    if parent is None:
        return None
    if parent.type == "variable_declaration":
        ident = _child_by_type(parent, "identifier")
        if ident is not None:
            name = _text(ident, source)
            return None if name == "_" else name
    if parent.type == "assignment_expression" and parent.children:
        return _text(parent.children[0], source).strip()
    return None


def _var_parts(var_node: Any, source: bytes) -> tuple[str | None, Any | None]:
    """Extract `(name, rhs_node)` from a Zig variable_declaration."""
    ident = _child_by_type(var_node, "identifier")
    if ident is None:
        return None, None
    seen_eq = False
    for child in var_node.children:
        if child.type == "=":
            seen_eq = True
        elif seen_eq and child.is_named:
            return _text(ident, source), child
    return _text(ident, source), None


def _collect_imports(root: Any, source: bytes) -> dict[str, str]:
    """Collect top-level `@import` bindings mapped to imported module paths."""
    imports: dict[str, str] = {}
    for var_node in _children_by_type(root, "variable_declaration"):
        name, rhs = _var_parts(var_node, source)
        if name is None or rhs is None:
            continue
        match = _IMPORT_RE.search(_text(rhs, source))
        if match:
            imports[name] = match.group(1)
    return imports


def _collect_calls(root: Any, source: bytes, info: ZigFileInfo) -> None:
    """Walk the AST once to record calls, local bindings, and action usages."""
    for node, fn_name in _walk_with_fn(root, source, "<top-level>"):
        if node.type == "variable_declaration" and fn_name != "<top-level>":
            name, rhs = _var_parts(node, source)
            if name is not None and name != "_" and rhs is not None:
                info.local_vars.append((fn_name, name, _text(rhs, source).strip()))
        elif node.type == "call_expression":
            _record_call(node, source, fn_name, info)


def _record_call(node: Any, source: bytes, fn_name: str, info: ZigFileInfo) -> None:
    """Record one ZigCall and any action invocation/accel usage."""
    fn_node = node.child_by_field_name("function")
    if fn_node is None:
        return
    call = ZigCall(
        callee=_text(fn_node, source),
        line=node.start_point[0] + 1,
        args=_call_args(node, source),
        assigned_to=_assigned_target(node, source),
        fn_name=fn_name,
    )
    info.calls.append(call)
    _record_action_use(call, info)


def _record_action_use(call: ZigCall, info: ZigFileInfo) -> None:
    """Record action activations and accelerator bindings from string arguments."""
    if call.callee in ("gtk.Widget.activateAction", "gtk.Widget.activateActionVariant"):
        kind = "activate"
    elif call.callee == "gtk.Application.setAccelsForAction":
        kind = "accel"
    else:
        return
    if len(call.args) >= 2 and (action := _unquote(call.args[1])) is not None:
        info.actions_used.append(
            ZigActionUse(
                full_name=action, line=call.line, kind=kind, fn_name=call.fn_name
            )
        )


def _gtype_from_call(call_node: Any, source: bytes) -> str | None:
    """Extract the GType string literal from template/Common defineClass calls."""
    fn_node = call_node.child_by_field_name("function")
    if fn_node is None:
        return None
    callee = _text(fn_node, source)
    args = _call_args(call_node, source)
    if callee == "template.defineClass" and len(args) >= 2:
        return _unquote(args[1])
    if callee == "gobject.ext.defineClass" and len(args) >= 2:
        match = _FIELD_NAME_RE.search(args[1])
        return match.group(1) if match else None
    if callee.endswith(".defineClass") and args:
        return _unquote(args[0])
    return None


def _parse_state_fields(struct_node: Any, source: bytes) -> list[tuple[str, str, int]]:
    """Extract `(name, type_text, line)` pairs from a `Private` struct."""
    fields: list[tuple[str, str, int]] = []
    for field_node in _children_by_type(struct_node, "container_field"):
        raw = _text(field_node, source).strip()
        if ":" not in raw:
            continue
        name, rest = raw.split(":", 1)
        type_text = rest.split("=", 1)[0].strip()
        fields.append((name.strip(), type_text, field_node.start_point[0] + 1))
    return fields


def _extract_string_literals(node: Any, source: bytes) -> list[tuple[str, int]]:
    """Collect all string literal `(value, line)` pairs inside a subtree."""
    found: list[tuple[str, int]] = []
    stack = [node]
    while stack:
        current = stack.pop()
        if current.type == "string":
            value = _unquote(_text(current, source))
            if value is not None:
                found.append((value, current.start_point[0] + 1))
        stack.extend(reversed(current.children))
    return found


def _default_action_prefix(parent_type: str | None) -> str:
    """Infer default GAction prefix from a class parent type."""
    if not parent_type:
        return ""
    if parent_type.endswith("Application"):
        return "app"
    if parent_type.endswith("Window"):
        return "win"
    return ""


def _class_helpers(struct_node: Any, source: bytes) -> dict[str, str]:
    """Map direct helper function names inside a class struct to their source text."""
    helpers: dict[str, str] = {}
    for fn_node in _children_by_type(struct_node, "function_declaration"):
        if (ident := _child_by_type(fn_node, "identifier")) is not None:
            helpers[_text(ident, source)] = _text(fn_node, source)
    return helpers


def _is_property_writable(rhs: Any, source: bytes, helpers: dict[str, str]) -> bool:
    """Determine whether a property definition has a setter or field accessor."""
    rhs_text = _text(rhs, source)
    helper_text = ""
    if rhs.type == "call_expression":
        if (fn_node := rhs.child_by_field_name("function")) is not None:
            helper_text = helpers.get(_text(fn_node, source), "")
    combined = f"{rhs_text}\n{helper_text}"
    uses_accessor = "typedAccessor" in combined or "defineProperty" in combined
    uses_field_helper = (
        "privateFieldAccessor" in combined or "fieldAccessor" in combined
    )
    return not (uses_accessor and not uses_field_helper and ".setter" not in combined)


def _prop_name_from_rhs(rhs: Any, source: bytes, fallback: str) -> str:
    """Extract the GObject property name string from a property definition."""
    if rhs.type == "call_expression":
        for arg in _call_args(rhs, source):
            if (value := _unquote(arg)) is not None:
                return value
    return fallback


def _parse_properties(
    struct_node: Any, source: bytes, helpers: dict[str, str]
) -> list[ZigProperty]:
    """Extract GObject property definitions from `pub const properties`."""
    props: list[ZigProperty] = []
    for var_node in _children_by_type(struct_node, "variable_declaration"):
        if _child_by_type(var_node, "pub") is None:
            continue
        raw_name, rhs = _var_parts(var_node, source)
        if raw_name is None or rhs is None:
            continue
        zig_name = _ident_name(raw_name)
        props.append(
            ZigProperty(
                zig_name=zig_name,
                prop_name=_prop_name_from_rhs(rhs, source, zig_name),
                line=var_node.start_point[0] + 1,
                writable=_is_property_writable(rhs, source, helpers),
            )
        )
    return props


def _register_properties_names(
    args: list[str], fn_name: str, info: ZigFileInfo
) -> list[str]:
    """Extract registered property identifiers from `registerProperties` args."""
    if len(args) < 2:
        return []
    target = args[1]
    matches = [_ident_name(m) for m in _PROP_REF_RE.findall(target)]
    if matches:
        return matches
    var_name = target.lstrip("&").strip()
    if var_name.isidentifier():
        for local_fn, local_name, rhs in info.local_vars:
            if local_fn == fn_name and local_name == var_name:
                matches.extend(_ident_name(m) for m in _PROP_REF_RE.findall(rhs))
    return matches


def _is_legacy_class_call(callee: str) -> bool:
    """Return whether callee uses the retired template API."""
    if callee in _LEGACY_CLASS_CALLEES:
        return True
    return callee.startswith("template.") and callee != "template.Common"


def _class_body_calls(
    struct_node: Any, source: bytes, cls: ZigClass, info: ZigFileInfo
) -> None:
    """Inspect calls inside a GObject class for template/dispose/action wiring."""
    scan = _ClassScan(cls=cls, info=info)
    for node, fn_name in _walk_with_fn(struct_node, source, "<class>"):
        if node.type == "call_expression":
            _inspect_class_call(node, source, fn_name, scan)

    fallback = _default_action_prefix(cls.parent_type)
    for fn_name, action_name, line in scan.pending_actions:
        prefix = scan.group_prefixes.get(fn_name, fallback)
        if prefix:
            info.actions_registered.append(
                ZigActionReg(prefix=prefix, name=action_name, line=line)
            )


def _method_or_legacy_arg(
    callee: str,
    args: list[str],
    legacy: tuple[str, int],
    suffix: str,
) -> str | None:
    """Extract a string literal from a legacy static call or a Common method call."""
    legacy_name, legacy_idx = legacy
    if callee == legacy_name and len(args) > legacy_idx:
        return _unquote(args[legacy_idx])
    if callee.endswith(suffix) and args:
        return _unquote(args[0])
    return None


def _inspect_class_call(
    node: Any, source: bytes, fn_name: str, scan: _ClassScan
) -> None:
    """Record template, callback, dispose, and action-registration calls."""
    fn_node = node.child_by_field_name("function")
    if fn_node is None:
        return
    callee = _text(fn_node, source)
    args = _call_args(node, source)
    line = node.start_point[0] + 1
    cls = scan.cls
    if _is_legacy_class_call(callee):
        cls.legacy_api.append((callee, line))
    if res := _method_or_legacy_arg(
        callee, args, ("template.setTemplate", 2), ".setTemplate"
    ):
        cls.template_resource = res
    elif child := _method_or_legacy_arg(
        callee,
        args,
        ("gtk.ext.impl_helpers.bindTemplateChildPrivate", 1),
        ".bindTemplateChildPrivate",
    ):
        cls.template_children.append((child, line))
    elif cb := _method_or_legacy_arg(
        callee,
        args,
        ("gtk.Widget.Class.bindTemplateCallbackFull", 1),
        ".bindTemplateCallback",
    ):
        cls.bound_callbacks.append((cb, line))
    elif callee == "gobject.Object.virtual_methods.dispose.implement":
        cls.has_dispose = True
    elif callee == "gobject.ext.registerProperties":
        for prop_name in _register_properties_names(args, fn_name, scan.info):
            cls.registered_properties.append((prop_name, line))
    elif callee == "gtk.Widget.insertActionGroup" and len(args) >= 2:
        if (prefix := _unquote(args[1])) is not None:
            scan.group_prefixes[fn_name] = prefix
    elif callee == "actions.add" and len(args) >= 4:
        if match := _FIELD_NAME_RE.search(args[3]):
            scan.pending_actions.append((fn_name, match.group(1), line))
    elif callee == "gio.PropertyAction.new" and args:
        if (action_name := _unquote(args[0])) is not None:
            scan.pending_actions.append((fn_name, action_name, line))


def _record_class_struct_member(
    member_name: str,
    rhs: Any,
    cls: ZigClass,
    ctx: tuple[bytes, dict[str, str]],
) -> None:
    """Populate nested struct or array fields on ZigClass."""
    source, helpers = ctx
    if rhs.type == "struct_declaration":
        if member_name in ("State", "Private"):
            cls.state_fields = _parse_state_fields(rhs, source)
        elif member_name == "properties":
            cls.properties = _parse_properties(rhs, source, helpers)
    elif member_name == "template_children":
        cls.template_children.extend(_extract_string_literals(rhs, source))


def _record_class_var(
    var_node: Any, source: bytes, cls: ZigClass, helpers: dict[str, str]
) -> None:
    """Populate ZigClass metadata from one top-level class variable_declaration."""
    member_name, rhs = _var_parts(var_node, source)
    if member_name is None:
        return
    line = var_node.start_point[0] + 1
    is_pub = _child_by_type(var_node, "pub") is not None
    if member_name in ("Private", "private", "State", "state") and is_pub:
        cls.public_private.append((member_name, line))
    if member_name in ("State", "state"):
        cls.legacy_api.append((f"{cls.name}.{member_name}", line))
    if member_name == "widget" and is_pub:
        cls.pub_fns.append((member_name, line))
    if rhs is None:
        return
    if member_name == "getGObjectType" and rhs.type == "call_expression":
        cls.gtype_name = _gtype_from_call(rhs, source) or ""
    elif member_name == "Parent":
        cls.parent_type = _text(rhs, source).strip()
    else:
        _record_class_struct_member(member_name, rhs, cls, (source, helpers))


def _build_class(
    name: str, struct_node: Any, source: bytes, info: ZigFileInfo
) -> ZigClass | None:
    """Build ZigClass if struct_node declares a concrete GObject getGObjectType."""
    helpers = _class_helpers(struct_node, source)
    has_parent_instance = any(
        _text(field_node, source).strip().startswith("parent_instance")
        for field_node in _children_by_type(struct_node, "container_field")
    )
    cls = ZigClass(
        name=name,
        gtype_name="",
        line=struct_node.start_point[0] + 1,
        is_extern=_child_by_type(struct_node, "extern") is not None,
        has_parent_instance=has_parent_instance,
    )
    for var_node in _children_by_type(struct_node, "variable_declaration"):
        _record_class_var(var_node, source, cls, helpers)
    if not cls.gtype_name:
        return None
    for fn_node in _children_by_type(struct_node, "function_declaration"):
        if _child_by_type(fn_node, "pub") is not None:
            if (ident := _child_by_type(fn_node, "identifier")) is not None:
                cls.pub_fns.append((_text(ident, source), fn_node.start_point[0] + 1))
    _class_body_calls(struct_node, source, cls, info)
    return cls


def _collect_classes(root: Any, source: bytes, info: ZigFileInfo) -> None:
    """Collect every GObject subclass defined in the file."""
    for var_node in _children_by_type(root, "variable_declaration"):
        name, rhs = _var_parts(var_node, source)
        if name is None or rhs is None or rhs.type != "struct_declaration":
            continue
        cls = _build_class(name, rhs, source, info)
        if cls is not None:
            info.classes.append(cls)


def _check_one_class(cls: ZigClass, info: ZigFileInfo) -> None:
    """Validate GObject struct layout, dispose hook, and window-pointer rules."""
    checks = (
        (
            not cls.is_extern,
            "class-not-extern",
            f"Declare {cls.name} as `extern struct` with `parent_instance: Parent`.",
        ),
        (
            not cls.has_parent_instance,
            "missing-parent-instance",
            f"Add `parent_instance: Parent` as the first field of {cls.name}.",
        ),
        (
            not cls.has_dispose,
            "missing-dispose",
            "Implement `gobject.Object.virtual_methods.dispose.implement` "
            f"on {cls.name}.",
        ),
    )
    for failed, rule_id, canonical in checks:
        if failed:
            info.findings.append(
                Finding(
                    name=cls.name,
                    line=cls.line,
                    rule_id=rule_id,
                    unit=cls.name,
                    canonical=canonical,
                )
            )
    _check_window_pointers(cls, info)
    _check_class_encapsulation_and_properties(cls, info)


def _check_class_encapsulation_and_properties(cls: ZigClass, info: ZigFileInfo) -> None:
    """Validate private state visibility, legacy template APIs, and properties."""
    for member_name, line in cls.public_private:
        info.findings.append(
            Finding(
                name=f"{cls.name}.{member_name}",
                line=line,
                rule_id="public-private-state",
                unit=cls.name,
                canonical=(
                    f"Keep `{member_name}` non-pub on {cls.name}; "
                    "expose state via properties, actions, or signals."
                ),
            )
        )
    for api_name, line in cls.legacy_api:
        info.findings.append(
            Finding(
                name=api_name,
                line=line,
                rule_id="legacy-template-api",
                unit=cls.name,
                canonical=(
                    f"Migrate `{api_name}` on {cls.name} to "
                    "`template.Common(Self, Private)` and `const Private`."
                ),
            )
        )
    registered = {prop_name for prop_name, _ in cls.registered_properties}
    for prop in cls.properties:
        if prop.zig_name not in registered:
            info.findings.append(
                Finding(
                    name=f"{cls.name}.properties.{prop.zig_name}",
                    line=prop.line,
                    rule_id="unregistered-property",
                    unit=cls.name,
                    canonical=(
                        f"Register `properties.{prop.zig_name}.impl` via "
                        f"`gobject.ext.registerProperties` in `{cls.name}.classInit`."
                    ),
                )
            )


def _check_class_shapes(info: ZigFileInfo) -> None:
    """Validate every GObject subclass in info."""
    for cls in info.classes:
        _check_one_class(cls, info)


def _check_window_pointers(cls: ZigClass, info: ZigFileInfo) -> None:
    """Forbid storing a window handle in non-Application component state."""
    if cls.parent_type and cls.parent_type.endswith("Application"):
        return
    for field_name, field_type, line in cls.state_fields:
        if _WINDOW_TYPE_RE.search(field_type):
            info.findings.append(
                Finding(
                    name=f"{cls.name}.Private.{field_name}",
                    line=line,
                    rule_id="non-protocol-window-ref",
                    unit=cls.name,
                    canonical=(
                        "Do not store a Window pointer in widget state; "
                        "activate `win.*` or `app.*` actions or query "
                        "`gtk.Application.getActiveWindow`."
                    ),
                )
            )


def _check_local_lifecycles(info: ZigFileInfo) -> None:
    """Run intra-function ownership and lifecycle checks across calls."""
    calls_by_fn: dict[str, list[ZigCall]] = {}
    for call in info.calls:
        calls_by_fn.setdefault(call.fn_name, []).append(call)

    for fn_name, calls in calls_by_fn.items():
        _check_variant_unref(fn_name, calls, info)
        _check_singleton_signals(fn_name, calls, info)
        if fn_name == "startup":
            _check_startup_order(fn_name, calls, info)


def _unref_target(call: ZigCall) -> str | None:
    """Return the variable name unreferenced by call, if any."""
    if call.callee.endswith(".unref"):
        return call.callee[: -len(".unref")]
    if call.callee == "glib.Variant.unref" and call.args:
        return call.args[0].strip()
    return None


def _check_variant_unref(fn_name: str, calls: list[ZigCall], info: ZigFileInfo) -> None:
    """Detect `.unref()` on a GVariant already consumed by activateActionVariant."""
    consumed: set[str] = set()
    for call in calls:
        if call.callee == "gtk.Widget.activateActionVariant" and len(call.args) >= 3:
            arg = call.args[2].strip()
            if arg.isidentifier():
                consumed.add(arg)
            continue
        target = _unref_target(call)
        if target and target in consumed:
            info.findings.append(
                Finding(
                    name=call.callee,
                    line=call.line,
                    rule_id="consumed-variant-unref",
                    unit=fn_name,
                    canonical=(
                        "`gtk.Widget.activateActionVariant` consumes the GVariant; "
                        "remove the trailing `.unref()`."
                    ),
                )
            )


def _check_singleton_signals(
    fn_name: str, calls: list[ZigCall], info: ZigFileInfo
) -> None:
    """Advise `signalConnectObject` when connecting to a singleton `getDefault()`."""
    singleton_vars = {
        var_name
        for local_fn, var_name, rhs in info.local_vars
        if local_fn == fn_name and "getDefault()" in rhs
    }
    for call in calls:
        if call.callee != "gobject.signalConnectData" or not call.args:
            continue
        target = call.args[0].strip()
        if "getDefault()" in target or target in singleton_vars:
            info.findings.append(
                Finding(
                    name=call.callee,
                    line=call.line,
                    rule_id="singleton-signal-leak",
                    severity="warning",
                    unit=fn_name,
                    canonical=(
                        "Use `gobject.signalConnectObject` for singletons "
                        "so handlers disconnect automatically on disposal."
                    ),
                )
            )


def _check_startup_order(fn_name: str, calls: list[ZigCall], info: ZigFileInfo) -> None:
    """Require GResource registration before chaining up in `Application.startup`."""
    chain_line = min(
        (
            call.line
            for call in calls
            if call.callee == "gio.Application.virtual_methods.startup.call"
        ),
        default=None,
    )
    if chain_line is None:
        return
    for call in calls:
        if call.line > chain_line and call.callee in (
            "gio.resourcesRegister",
            "self.prepareResources",
        ):
            info.findings.append(
                Finding(
                    name=call.callee,
                    line=call.line,
                    rule_id="startup-resource-order",
                    unit=fn_name,
                    canonical=(
                        "Register GResources in `startup` before chaining up to "
                        "`gio.Application.virtual_methods.startup.call`."
                    ),
                )
            )


def analyze_zig(path: str, content: str) -> ZigFileInfo:
    """Parse one Zig file once and extract calls, classes, actions, and findings."""
    source = content.encode("utf-8")
    tree = get_parser("zig").parse(source)
    info = ZigFileInfo(path=path)
    info.imports = _collect_imports(tree.root_node, source)
    _collect_calls(tree.root_node, source, info)
    _collect_classes(tree.root_node, source, info)
    _check_class_shapes(info)
    _check_local_lifecycles(info)
    return info
