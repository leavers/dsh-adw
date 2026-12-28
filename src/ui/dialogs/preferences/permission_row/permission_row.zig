//! Preferences row showing one saved site permission and its revoke button.
const std = @import("std");
const adw = @import("adw");
const gobject = @import("gobject");
const gtk = @import("gtk");
const i18n = @import("../../../../shared/i18n.zig");
const template = @import("../../../../host/template.zig");
const permission_store = @import("../../../../shared/permission_store.zig");

const allocator = std.heap.page_allocator;

/// Permission group displayed by one Preferences row.
const RowTarget = permission_store.Target;

/// One row in the Permissions preferences group.
pub const PermissionRow = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.ActionRow`).
    pub const Parent = adw.ActionRow;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Saved scope key identifying this row in `permission_store`.
        scope_key: ?[:0]u8 = null,
        /// Permission category (single or combined AV) represented by this row.
        target: RowTarget = .microphone,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-permission-row` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-permission-row", &init, &.{});

    /// GObject class struct generated for `PermissionRow`.
    pub const Class = C.Class(classInit);

    /// Loads the Blueprint template and installs callbacks and dispose.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/permission-row.ui");
        class.bindTemplateCallback("on_revoke", &onRevoke);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Initializes the template children for a new row instance.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
    }

    /// Creates a row widget populated from `scope_key`, `scope_label`, `target`, and `decision`.
    pub fn new(
        scope_key: [:0]const u8,
        scope_label: [:0]const u8,
        target: RowTarget,
        decision: permission_store.Decision,
    ) *gtk.Widget {
        const self = C.newInstance();
        const data = private(self);
        data.scope_key = allocator.dupeSentinel(u8, scope_key, 0) catch null;
        data.target = target;
        adw.PreferencesRow.setTitle(C.as(self, adw.PreferencesRow), displayScopeLabel(scope_label));
        const subtitle = formatSubtitle(target, decision);
        defer if (subtitle.owned) allocator.free(subtitle.text);
        adw.ActionRow.setSubtitle(C.as(self, adw.ActionRow), subtitle.text);
        return C.widget(self);
    }

    /// Revokes the entry (or unified AV pair) represented by this row.
    fn onRevoke(_: *gtk.Button, self: *Self) callconv(.c) void {
        const data = private(self);
        const key = data.scope_key orelse return;
        const db = permission_store.shared();
        for (data.target.permissions()) |perm| {
            db.revoke(key, perm) catch |err| {
                std.debug.print("Cannot revoke permission: {s}\n", .{@errorName(err)});
            };
        }
    }

    /// Releases owned scope strings and template children.
    fn dispose(self: *Self) callconv(.c) void {
        const data = private(self);
        if (C.beginDispose(self)) {
            if (data.scope_key) |key| allocator.free(key);
            data.scope_key = null;
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};

/// Translates known synthetic scope labels such as the built-in runtime label.
fn displayScopeLabel(label: [:0]const u8) [:0]const u8 {
    return switch (permission_store.displayLabel(label)) {
        .builtin => i18n._("Built-in dsh web"),
        .text => |text| text,
    };
}

/// Subtitle buffer paired with whether `allocator.free` owns it.
const Subtitle = struct {
    /// Formatted subtitle string.
    text: [:0]const u8,
    /// True when heap-allocated rather than borrowed static storage.
    owned: bool,
};

/// Formats a localized `"<Feature> — <Decision>"` subtitle.
fn formatSubtitle(target: RowTarget, decision: permission_store.Decision) Subtitle {
    const feature = switch (target) {
        .microphone => i18n._("Microphone"),
        .camera => i18n._("Camera"),
        .camera_and_microphone => i18n._("Camera and Microphone"),
        .screen => i18n._("Screen Sharing"),
        .clipboard_read => i18n._("Clipboard"),
        .notifications => i18n._("Notifications"),
    };
    const state = switch (decision) {
        .allow => i18n._("Allowed"),
        .deny => i18n._("Denied (Ask Again)"),
        .deny_forever => i18n._("Never Allowed"),
    };
    const formatted = std.fmt.allocPrintSentinel(allocator, "{s} — {s}", .{ feature, state }, 0) catch {
        return .{ .text = feature, .owned = false };
    };
    return .{ .text = formatted, .owned = true };
}
