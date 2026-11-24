//! GObject plumbing for template subclasses: class registration, private
//! state, template initialization and the dispose protocol.
const gtk = @import("gtk");
const gobject = @import("gobject");
const names = @import("../names.zig");

pub fn Class(comptime Self: type, comptime class_init: *const fn (*anyopaque) callconv(.c) void) type {
    return extern struct {
        parent_class: Self.Parent.Class,
        pub const Instance = Self;
        pub var parent: *Self.Parent.Class = undefined;
        pub var offset: c_int = 0;

        fn init(class: *@This()) callconv(.c) void {
            class_init(class);
        }
    };
}

pub fn setTemplate(comptime Self: type, class: *Self.Class, comptime template_file: [:0]const u8) void {
    gtk.Widget.Class.setTemplateFromResource(
        gobject.ext.as(gtk.Widget.Class, class),
        names.resource_base_path ++ template_file,
    );
}

pub fn defineClass(
    comptime Self: type,
    comptime name: [:0]const u8,
    instance_init: *const fn (*Self, *Self.Class) callconv(.c) void,
) fn () callconv(.c) gobject.Type {
    return gobject.ext.defineClass(Self, .{
        .name = name,
        .instanceInit = instance_init,
        .classInit = &Self.Class.init,
        .parent_class = &Self.Class.parent,
        .private = .{ .Type = Self.State, .offset = &Self.Class.offset },
    });
}

pub fn state(comptime Self: type, self: *Self) *Self.State {
    return gobject.ext.impl_helpers.getPrivate(self, Self.State, Self.Class.offset);
}

pub fn newInstance(comptime Self: type) *Self {
    return gobject.ext.newInstance(Self, .{});
}

pub fn initInstance(comptime Self: type, self: *Self) void {
    state(Self, self).* = .{};
    gtk.Widget.initTemplate(gobject.ext.as(gtk.Widget, self));
}

pub fn beginDispose(comptime Self: type, self: *Self) bool {
    const data = state(Self, self);
    if (data.disposed) return false;
    data.disposed = true;
    return true;
}

pub fn disposeTemplate(comptime Self: type, self: *Self) void {
    gtk.Widget.disposeTemplate(gobject.ext.as(gtk.Widget, self), Self.getGObjectType());
}

pub fn chainDispose(comptime Self: type, self: *Self) void {
    gobject.Object.virtual_methods.dispose.call(Self.Class.parent, gobject.ext.as(Self.Parent, self));
}

pub fn dispose(comptime Self: type, self: *Self) void {
    if (beginDispose(Self, self)) disposeTemplate(Self, self);
    chainDispose(Self, self);
}
