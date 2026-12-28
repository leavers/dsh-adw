const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const pango = @import("pango");
const i18n = @import("../../../shared/i18n.zig");
const settings = @import("../../../shared/settings.zig");
const updates = @import("../../../update/manager.zig");
const slots = @import("../../../update/slots.zig");
const user_dsh = @import("../../../connect/user_dsh.zig");
const template = @import("../../../host/template.zig");
const UrlEntryRow = @import("../../widgets/url_entry_row/url_entry_row.zig").UrlEntryRow;
const PermissionRow = @import("permission_row/permission_row.zig").PermissionRow;
const permission_store = @import("../../../shared/permission_store.zig");
const RowTarget = permission_store.Target;

const allocator = std.heap.page_allocator;

/// Application preferences presented within the current window.
pub const PreferencesDialog = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Dialog`).
    pub const Parent = adw.Dialog;

    /// Alias for this subclass type.
    const Self = @This();

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// GObject class struct generated for `PreferencesDialog`.
    pub const Class = C.Class(classInit);

    /// Registers and returns the `dsh-adw-preferences-dialog` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-preferences-dialog", &init, &.{});

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Radio choosing a fixed address.
        manual: *gtk.CheckButton = undefined,
        /// Radio choosing the user's own `dsh web`.
        user_dsh: *gtk.CheckButton = undefined,
        /// Radio choosing the built-in `dsh web` runtime.
        builtin_dsh: *gtk.CheckButton = undefined,
        /// Radio choosing to ask on every start.
        ask: *gtk.CheckButton = undefined,
        /// Label reporting why a choice was rejected.
        status: *gtk.Label = undefined,
        /// Preferences group listing saved site permissions.
        permissions_group: *adw.PreferencesGroup = undefined,
        /// Header button clearing all saved permissions.
        clear_permissions: *gtk.Button = undefined,
        /// Empty-state row shown when no permissions are saved.
        permissions_empty: *adw.ActionRow = undefined,
        /// Dynamically added permission row widgets owned by `permissions_group`.
        permission_rows: std.ArrayList(*gtk.Widget) = .empty,
        /// Settings store, absent when the schema could not be opened.
        store: ?settings.Store = null,
        /// Whether radios are being updated from the store instead of the user.
        syncing: bool = true,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,
        /// Whether `update_channel` selection is being synced from GSettings.
        syncing_channel: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Loads the template, binds child controls, and installs the callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = UrlEntryRow.getGObjectType();
        _ = PermissionRow.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/preferences-dialog.ui");
        inline for (.{ "manual", "user_dsh", "builtin_dsh", "ask", "status", "permissions_group", "clear_permissions", "permissions_empty" }) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        // `getTemplateChild` only finds children this class bound, so every
        // child `init` looks up needs its own entry.
        inline for (.{ "custom_fonts", "serif_font", "sans_font", "mono_font", "hide_header", "system_tray", "background_portal", "startup", "manual_url", "user_dsh_row", "sandbox_hint" }) |name| {
            class.bindTemplateChild(name);
        }
        inline for (.{ "builtin_updates", "auto_update", "update_channel", "current_version", "update_status", "retry_update", "pending_version", "activate_update" }) |name| {
            class.bindTemplateChild(name);
        }
        class.bindTemplateCallback("on_update_channel_changed", &onUpdateChannelChanged);
        class.bindTemplateCallback("on_retry_update", &onRetryUpdate);
        class.bindTemplateCallback("on_activate_update", &onActivateUpdate);
        class.bindTemplateCallback("on_mode_toggled", &onModeToggled);
        class.bindTemplateCallback("on_url_changed", &onUrlChanged);
        class.bindTemplateCallback("on_clear_permissions", &onClearPermissions);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Binds every control to the store and shows the saved startup mode.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        permission_store.shared().addListener(self, &onPermissionsChanged) catch |err| {
            std.debug.print("Cannot observe permission store: {s}\n", .{@errorName(err)});
        };
        self.syncPermissions();
        const data = private(self);
        const custom_fonts = C.templateChild(self, "custom_fonts", adw.ExpanderRow);
        const serif_font = C.templateChild(self, "serif_font", gtk.FontDialogButton);
        const sans_font = C.templateChild(self, "sans_font", gtk.FontDialogButton);
        const mono_font = C.templateChild(self, "mono_font", gtk.FontDialogButton);
        const hide_header = C.templateChild(self, "hide_header", adw.SwitchRow);
        const system_tray = C.templateChild(self, "system_tray", adw.SwitchRow);
        const background_portal = C.templateChild(self, "background_portal", adw.SwitchRow);
        const startup = C.templateChild(self, "startup", adw.PreferencesGroup);
        const manual_url = C.templateChild(self, "manual_url", adw.EntryRow);
        data.store = settings.Store.open() catch {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, custom_fonts), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, hide_header), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, system_tray), 0);
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, background_portal), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, startup), 0);
            self.showStatus(i18n._("Settings are unavailable."));
            return;
        };
        const store = &data.store.?;
        if (store.fonts_available) {
            gio.Settings.bind(store.settings, settings.custom_fonts, gobject.ext.as(gobject.Object, custom_fonts), "enable-expansion", .{});
            bindFont(store.settings, settings.serif_font, serif_font);
            bindFont(store.settings, settings.sans_font, sans_font);
            bindFont(store.settings, settings.mono_font, mono_font);
        } else {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, custom_fonts), 0);
        }
        if (!store.header_available) {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, hide_header), 0);
        } else {
            gio.Settings.bind(store.settings, settings.hide_header_bar, gobject.ext.as(gobject.Object, hide_header), "active", .{});
        }
        if (!store.backgroundSupported()) {
            // Outside Flatpak the monitor never lists the app; keep tray standalone.
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, background_portal), 0);
        } else {
            gio.Settings.bind(store.settings, settings.background_portal, gobject.ext.as(gobject.Object, background_portal), "active", .{});
        }

        if (!store.tray_available) {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, system_tray), 0);
        } else {
            gio.Settings.bind(store.settings, settings.system_tray, gobject.ext.as(gobject.Object, system_tray), "active", .{});
            if (store.backgroundSupported()) {
                adw.ActionRow.setSubtitle(@ptrCast(@alignCast(system_tray)), i18n._("Show a tray icon to restore hidden windows."));
                gio.Settings.bind(store.settings, settings.background_portal, gobject.ext.as(gobject.Object, system_tray), "sensitive", .{ .get = true, .no_sensitivity = true });
            }
        }

        if (store.updatesSupported()) self.bindUpdates(store);
        const saved = store.readManualUrl();
        defer allocator.free(saved);
        // The fill must not count as a user edit, which would select the mode.
        data.syncing = true;
        gtk.Editable.setText(gobject.ext.as(gtk.Editable, manual_url), saved);
        data.syncing = false;
        // The manifest grants `~/.dsh`, but the check cannot tell a revoked
        // grant from a directory dsh never created, so the warning names both
        // causes. Keep the choice visible but unavailable. Only the radio is
        // disabled, not the row, so the warning keeps its colour and its
        // tooltip still shows.
        if (user_dsh.flatpak and !user_dsh.hostAvailable()) {
            const user_row = C.templateChild(self, "user_dsh_row", adw.ActionRow);
            const hint = C.templateChild(self, "sandbox_hint", gtk.Image);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.user_dsh), 0);
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, hint), 1);
            gtk.Widget.addCssClass(gobject.ext.as(gtk.Widget, user_row), "sandbox-blocked");
        }
        self.selectMode(store.readMode());
    }

    /// Watch the manager even when the built-in service is currently inactive.
    fn bindUpdates(self: *Self, store: *const settings.Store) void {
        const auto_update = C.templateChild(self, "auto_update", adw.SwitchRow);
        const row = C.templateChild(self, "update_channel", adw.ComboRow);
        gio.Settings.bind(store.settings, settings.builtin_auto_update, gobject.ext.as(gobject.Object, auto_update), "active", .{});
        const model = gtk.StringList.new(null);
        defer gobject.Object.unref(@ptrCast(@alignCast(model)));
        for ([_][:0]const u8{ i18n._("Stable"), i18n._("Release candidate (RC)"), i18n._("Development") }) |label| {
            gtk.StringList.append(model, label);
        }
        private(self).syncing_channel = true;
        adw.ComboRow.setModel(row, gobject.ext.as(gio.ListModel, model));
        private(self).syncing_channel = false;
        syncChannel(self);
        _ = gobject.signalConnectObject(@ptrCast(@alignCast(store.settings)), "changed::" ++ settings.update_channel, @ptrCast(&onChannelSettingsChanged), C.as(self, gobject.Object), .{});
        updates.subscribe(self, &onUpdatesChanged);
        onUpdatesChanged(self);
    }

    /// Render the versions and the manager's localized progress or failure reason.
    fn onUpdatesChanged(context: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context));
        const state = updates.snapshot();
        gtk.Widget.setVisible(C.templateChild(self, "builtin_updates", gtk.Widget), @intFromBool(state.visible));
        if (!state.visible) return;
        const version_row = C.templateChild(self, "current_version", adw.ActionRow);
        adw.PreferencesRow.setTitle(gobject.ext.as(adw.PreferencesRow, version_row), if (state.running) i18n._("Current Version") else i18n._("Last Launched Version"));
        adw.ActionRow.setSubtitle(version_row, state.current);
        adw.ActionRow.setSubtitle(C.templateChild(self, "update_status", adw.ActionRow), state.status);
        const retry = C.templateChild(self, "retry_update", gtk.Widget);
        gtk.Widget.setVisible(retry, @intFromBool(state.pending == null));
        gtk.Widget.setSensitive(retry, @intFromBool(!state.busy));
        const ready = C.templateChild(self, "pending_version", adw.ActionRow);
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, ready), @intFromBool(state.pending != null));
        const id = state.pending orelse return;
        const version = id.text ++ [0:0]u8{};
        adw.ActionRow.setSubtitle(ready, &version);
        const activate = C.templateChild(self, "activate_update", gtk.Button);
        gtk.Button.setLabel(activate, if (state.running) i18n._("Restart Now") else i18n._("Start New Version Now"));
        gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, activate), @intFromBool(!state.busy));
    }

    /// Points the channel chooser at the persisted GSettings value.
    fn syncChannel(self: *Self) void {
        const data = private(self);
        if (data.store == null) return;
        const channel = data.store.?.readUpdateChannel();
        const index: u32 = if (std.mem.eql(u8, channel, "stable")) 0 else if (std.mem.eql(u8, channel, "development")) 2 else 1;
        data.syncing_channel = true;
        adw.ComboRow.setSelected(C.templateChild(self, "update_channel", adw.ComboRow), index);
        data.syncing_channel = false;
    }

    /// Refreshes the chooser when another window changes the GSettings key.
    fn onChannelSettingsChanged(_: *gio.Settings, _: [*:0]const u8, self: *Self) callconv(.c) void {
        self.syncChannel();
    }

    /// Persists the user's channel selection or restores it on failure.
    fn onUpdateChannelChanged(row: *adw.ComboRow, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const data = private(self);
        if (data.syncing_channel or data.store == null) return;
        const values = [_][*:0]const u8{ "stable", "rc", "development" };
        const selected = adw.ComboRow.getSelected(row);
        if (selected >= values.len) return;
        if (gio.Settings.setString(data.store.?.settings, settings.update_channel, values[selected]) == 0) self.syncChannel();
    }

    /// Request a check outside the automatic schedule.
    fn onRetryUpdate(_: *gtk.Button, _: *Self) callconv(.c) void {
        updates.retry();
    }

    /// Confirm the impact on every window sharing this service.
    fn onActivateUpdate(button: *gtk.Button, self: *Self) callconv(.c) void {
        const state = updates.snapshot();
        if (!state.visible or state.busy) return;
        const id = state.pending orelse return;
        const confirmed = allocator.create(slots.Id) catch return;
        confirmed.* = id;
        const dialog = adw.AlertDialog.new(
            i18n._("Use the New Version of Built-in dsh?"),
            i18n._("This affects all built-in dsh tabs in every window and stops sharing those tabs. Existing share links will stop working."),
        );
        adw.AlertDialog.addResponse(dialog, "cancel", i18n._("_Cancel"));
        adw.AlertDialog.addResponse(dialog, "activate", gtk.Button.getLabel(button).?);
        adw.AlertDialog.setDefaultResponse(dialog, "cancel");
        adw.AlertDialog.setCloseResponse(dialog, "cancel");
        adw.AlertDialog.choose(dialog, C.widget(self), null, &onUpdateResponse, confirmed);
    }

    /// The preferences dialog may already have closed when the answer arrives.
    fn onUpdateResponse(object: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const confirmed: *slots.Id = @ptrCast(@alignCast(data.?));
        defer allocator.destroy(confirmed);
        const dialog = gobject.ext.cast(adw.AlertDialog, object.?) orelse return;
        const response = std.mem.span(adw.AlertDialog.chooseFinish(dialog, result));
        if (std.mem.eql(u8, response, "activate")) updates.activate(confirmed.*);
    }

    /// Binds a font setting to a chooser through the `Pango.FontDescription` mapping.
    fn bindFont(store: *gio.Settings, key: [*:0]const u8, button: *gtk.FontDialogButton) void {
        gio.Settings.bindWithMapping(store, key, gobject.ext.as(gobject.Object, button), "font-desc", .{}, &readFont, &writeFont, null, null);
    }

    /// Converts a stored font string into a boxed `Pango.FontDescription`.
    fn readFont(value: *gobject.Value, variant: *glib.Variant, _: ?*anyopaque) callconv(.c) c_int {
        gobject.Value.takeBoxed(value, pango.FontDescription.fromString(glib.Variant.getString(variant, null)));
        return 1;
    }

    /// Converts a chooser's `Pango.FontDescription` back into a stored string.
    fn writeFont(value: *const gobject.Value, _: *const glib.VariantType, _: ?*anyopaque) callconv(.c) ?*glib.Variant {
        const desc: *const pango.FontDescription = @ptrCast(@alignCast(gobject.Value.getBoxed(value) orelse return null));
        const text = pango.FontDescription.toString(desc);
        defer glib.free(text);
        return glib.Variant.newString(text);
    }

    /// Activates the radio matching `mode` without triggering a store write.
    fn selectMode(self: *Self, mode: settings.Mode) void {
        const data = private(self);
        data.syncing = true;
        gtk.CheckButton.setActive(switch (mode) {
            .manual => data.manual,
            // A saved host mode only resolves once the host data is reachable.
            .user_dsh => if (user_dsh.flatpak and !user_dsh.hostAvailable()) data.ask else data.user_dsh,
            .builtin_dsh => data.builtin_dsh,
            .none => data.ask,
        }, 1);
        data.syncing = false;
    }

    /// Persists the chosen startup mode.
    fn onModeToggled(button: *gtk.CheckButton, self: *Self) callconv(.c) void {
        const data = private(self);
        if (data.syncing or gtk.CheckButton.getActive(button) == 0) return;
        const store = if (data.store) |*store| store else return;
        self.showStatus(null);
        const mode: settings.Mode = if (button == data.manual) .manual else if (button == data.user_dsh) .user_dsh else if (button == data.builtin_dsh) .builtin_dsh else .none;
        if (!store.writeMode(mode)) {
            self.selectMode(store.readMode());
            self.showStatus(i18n._("Could not save the startup settings."));
        }
    }

    /// Stores the address exactly as typed; a broken one only fails on the next
    /// start, which lands on the setup page where it can be corrected. Typing an
    /// address is also how the row selects its own mode, so the radio inside the
    /// entry row never has to be reached on its own.
    fn onUrlChanged(editable: *gtk.Editable, self: *Self) callconv(.c) void {
        const data = private(self);
        const text = std.mem.span(gtk.Editable.getText(editable));
        if (data.syncing) return;
        const store = if (data.store) |*store| store else return;
        if (text.len > 0) gtk.CheckButton.setActive(data.manual, 1);
        self.showStatus(if (store.writeManualUrl(text)) null else i18n._("Could not save the startup settings."));
    }

    /// Shows or hides the inline failure message.
    fn showStatus(self: *Self, text: ?[:0]const u8) void {
        const status = private(self).status;
        gtk.Label.setText(status, text orelse "");
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, status), @intFromBool(text != null));
    }

    /// Refreshes the Permissions group when the shared store mutates.
    fn onPermissionsChanged(context: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.syncPermissions();
    }

    /// Clears all saved site permissions.
    fn onClearPermissions(_: *gtk.Button, self: *Self) callconv(.c) void {
        _ = self;
        permission_store.shared().clearAll() catch |err| {
            std.debug.print("Cannot clear permissions: {s}\n", .{@errorName(err)});
        };
    }

    /// Rebuilds the permission rows from the shared permission store.
    fn syncPermissions(self: *Self) void {
        const data = private(self);
        for (data.permission_rows.items) |row| {
            adw.PreferencesGroup.remove(data.permissions_group, row);
        }
        data.permission_rows.clearRetainingCapacity();

        const entries = permission_store.shared().entries.items;
        data.permission_rows.ensureUnusedCapacity(allocator, entries.len) catch return;
        for (entries) |entry| {
            const target: RowTarget = switch (entry.permission) {
                .microphone => if (hasMatchingDecision(entries, entry.scope_key, .camera, entry.decision))
                    .camera_and_microphone
                else
                    .microphone,
                .camera => if (hasMatchingDecision(entries, entry.scope_key, .microphone, entry.decision))
                    continue
                else
                    .camera,
                else => RowTarget.fromPermission(entry.permission),
            };
            const row = PermissionRow.new(entry.scope_key, entry.scope_label, target, entry.decision);
            adw.PreferencesGroup.add(data.permissions_group, row);
            data.permission_rows.appendAssumeCapacity(row);
        }
        const empty = entries.len == 0;
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, data.permissions_empty), @intFromBool(empty));
        gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.clear_permissions), @intFromBool(!empty));
    }

    /// Releases the settings store and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        const data = private(self);
        if (C.beginDispose(self)) {
            data.syncing = true;
            permission_store.shared().removeListener(self, &onPermissionsChanged);
            data.permission_rows.deinit(allocator);
            if (data.store) |*store| {
                if (store.updatesSupported()) updates.unsubscribe(self);
                store.deinit();
            }
            data.store = null;
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};

/// Returns whether `entries` already holds `(scope_key, perm)` with `decision`.
fn hasMatchingDecision(
    entries: []const permission_store.Entry,
    scope_key: []const u8,
    perm: permission_store.Permission,
    decision: permission_store.Decision,
) bool {
    for (entries) |item| {
        if (item.permission == perm and item.decision == decision and std.mem.eql(u8, item.scope_key, scope_key)) {
            return true;
        }
    }
    return false;
}
