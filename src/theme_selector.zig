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

    pub const getGObjectType = template.defineClass(Self, "DshAdwThemeSelector", &instanceInit);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        theme_group: ?*adw.ToggleGroup = null,
        disposed: bool = false,
    };

    const template_children = [_][:0]const u8{"theme_group"};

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

    fn instanceInit(self: *Self, _: *Class) callconv(.c) void {
        template.initInstance(Self, self);
    }

    pub fn state(self: *Self) *State {
        return template.state(Self, self);
    }

    pub fn widget(self: *Self) *gtk.Widget {
        return gobject.ext.as(gtk.Widget, self);
    }

    pub fn create() *Self {
        return template.newInstance(Self);
    }

    fn onActiveName(group: *adw.ToggleGroup, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const name = adw.ToggleGroup.getActiveName(group) orelse return;
        const value = glib.Variant.newString(name);
        _ = gtk.Widget.activateActionVariant(self.widget(), "app.color-scheme", value);
    }

    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
