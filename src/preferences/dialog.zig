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
const url = @import("../connect/url.zig");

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
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/preferences-dialog.ui");
        inline for (.{ "custom_fonts", "serif_font", "sans_font", "mono_font", "startup", "manual", "user_dsh", "builtin_dsh", "ask", "manual_url", "status" }) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_mode_toggled", &onModeToggled);
        class.bindTemplateCallback("on_url_applied", &onUrlApplied);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Binds every control to the store and shows the saved startup mode.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        const data = private(self);
        data.store = settings.Store.open() catch {
            gtk.Widget.setSensitive(gobject.ext.as(gtk.Widget, data.custom_fonts), 0);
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

        const saved = store.readManualUrl();
        defer allocator.free(saved);
        gtk.Editable.setText(gobject.ext.as(gtk.Editable, data.manual_url), saved);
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

    /// Persists the chosen startup mode, reverting when it cannot be used.
    fn onModeToggled(button: *gtk.CheckButton, self: *Self) callconv(.c) void {
        const data = private(self);
        if (data.syncing or gtk.CheckButton.getActive(button) == 0) return;
        const store = if (data.store) |*store| store else return;
        self.showStatus(null);
        const mode: settings.Mode = if (button == data.manual) .manual else if (button == data.user_dsh) .user_dsh else if (button == data.builtin_dsh) .builtin_dsh else .none;
        if (mode == .manual) {
            const saved = store.readManualUrl();
            defer allocator.free(saved);
            const parsed = url.parse(allocator, saved) catch {
                self.showStatus(i18n._("Enter and apply an HTTP or HTTPS address to use this option."));
                // The radio is already on; put it back so the page matches storage.
                self.selectMode(store.readMode());
                return;
            };
            defer url.deinit(allocator, parsed);
        }
        if (!store.writeMode(mode)) {
            self.selectMode(store.readMode());
            self.showStatus(i18n._("Could not save the startup settings."));
        }
    }

    /// Validates and saves the fixed address typed into the entry row.
    fn onUrlApplied(row: *adw.EntryRow, self: *Self) callconv(.c) void {
        const data = private(self);
        if (data.syncing or gtk.CheckButton.getActive(data.manual) == 0) return;
        const editable = gobject.ext.as(gtk.Editable, row);
        const parsed = url.parse(allocator, std.mem.span(gtk.Editable.getText(editable))) catch {
            self.showStatus(i18n._("Enter and apply an HTTP or HTTPS address to use this option."));
            return;
        };
        defer url.deinit(allocator, parsed);
        if (!settings.Store.saveManual(parsed.clean)) {
            self.showStatus(i18n._("Could not save the startup settings."));
            return;
        }
        gtk.Editable.setText(editable, parsed.clean);
        self.showStatus(null);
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
