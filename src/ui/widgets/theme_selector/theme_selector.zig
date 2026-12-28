const std = @import("std");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const template = @import("../../../host/template.zig");

/// Popover theme switcher bound to `Adw.StyleManager` color schemes.
pub const ThemeSelector = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Gtk.Box`).
    pub const Parent = gtk.Box;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Toggle group presenting system, light, and dark theme swatches.
        theme_group: ?*adw.ToggleGroup = null,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-theme-selector` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-theme-selector", &init, &.{});

    /// GObject class struct generated for `ThemeSelector`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{"theme_group"};

    /// Loads the template, binds the toggle group, and installs the callback.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/theme-selector.ui");
        inline for (template_children) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_active_name", &onActiveName);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Initializes template children and synchronizes with AdwStyleManager.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        self.syncFromStyleManager();
        _ = gobject.signalConnectObject(
            @ptrCast(@alignCast(adw.StyleManager.getDefault())),
            "notify::color-scheme",
            @ptrCast(&onStyleSchemeChanged),
            @ptrCast(@alignCast(self)),
            .{},
        );
    }

    /// Synchronizes the active toggle with the default style manager.
    fn syncFromStyleManager(self: *Self) void {
        const group = private(self).theme_group orelse return;
        const target = schemeName(adw.StyleManager.getColorScheme(adw.StyleManager.getDefault()));
        if (adw.ToggleGroup.getActiveName(group)) |current| {
            if (std.mem.eql(u8, std.mem.span(current), target)) return;
        }
        adw.ToggleGroup.setActiveName(group, target);
    }

    /// Maps an AdwColorScheme value to a toggle name.
    fn schemeName(scheme: adw.ColorScheme) [:0]const u8 {
        return switch (scheme) {
            .force_light => "light",
            .force_dark => "dark",
            else => "auto",
        };
    }

    /// Updates the toggle group when the style manager color scheme changes.
    fn onStyleSchemeChanged(_: *adw.StyleManager, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncFromStyleManager();
    }

    /// Applies the selected theme through the application action.
    fn onActiveName(group: *adw.ToggleGroup, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const name = adw.ToggleGroup.getActiveName(group) orelse return;
        const current = schemeName(adw.StyleManager.getColorScheme(adw.StyleManager.getDefault()));
        if (std.mem.eql(u8, std.mem.span(name), current)) return;
        const value = glib.Variant.newString(name);
        _ = gtk.Widget.activateActionVariant(self.widget(), "app.color-scheme", value);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        C.dispose(self);
    }
};
