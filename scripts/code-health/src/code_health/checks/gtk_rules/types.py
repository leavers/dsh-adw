"""Types shared by the GTK rules check."""

from __future__ import annotations

from dataclasses import dataclass, field
from typing import Literal

Severity = Literal["blocker", "warning"]


@dataclass(slots=True)
class Finding:
    """One forbidden-call or component-rule occurrence in a file."""

    name: str
    line: int
    rule_id: str = "forbid-call"
    severity: Severity | None = None
    canonical: str | None = None
    refactor: str | None = None
    unit: str | None = None
    detail_message: str | None = None


@dataclass(slots=True)
class ZigCall:
    """One Zig call expression with call-site metadata."""

    callee: str
    line: int
    args: list[str] = field(default_factory=list)
    assigned_to: str | None = None
    fn_name: str = "<top-level>"
    receiver_var: str | None = None


@dataclass(slots=True)
class ZigProperty:
    """One GObject property declared in a class `properties` struct."""

    zig_name: str
    prop_name: str
    line: int
    writable: bool = True


@dataclass(slots=True)
class ZigPubFn:
    """One public function signature extracted from a Zig source file."""

    name: str
    params_text: str
    return_type: str
    line: int
    owner: str = "<top-level>"


@dataclass(slots=True)
class FieldCalls:
    """Setter calls and disqualifying uses for one Private handle field."""

    setters: list[str] = field(default_factory=list)
    other_uses: list[str] = field(default_factory=list)


@dataclass(slots=True)
class ZigClass:
    """One GObject subclass extracted from a Zig source file."""

    name: str
    gtype_name: str
    line: int
    is_extern: bool = False
    parent_type: str | None = None
    has_parent_instance: bool = False
    has_dispose: bool = False
    template_resource: str | None = None
    state_fields: list[tuple[str, str, int]] = field(default_factory=list)
    template_children: list[tuple[str, int]] = field(default_factory=list)
    lookup_children: list[tuple[str, int]] = field(default_factory=list)
    used_fields: set[str] = field(default_factory=set)
    action_only_fields: set[str] = field(default_factory=set)
    bound_callbacks: list[tuple[str, int]] = field(default_factory=list)
    pub_fns: list[tuple[str, int]] = field(default_factory=list)
    pub_fn_sigs: list[ZigPubFn] = field(default_factory=list)
    properties: list[ZigProperty] = field(default_factory=list)
    registered_properties: list[tuple[str, int]] = field(default_factory=list)
    public_private: list[tuple[str, int]] = field(default_factory=list)
    legacy_api: list[tuple[str, int]] = field(default_factory=list)


@dataclass(slots=True)
class ZigActionReg:
    """One action registered on an application, window, or widget group."""

    prefix: str
    name: str
    line: int


@dataclass(slots=True)
class ZigActionUse:
    """One action reference in Zig (activation or accelerator)."""

    full_name: str
    line: int
    kind: str
    fn_name: str = "<top-level>"


@dataclass(slots=True)
class ZigFileInfo:
    """Structured Zig AST facts extracted in a single parse."""

    path: str
    calls: list[ZigCall] = field(default_factory=list)
    classes: list[ZigClass] = field(default_factory=list)
    actions_registered: list[ZigActionReg] = field(default_factory=list)
    actions_used: list[ZigActionUse] = field(default_factory=list)
    imports: dict[str, str] = field(default_factory=dict)
    local_vars: list[tuple[str, str, str]] = field(default_factory=list)
    pub_fn_sigs: list[ZigPubFn] = field(default_factory=list)
    findings: list[Finding] = field(default_factory=list)


@dataclass(slots=True)
class BlpTemplate:
    """Compiled Blueprint template metadata extracted from .ui XML."""

    blp_path: str
    ui_name: str
    domain: str | None
    uses_translation: bool
    template_class: str | None
    template_parent: str | None
    object_ids: dict[str, int] = field(default_factory=dict)
    signal_handlers: list[str] = field(default_factory=list)
    action_names: list[str] = field(default_factory=list)
    bound_properties: list[tuple[str, str]] = field(default_factory=list)
