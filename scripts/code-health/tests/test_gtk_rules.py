"""GTK/GObject rules, Blueprint, and lifecycle findings."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from code_health.checks.gtk_rules import invoke
from code_health.checks.gtk_rules.gir import gir_repository
from code_health.core.config import Config, parse_config
from code_health.core.context import load_scan_context

from .support import gtk


def _config(**overrides: object) -> Config:
    """Build a config for the GTK rules check."""
    return parse_config({"gtk-rules": gtk(**overrides)})


def _scan(repo: Path, config: Config):
    """Scan a temporary repo with the GTK rules check."""
    return invoke(load_scan_context(repo, config))


def test_blocker_is_mapped_to_the_smallest_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert result.blockers[0].kind == "gtk-rules"
    assert "build" in result.blockers[0].detail
    assert result.blockers[0].id.startswith("gtk-rules|")


def test_forbid_still_runs_inside_component_classes(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub const Widget = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshA", &init, &.{});\n'
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn build() void { _ = gtk.Button.new(); }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert "gtk.Button.new" in result.blockers[0].detail


def test_empty_exclude_excludes_nothing(tmp_path: Path) -> None:
    (tmp_path / "src" / "skip").mkdir(parents=True)
    (tmp_path / "src" / "skip" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(exclude=[]))

    assert len(result.blockers) == 1


def test_non_empty_exclude_skips_matching_files(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(exclude=["src/a.zig"]))

    assert result.blockers == []


def test_includes_limits_files(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    for name in ("a.zig", "b.zig"):
        (tmp_path / "src" / name).write_text(
            "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
            encoding="utf-8",
        )

    result = _scan(tmp_path, _config(includes=["src/a.zig"]))

    assert len(result.blockers) == 1
    assert "src/a.zig" in result.blockers[0].detail


def test_configured_warning_still_blocks(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(severity="warning"))

    assert len(result.blockers) == 1
    assert result.candidates == []


def test_top_level_call_uses_a_placeholder_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "const button = gtk.Button.new();\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert "<top-level>" in result.blockers[0].detail


def test_empty_includes_reports_a_note(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(includes=[]))

    assert result.blockers == []
    assert result.notes == ["includes matched no Zig files"]


def test_class_shape_and_window_pointer_rules(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "bad.zig").write_text(
        "pub const Selector = struct {\n"
        "    pub const Parent = gtk.Box;\n"
        "    const Private = struct {\n"
        "        window: ?*Window = null,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshSel", &init, &.{});\n'
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "class-not-extern" in details
    assert "missing-parent-instance" in details
    assert "missing-dispose" in details
    assert "non-protocol-window-ref" in details


def test_ignore_rules_suppresses_specific_rule(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "bad.zig").write_text(
        "pub const Selector = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = gtk.Box;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshSel", &init, &.{});\n'
        "};\n",
        encoding="utf-8",
    )

    result = _scan(
        tmp_path,
        _config(**{"ignore-rules": ["missing-dispose:src/bad.zig"]}),
    )

    assert result.blockers == []


def test_lifecycle_rules_detect_variant_unref_signal_leak_and_startup_order(
    tmp_path: Path,
) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "life.zig").write_text(
        "fn onToggle(w: *gtk.Widget) void {\n"
        '    const val = glib.Variant.newString("dark");\n'
        '    _ = gtk.Widget.activateActionVariant(w, "app.scheme", val);\n'
        "    val.unref();\n"
        "}\n"
        "fn init(self: *Self) void {\n"
        "    const sm = adw.StyleManager.getDefault();\n"
        "    _ = gobject.signalConnectData(\n"
        '        sm, "notify::color-scheme", cb, self, null, .{}\n'
        "    );\n"
        "}\n"
        "fn startup(self: *Self) void {\n"
        "    gio.Application.virtual_methods.startup.call(Class.parent, self);\n"
        "    _ = self.prepareResources();\n"
        "}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    blocker_details = "\n".join(item.detail for item in result.blockers)
    candidate_details = "\n".join(item.detail for item in result.candidates)

    assert "consumed-variant-unref" in blocker_details
    assert "startup-resource-order" in blocker_details
    assert "singleton-signal-leak" in blocker_details
    assert candidate_details == ""


def test_cross_widget_call_and_unregistered_action(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "web_view.zig").write_text(
        "pub const WebView = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshWeb", &init);\n'
        "    pub const State = struct { disposed: bool = false };\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    pub fn loadUri(_: *Self) void {}\n"
        "};\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "window.zig").write_text(
        'const WebView = @import("web_view.zig").WebView;\n'
        "pub const Window = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.ApplicationWindow;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshWin", &init);\n'
        "    pub const State = struct {\n"
        "        web_view: ?*WebView = null,\n"
        "        disposed: bool = false,\n"
        "    };\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn badCall(self: *Self) void {\n"
        "        const view = self.state().web_view orelse return;\n"
        "        view.loadUri();\n"
        '        _ = gtk.Widget.activateAction(self.widget(), "win.missing", null);\n'
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "cross-widget-call" in details
    assert "unregistered-action" in details


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint sync tests",
)
def test_blueprint_template_two_way_sync_and_lint(tmp_path: Path) -> None:
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "panel.blp").write_text(
        "using Gtk 4.0;\n"
        "using Adw 1;\n"
        "template $DshPanel: Gtk.Box {\n"
        "  Button reload_btn {\n"
        '    tooltip-text: _("Reload");\n'
        '    action-name: "win.unknown";\n'
        "    clicked => $on_click();\n"
        "  }\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "panel.zig").write_text(
        "pub const Panel = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    pub const getGObjectType = template.defineClass(\n"
        '        Self, "DshPanel", &init\n'
        "    );\n"
        "    pub const State = struct { disposed: bool = false };\n"
        '    const template_children = [_][:0]const u8{"missing_child"};\n'
        "    fn classInit(c: *Class) void {\n"
        '        template.setTemplate(Self, c, "/ui/panel.ui");\n'
        '        gtk.Widget.Class.bindTemplateCallbackFull(c, "unused_cb", &cb);\n'
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "window.zig").write_text(
        "pub const Window = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.ApplicationWindow;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshWin", &init);\n'
        "    pub const State = struct { disposed: bool = false };\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(
        tmp_path,
        _config(
            **{
                "includes": ["src/**/*.zig", "src/ui/*.blp"],
                "lint-rules": ["use_adw_bin"],
            }
        ),
    )
    details = "\n".join(item.detail for item in result.blockers)

    assert "missing-translation-domain" in details
    assert "template-parent-mismatch" in details
    assert "missing-template-child" in details
    assert "unbound-template-child" in details
    assert "unused-template-callback" in details
    assert "missing-template-callback" in details
    assert "unregistered-action" in details


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint sync tests",
)
def test_common_private_template_sync(tmp_path: Path) -> None:
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "card.blp").write_text(
        "using Gtk 4.0;\n"
        "using Adw 1;\n"
        "template $DshCard: Adw.Bin {\n"
        "  child: Adw.EntryRow body { apply => $on_activate(); };\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "card.zig").write_text(
        "pub const Card = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct {\n"
        "        body: ?*adw.EntryRow = null,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        "    pub const getGObjectType = C.defineClass(\n"
        '        "DshCard", C.instanceInit, &.{}\n'
        "    );\n"
        '    const template_children = [_][:0]const u8{"body"};\n'
        "    fn classInit(c: *Class) void {\n"
        '        c.setTemplate("/ui/card.ui");\n'
        '        c.bindTemplateCallback("on_activate", &onAct);\n'
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn onAct(_: *adw.EntryRow, data: ?*anyopaque) callconv(.c) void {\n"
        "        const self: *Self = @ptrCast(@alignCast(data.?));\n"
        "        _ = C.private(self).body;\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(
        tmp_path,
        _config(**{"includes": ["src/**/*.zig", "src/ui/*.blp"]}),
    )
    assert result.blockers == []


def test_encapsulation_and_legacy_template_api_rules(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "legacy.zig").write_text(
        "pub const Legacy = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    pub const State = struct { disposed: bool = false };\n"
        "    const M = template.Methods(Self);\n"
        "    pub const state = M.state;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshLeg", &init);\n'
        "    fn classInit(c: *Class) void {\n"
        '        template.setTemplate(Self, c, "/ui/legacy.ui");\n'
        "        gtk.ext.impl_helpers.bindTemplateChildPrivate(\n"
        '            c, "body", State, 0, .{}\n'
        "        );\n"
        '        gtk.Widget.Class.bindTemplateCallbackFull(c, "cb", &cb);\n'
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "exposed.zig").write_text(
        "pub const Exposed = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    pub const Private = struct {\n"
        "        disposed: bool = false,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        "    pub const private = C.private;\n"
        '    pub const getGObjectType = C.defineClass("DshExp", &init, &.{});\n'
        "    pub const widget = C.widget;\n"
        "    pub fn new() *Self { return C.newInstance(); }\n"
        "    pub fn secretMethod(_: *Self) void {}\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "legacy-template-api (Legacy.State)" in details
    assert "legacy-template-api (Legacy.state)" in details
    assert "legacy-template-api (template.Methods)" in details
    assert "legacy-template-api (template.defineClass)" in details
    assert "legacy-template-api (template.setTemplate)" in details
    bind_child_api = "gtk.ext.impl_helpers.bindTemplateChildPrivate"
    assert f"legacy-template-api ({bind_child_api})" in details
    assert "legacy-template-api (gtk.Widget.Class.bindTemplateCallbackFull)" in details
    assert "public-private-state (Exposed.Private)" in details
    assert "public-private-state (Exposed.private)" in details
    assert "non-protocol-pub-fn (Exposed.secretMethod)" in details
    assert "Exposed.new" not in details
    assert "Exposed.widget" not in details


def _good_prop_zig(props_body: str, reg_items: str) -> str:
    return (
        "pub const Good = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        "    pub const getGObjectType = C.defineClass(\n"
        '        "DshGood", C.instanceInit, &.{}\n'
        "    );\n"
        "    fn busyProp(comptime prop_name: [:0]const u8) type {\n"
        "        return struct {\n"
        "            pub const impl = gobject.ext.defineProperty(\n"
        "                prop_name, Self, bool, .{\n"
        "                    .accessor = gobject.ext.typedAccessor(\n"
        "                        Self, bool, .{ .getter = &get }\n"
        "                    ),\n"
        "                }\n"
        "            );\n"
        "        };\n"
        "    }\n"
        f"    pub const properties = struct {{\n{props_body}    }};\n"
        "    fn classInit(c: *Class) void {\n"
        '        c.setTemplate("/ui/good.ui");\n'
        f"        gobject.ext.registerProperties(c, &.{{ {reg_items} }});\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n"
    )


def _scan_prop_case(
    tmp_path: Path,
    bindings: tuple[str, str],
    props_body: str,
    reg_items: str,
):
    active, sensitive = bindings
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "good.blp").write_text(
        "using Gtk 4.0;\n"
        "using Adw 1;\n"
        "template $DshGood: Adw.Bin {\n"
        "  child: Adw.SwitchRow row {\n"
        '    title: "Save";\n'
        f"    active: {active};\n"
        f"    sensitive: {sensitive};\n"
        "  };\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "good.zig").write_text(
        _good_prop_zig(props_body, reg_items),
        encoding="utf-8",
    )
    return _scan(
        tmp_path,
        _config(**{"includes": ["src/**/*.zig", "src/ui/*.blp"]}),
    )


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint sync tests",
)
def test_property_binding_sync_valid(tmp_path: Path) -> None:
    result = _scan_prop_case(
        tmp_path,
        ("bind template.remember bidirectional", "bind template.url-busy inverted"),
        '        pub const remember = C.boolProperty("remember", "remember");\n'
        '        pub const @"url-busy" = busyProp("url-busy");\n',
        'properties.remember.impl, properties.@"url-busy".impl',
    )
    assert result.blockers == []


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint sync tests",
)
def test_property_binding_sync_errors(tmp_path: Path) -> None:
    result = _scan_prop_case(
        tmp_path,
        ("bind template.url-busy bidirectional", "bind template.missing"),
        '        pub const unreg = C.boolProperty("unreg", "unreg");\n'
        '        pub const @"url-busy" = busyProp("url-busy");\n',
        'properties.@"url-busy".impl',
    )
    details = "\n".join(item.detail for item in result.blockers)
    assert "unregistered-property (Good.properties.unreg)" in details
    assert "readonly-property-bidirectional-bind (url-busy)" in details
    assert "missing-template-property (missing)" in details


def _scan_inherited_case(tmp_path: Path, bindings: str):
    """Scan a window template that binds properties it only inherits from GTK."""
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "good.blp").write_text(
        "using Gtk 4.0;\n"
        "using Adw 1;\n"
        "template $DshGood: Adw.ApplicationWindow {\n"
        "  child: Adw.Bin box {\n"
        f"    {bindings}\n"
        "  };\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "good.zig").write_text(
        "pub const Good = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.ApplicationWindow;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        "    pub const getGObjectType = C.defineClass(\n"
        '        "DshGood", C.instanceInit, &.{}\n'
        "    );\n"
        "    pub const properties = struct {};\n"
        "    fn classInit(c: *Class) void {\n"
        '        c.setTemplate("/ui/good.ui");\n'
        "        gobject.ext.registerProperties(c, &.{});\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )
    return _scan(
        tmp_path,
        _config(**{"includes": ["src/**/*.zig", "src/ui/*.blp"]}),
    )


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None or gir_repository() is None,
    reason="blueprint-compiler and GIR files required for Blueprint sync tests",
)
def test_inherited_parent_property_is_accepted(tmp_path: Path) -> None:
    result = _scan_inherited_case(tmp_path, "visible: bind template.fullscreened;")
    assert result.blockers == []


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None or gir_repository() is None,
    reason="blueprint-compiler and GIR files required for Blueprint sync tests",
)
def test_inherited_parent_property_errors(tmp_path: Path) -> None:
    result = _scan_inherited_case(
        tmp_path,
        "visible: bind template.totally-bogus;\n"
        "    sensitive: bind template.has-default bidirectional;",
    )
    details = "\n".join(item.detail for item in result.blockers)
    assert "missing-template-property (totally-bogus)" in details
    assert "readonly-property-bidirectional-bind (has-default)" in details


def test_unused_template_child_is_flagged(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "dead.zig").write_text(
        "pub const Dead = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct {\n"
        "        live_box: ?*gtk.Box = null,\n"
        "        dead_label: ?*gtk.Label = null,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshDead", &init, &.{});\n'
        '    const template_children = [_][:0]const u8{ "live_box", "dead_label" };\n'
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn useLive(self: *Self) void {\n"
        "        if (C.private(self).live_box) |box| _ = box;\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "unused-template-child (Dead.Private.dead_label)" in details
    assert "live_box" not in details


def test_init_only_template_children_are_blocked(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "init_only.zig").write_text(
        "pub const InitOnly = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Self = @This();\n"
        "    const Private = struct {\n"
        "        direct: *gtk.Label = undefined,\n"
        "        helper: *gtk.Label = undefined,\n"
        "        callback: *gtk.Label = undefined,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshInitOnly", &init, &.{});\n'
        '    const template_children = [_][:0]const u8{ "direct", "helper", '
        '"callback" };\n'
        "    fn classInit(c: *Class) void {\n"
        "        inline for (template_children) |name| {\n"
        "            c.bindTemplateChildPrivate(name, .{});\n"
        "        }\n"
        '        c.bindTemplateCallback("on_callback", &onCallback);\n'
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn init(self: *Self, _: *Class) callconv(.c) void {\n"
        "        C.initInstance(self);\n"
        "        _ = C.private(self).direct;\n"
        "        self.setup();\n"
        "    }\n"
        "    fn setup(self: *Self) void {\n"
        "        _ = C.private(self).helper;\n"
        "    }\n"
        "    fn onCallback(_: *gtk.Widget, self: *Self) callconv(.c) void {\n"
        "        _ = C.private(self).callback;\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "init-only-template-child (InitOnly.Private.direct)" in details
    assert "init-only-template-child (InitOnly.Private.helper)" in details
    assert "InitOnly.Private.callback" not in details


def _write_template_binding_case(
    tmp_path: Path, class_name: str, children: str, loop: str
) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / f"{class_name.lower()}.zig").write_text(
        f"pub const {class_name} = extern struct {{\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct {\n"
        "        live_label: ?*gtk.Label = null,\n"
        "        dead_label: ?*gtk.Label = null,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        f"    pub const getGObjectType = C.defineClass(\n"
        f'        "Dsh{class_name}", &init, &.{{}});\n'
        f"    {children}"
        "    fn classInit(c: *Class) void {\n"
        f"        {loop}"
        "            c.bindTemplateChildPrivate(name, .{});\n"
        "        }\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn useLive(self: *Self) void {\n"
        "        _ = C.private(self).live_label;\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )


def test_inline_template_child_bindings_are_checked(tmp_path: Path) -> None:
    _write_template_binding_case(
        tmp_path,
        "Inline",
        "",
        'inline for (.{ "live_label", "dead_label" }) |name| {\n',
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "unused-template-child (Inline.Private.dead_label)" in details
    assert "live_label" not in details


def test_named_template_child_bindings_are_checked(tmp_path: Path) -> None:
    _write_template_binding_case(
        tmp_path,
        "Named",
        'const template_children = [_][:0]const u8{ "live_label", "dead_label" };\n',
        "inline for (template_children) |name| {\n",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "unused-template-child (Named.Private.dead_label)" in details
    assert "live_label" not in details


def _write_mirror_case(tmp_path: Path, fields: str, children: str, bodies: str) -> None:
    """Write a component class declaring handle fields and their uses."""
    (tmp_path / "src").mkdir(exist_ok=True)
    (tmp_path / "src" / "mirror.zig").write_text(
        "pub const Mirror = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct {\n"
        f"{fields}"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshMirror", &init, &.{});\n'
        f"    const template_children = [_][:0]const u8{{ {children} }};\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        f"{bodies}"
        "};\n",
        encoding="utf-8",
    )


def _mirror_blockers(tmp_path: Path) -> str:
    """Scan one mirror case and return blocker details as text."""
    result = _scan(tmp_path, _config())
    return "\n".join(item.detail for item in result.blockers)


def _mirror_candidates(tmp_path: Path) -> str:
    """Scan one mirror case and return candidate details as text."""
    result = _scan(tmp_path, _config())
    assert result.blockers == []
    return "\n".join(item.detail for item in result.candidates)


def test_mirrored_child_field_is_flagged(tmp_path: Path) -> None:
    _write_mirror_case(
        tmp_path,
        "        zoom_reset: ?*gtk.Button = null,\n"
        "        icon: ?*gtk.Button = null,\n",
        '"zoom_reset", "icon"',
        "    fn setZoom(self: *Self, percent: u32) void {\n"
        "        const button = C.private(self).zoom_reset orelse return;\n"
        '        gtk.Button.setLabel(button, "{d}%", .{percent});\n'
        "    }\n"
        "    fn setIcon(self: *Self) void {\n"
        "        if (C.private(self).icon) |button| {\n"
        '            gtk.Button.setText(button, "x");\n'
        "        }\n"
        "    }\n",
    )

    details = _mirror_blockers(tmp_path)

    assert "mirrored-child-field (Mirror.Private.zoom_reset)" in details
    assert "mirrored-child-field (Mirror.Private.icon)" in details
    assert "`setLabel`" in details
    assert "`setText`" in details


def test_mirrored_child_field_allows_repeated_same_setter(tmp_path: Path) -> None:
    _write_mirror_case(
        tmp_path,
        "        title: ?*gtk.Label = null,\n",
        '"title"',
        "    fn showName(self: *Self) void {\n"
        '        gtk.Label.setText(C.private(self).title orelse return, "a");\n'
        "    }\n"
        "    fn showError(self: *Self) void {\n"
        '        gtk.Label.setText(C.private(self).title orelse return, "b");\n'
        "    }\n",
    )

    assert _mirror_blockers(tmp_path) == ""


def test_mirrored_child_field_ignores_other_usage(tmp_path: Path) -> None:
    _write_mirror_case(
        tmp_path,
        "        two_setters: ?*adw.ActionRow = null,\n"
        "        read_back: ?*adw.ToggleGroup = null,\n"
        "        passed_on: ?*gtk.Widget = null,\n"
        "        compared: ?*gtk.CheckButton = null,\n"
        "        structural: ?*gtk.Overlay = null,\n"
        "        unregistered: ?*gtk.Label = null,\n"
        "        method_call: ?*adw.ActionRow = null,\n"
        "        setter_then_call: ?*gtk.Button = null,\n",
        '"two_setters", "read_back", "passed_on", "compared", "structural", '
        '"method_call", "setter_then_call"',
        "    fn mixed(self: *Self, button: *gtk.CheckButton) void {\n"
        "        if (C.private(self).two_setters) |row| {\n"
        "            gtk.Widget.setSensitive(row, 1);\n"
        '            adw.ActionRow.setSubtitle(row, "s");\n'
        "        }\n"
        "        if (C.private(self).read_back) |group| {\n"
        '            adw.ToggleGroup.setActiveName(group, "a");\n'
        "            _ = adw.ToggleGroup.getActiveName(group);\n"
        "        }\n"
        "        if (C.private(self).passed_on) |view| fonts.apply(view, 12);\n"
        "        if (button == (C.private(self).compared orelse return)) return;\n"
        "        if (C.private(self).structural) |overlay| {\n"
        "            gtk.Overlay.setChild(overlay, null);\n"
        "        }\n"
        '        gtk.Label.setText(C.private(self).unregistered.?, "x");\n'
        "        C.private(self).method_call.?.grabFocus();\n"
        "        const button = C.private(self).setter_then_call orelse return;\n"
        '        gtk.Button.setLabel(button, "x");\n'
        "        button.grabFocus();\n"
        "    }\n",
    )

    details = _mirror_candidates(tmp_path)

    assert "mirrored-child-field" not in details


def _write_component(
    tmp_path: Path, filename: str, class_name: str, extra: str = ""
) -> None:
    (tmp_path / "src").mkdir(exist_ok=True)
    (tmp_path / "src" / filename).write_text(
        f"pub const {class_name} = extern struct {{\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        f'    pub const getGObjectType = C.defineClass("Dsh{class_name}", '
        "&init, &.{});\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        f"{extra}"
        "};\n",
        encoding="utf-8",
    )


def test_handle_escape_and_tree_crawl_rules(tmp_path: Path) -> None:
    _write_component(
        tmp_path,
        "child.zig",
        "Child",
        "    pub fn new() *Self { return C.newInstance(); }\n"
        "    pub fn widget(self: *Self) *gtk.Widget { return C.widget(self); }\n",
    )
    (tmp_path / "src" / "host.zig").write_text(
        'const Child = @import("child.zig").Child;\n'
        "pub const Host = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshHost", &init, &.{});\n'
        "    pub const signals = struct {\n"
        "        const bad = gobject.ext.defineSignal(\n"
        '            "bad", Self, &.{*gtk.Widget}, void\n'
        "        );\n"
        "    };\n"
        "    pub const properties = struct {\n"
        "        pub const leaked = gobject.ext.defineProperty(\n"
        '            "leaked", Self, ?*Child, .{}\n'
        "        );\n"
        "        pub const standard_widget = gobject.ext.defineProperty(\n"
        '            "standard-widget", Self, ?*adw.TabView, .{}\n'
        "        );\n"
        "    };\n"
        "    pub fn new(app: *adw.Application, bad: *Child) *Self {\n"
        "        _ = app;\n"
        "        _ = bad;\n"
        "        return C.newInstance();\n"
        "    }\n"
        "    pub fn getHeader(self: *Self) *adw.HeaderBar {\n"
        "        _ = self;\n"
        "        return undefined;\n"
        "    }\n"
        "    fn crawl(self: *Self, file: *gio.File) void {\n"
        "        _ = gtk.Widget.getFirstChild(C.widget(self));\n"
        "        _ = gtk.Widget.getParent(C.widget(self));\n"
        "        _ = file.getParent();\n"
        "    }\n"
        "    fn classInit(c: *Class) void {\n"
        "        gobject.ext.registerProperties(c, &.{\n"
        "            properties.leaked.impl,\n"
        "            properties.standard_widget.impl,\n"
        "        });\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n"
        "pub fn topEscape(box: *gtk.Box) void { _ = box; }\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "widget-handle-escape (Host.new)" in details
    assert "widget-handle-escape (Host.getHeader)" in details
    assert "widget-handle-escape (topEscape)" in details
    assert "widget-handle-escape (gobject.ext.defineSignal)" in details
    assert "widget-handle-escape (gobject.ext.defineProperty)" in details
    assert details.count("widget-handle-escape (gobject.ext.defineProperty)") == 1
    assert "widget-tree-crawl (gtk.Widget.getFirstChild)" in details
    assert "widget-tree-crawl (gtk.Widget.getParent)" in details
    assert "file.getParent" not in details
    assert "Child.widget" not in details


def test_action_only_component_field_rule(tmp_path: Path) -> None:
    _write_component(
        tmp_path,
        "child.zig",
        "Child",
        "    pub fn widget(self: *Self) *gtk.Widget { return C.widget(self); }\n",
    )
    (tmp_path / "src" / "win.zig").write_text(
        'const Child = @import("child.zig").Child;\n'
        "pub const Win = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.ApplicationWindow;\n"
        "    const Private = struct {\n"
        "        action_child: ?*Child = null,\n"
        "        signal_child: ?*Child = null,\n"
        "        pub var offset: c_int = 0;\n"
        "    };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshWin", &init, &.{});\n'
        "    fn classInit(c: *Class) void {\n"
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "    fn trigger(self: *Self) void {\n"
        "        const view = C.private(self).action_child orelse return;\n"
        '        _ = gtk.Widget.activateAction(view.widget(), "view.reload", null);\n'
        "        if (C.private(self).signal_child) |sig| {\n"
        "            _ = Child.signals.changed.connect(\n"
        "                sig, *Self, &onChanged, self, .{}\n"
        "            );\n"
        "        }\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())
    details = "\n".join(item.detail for item in result.blockers)

    assert "action-only-component-field (Win.Private.action_child)" in details
    assert "signal_child" not in details
    assert any("scripts/code-health/docs/gtk-rules.md" in note for note in result.notes)


def test_clean_scan_does_not_emit_remediation_note(tmp_path: Path) -> None:
    _write_component(tmp_path, "clean.zig", "Clean")

    result = _scan(tmp_path, _config())
    assert result.blockers == []
    assert result.notes == []


@pytest.mark.skipif(
    shutil.which("blueprint-compiler") is None,
    reason="blueprint-compiler required for Blueprint sync tests",
)
def test_blueprint_closure_expressions_match_template_callbacks(
    tmp_path: Path,
) -> None:
    (tmp_path / "src" / "ui").mkdir(parents=True)
    (tmp_path / "src" / "ui" / "bar.blp").write_text(
        "using Gtk 4.0;\n"
        "template $DshBar: Gtk.Box {\n"
        "  Button present_btn {\n"
        "    visible: bind $show_btn(template.visible) as <bool>;\n"
        "  }\n"
        "  Button {\n"
        "    sensitive: bind $missing_fn(template.no_such_prop) as <bool>;\n"
        "  }\n"
        "}\n",
        encoding="utf-8",
    )
    (tmp_path / "src" / "bar.zig").write_text(
        "pub const Bar = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = gtk.Box;\n"
        "    const Private = struct { pub var offset: c_int = 0; };\n"
        "    const C = template.Common(Self, Private);\n"
        '    pub const getGObjectType = C.defineClass("DshBar", &init, &.{});\n'
        "    fn classInit(c: *Class) void {\n"
        '        c.setTemplate("/ui/bar.ui");\n'
        '        c.bindTemplateChild("present_btn");\n'
        '        c.bindTemplateChild("ghost_btn");\n'
        '        c.bindTemplateCallback("show_btn", &showBtn);\n'
        '        c.bindTemplateCallback("unused_btn", &unusedBtn);\n'
        "        gobject.Object.virtual_methods.dispose.implement(c, &dispose);\n"
        "    }\n"
        "};\n",
        encoding="utf-8",
    )

    cfg = _config(includes=["src/**/*.zig", "src/ui/*.blp"])
    blockers = "\n".join(item.detail for item in _scan(tmp_path, cfg).blockers)

    assert "unused-template-callback (show_btn)" not in blockers
    assert "unused-template-callback (unused_btn)" in blockers
    assert "missing-template-callback (missing_fn)" in blockers
    assert "missing-template-property (no_such_prop)" in blockers
    assert "missing-template-child (ghost_btn)" in blockers
    assert "present_btn" not in blockers
    assert "unbound-template-child" not in blockers
