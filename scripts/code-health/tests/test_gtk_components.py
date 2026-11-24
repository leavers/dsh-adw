"""GTK/GObject component architecture, Blueprint, and lifecycle findings."""

from __future__ import annotations

import shutil
from pathlib import Path

import pytest

from code_health.checks.gtk_components import invoke
from code_health.core.config import Config, parse_config
from code_health.core.context import load_scan_context

from .support import gtk


def _config(**overrides: object) -> Config:
    """Build a config for the GTK components check."""
    return parse_config({"gtk-components": gtk(**overrides)})


def _scan(repo: Path, config: Config):
    """Scan a temporary repo with the GTK components check."""
    return invoke(load_scan_context(repo, config))


def test_blocker_is_mapped_to_the_smallest_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert result.blockers[0].kind == "gtk-components"
    assert "build" in result.blockers[0].detail
    assert result.blockers[0].id.startswith("gtk-components|")


def test_forbid_still_runs_inside_component_classes(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub const Widget = extern struct {\n"
        "    parent_instance: Parent,\n"
        "    pub const Parent = adw.Bin;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshA", &init);\n'
        "    pub const State = struct { disposed: bool = false };\n"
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


def test_scope_limits_files(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    for name in ("a.zig", "b.zig"):
        (tmp_path / "src" / name).write_text(
            "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
            encoding="utf-8",
        )

    result = _scan(tmp_path, _config(scope=["src/a.zig"]))

    assert len(result.blockers) == 1
    assert "src/a.zig" in result.blockers[0].detail


def test_warning_is_a_candidate_and_does_not_block(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(severity="warning"))

    assert result.blockers == []
    assert len(result.candidates) == 1
    assert result.candidates[0].severity == "warning"
    assert result.candidates[0].state == "existing"


def test_top_level_call_uses_a_placeholder_unit(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "const button = gtk.Button.new();\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config())

    assert len(result.blockers) == 1
    assert "<top-level>" in result.blockers[0].detail


def test_empty_scope_reports_a_note(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "a.zig").write_text(
        "pub fn build() void {\n    _ = gtk.Button.new();\n}\n",
        encoding="utf-8",
    )

    result = _scan(tmp_path, _config(scope=[]))

    assert result.blockers == []
    assert result.notes == ["scope matched no files"]


def test_class_shape_and_window_pointer_rules(tmp_path: Path) -> None:
    (tmp_path / "src").mkdir()
    (tmp_path / "src" / "bad.zig").write_text(
        "pub const Selector = struct {\n"
        "    pub const Parent = gtk.Box;\n"
        '    pub const getGObjectType = template.defineClass(Self, "DshSel", &init);\n'
        "    pub const State = struct { window: ?*Window = null };\n"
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
        '    pub const getGObjectType = template.defineClass(Self, "DshSel", &init);\n'
        "    pub const State = struct { disposed: bool = false };\n"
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
    assert "singleton-signal-leak" in candidate_details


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
                "ui-scope": ["src/ui/*.blp"],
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
