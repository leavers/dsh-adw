const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const pango = @import("pango");
const i18n = @import("../i18n.zig");
const settings = @import("settings.zig");
const template = @import("../host/template.zig");
const UrlEntryRow = @import("../widgets/url_entry_row.zig").UrlEntryRow;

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
        /// Expander row whose switch turns the custom fonts on.
        custom_fonts: *adw.ExpanderRow = undefined,
        /// Font chooser for the serif family.
        serif_font: *gtk.FontDialogButton = undefined,
        /// Font chooser for the sans-serif family.
        sans_font: *gtk.FontDialogButton = undefined,
        /// Font chooser for the monospace family.
        mono_font: *gtk.FontDialogButton = undefined,
        /// Row whose switch hides the header bar until the pointer reaches the top.
        hide_header: *adw.SwitchRow = undefined,
        /// Row whose switch enables the system tray icon.
        system_tray: *adw.SwitchRow = undefined,
        /// Preferences group holding the four startup choices.
        startup: *adw.PreferencesGroup = undefined,
        /// Radio choosing a fixed address.
        manual: *gtk.CheckButton = undefined,
        /// Radio choosing the user's own `dsh web`.
        user_dsh: *gtk.CheckButton = undefined,
        /// Radio choosing the built-in `dsh web` runtime.
        builtin_dsh: *gtk.CheckButton = undefined,
        /// Radio choosing to ask on every start.
        ask: *gtk.CheckButton = undefined,
        /// Row holding the fixed address.
        manual_url: *adw.EntryRow = undefined,
        /// Label reporting why a choice was rejected.
        status: *gtk.Label = undefined,
        /// Settings store, absent when the schema could not be opened.
        store: ?settings.Store = null,
        /// Whether radios are being updated from the store instead of the user.
        syncing: bool = true,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Loads the template, binds child controls, and installs the callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = UrlEntryRow.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/preferences-dialog.ui");
        inline for (.{ "custom_fonts", "serif_font", "sans_font", "mono_font", "hide_header", "system_tray", "startup", "manual", "user_dsh", "builtin_dsh", "ask", "manual_url", "status" }) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_mode_toggled", &onModeToggled);
        class.bindTemplateCallback("on_url_changed", &onUrlChanged);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Binds every control to the store and shows the saved startup mode.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        const data = private(self);
        data.store = settings.Store.open() catch {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.custom_fonts), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.hide_header), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.system_tray), 0);
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.startup), 0);
            self.showStatus(i18n._("Settings are unavailable."));
            return;
        };
        const store = &data.store.?;
        if (store.fonts_available) {
            gio.Settings.bind(store.settings, settings.custom_fonts, gobject.ext.as(gobject.Object, data.custom_fonts), "enable-expansion", .{});
            bindFont(store.settings, settings.serif_font, data.serif_font);
            bindFont(store.settings, settings.sans_font, data.sans_font);
            bindFont(store.settings, settings.mono_font, data.mono_font);
        } else {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.custom_fonts), 0);
        }
        if (!store.header_available) {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.hide_header), 0);
        } else {
            gio.Settings.bind(store.settings, settings.hide_header_bar, gobject.ext.as(gobject.Object, data.hide_header), "active", .{});
        }
        if (!store.tray_available) {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.system_tray), 0);
        } else {
            gio.Settings.bind(store.settings, settings.system_tray, gobject.ext.as(gobject.Object, data.system_tray), "active", .{});
        }

        const saved = store.readManualUrl();
        defer allocator.free(saved);
        // The fill must not count as a user edit, which would select the mode.
        data.syncing = true;
        gtk.Editable.setText(gobject.ext.as(gtk.Editable, data.manual_url), saved);
        data.syncing = false;
        self.selectMode(store.readMode());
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
            .user_dsh => data.user_dsh,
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

    /// Releases the settings store and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        const data = private(self);
        if (C.beginDispose(self)) {
            data.syncing = true;
            if (data.store) |*store| store.deinit();
            data.store = null;
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
