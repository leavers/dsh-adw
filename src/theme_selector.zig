const std = @import("std");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const template = @import("host/template.zig");

pub const ThemeSelector = extern struct {
    parent_instance: Parent,

    pub const Parent = gtk.Box;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwThemeSelector", &init);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        theme_group: ?*adw.ToggleGroup = null,
        disposed: bool = false,
    };

    const template_children = [_][:0]const u8{"theme_group"};

    /// Loads the template, binds the toggle group, and installs the callback.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/theme-selector.ui");
        inline for (template_children) |name| {
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, State, Class.offset, .{});
        }
        gtk.Widget.Class.bindTemplateCallbackFull(
            gobject.ext.as(gtk.Widget.Class, class),
            "on_active_name",
            @ptrCast(&onActiveName),
        );
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub const state = template.Methods(Self).state;

    pub const widget = template.Methods(Self).widget;

    /// Initializes template children and synchronizes with AdwStyleManager.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        template.initInstance(Self, self);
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
        const group = self.state().theme_group orelse return;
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
        template.dispose(Self, self);
    }
};
