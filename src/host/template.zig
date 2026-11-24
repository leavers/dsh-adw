//! GObject plumbing for template subclasses: class registration, private
//! state, template initialization and the dispose protocol.
const gtk = @import("gtk");
const gobject = @import("gobject");
const names = @import("../names.zig");

/// Shared method implementations for template subclasses.
pub fn Methods(comptime Self: type) type {
    return struct {
        /// Initializes the instance state and template children.
        pub fn instanceInit(self: *Self, _: *Self.Class) callconv(.c) void {
            initInstance(Self, self);
        }

        /// Returns the private state block for an instance.
        pub fn state(self: *Self) *Self.State {
            return stateOf(Self, self);
        }

        /// Casts the instance to its GtkWidget base type.
        pub fn widget(self: *Self) *gtk.Widget {
            return gobject.ext.as(gtk.Widget, self);
        }
    };
}

/// Generates the class struct for a template subclass.
pub fn Class(comptime Self: type, comptime class_init: *const fn (*anyopaque) callconv(.c) void) type {
    return extern struct {
        parent_class: Self.Parent.Class,
        pub const Instance = Self;
        pub var parent: *Self.Parent.Class = undefined;
        pub var offset: c_int = 0;

        /// Calls the user-provided class initializer.
        pub fn init(class: *@This()) callconv(.c) void {
            class_init(class);
        }
    };
}

/// Loads a Blueprint template from the application resource bundle.
pub fn setTemplate(comptime Self: type, class: *Self.Class, comptime template_file: [:0]const u8) void {
    gtk.Widget.Class.setTemplateFromResource(
        gobject.ext.as(gtk.Widget.Class, class),
        names.resource_base_path ++ template_file,
    );
}

/// Registers a template subclass and its private state block.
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

/// Returns the private state block for an instance.
pub fn stateOf(comptime Self: type, self: *Self) *Self.State {
    return gobject.ext.impl_helpers.getPrivate(self, Self.State, Self.Class.offset);
}

/// Creates an instance of a template subclass.
pub fn newInstance(comptime Self: type) *Self {
    return gobject.ext.newInstance(Self, .{});
}

/// Initializes an instance's state and template children.
pub fn initInstance(comptime Self: type, self: *Self) void {
    stateOf(Self, self).* = .{};
    gtk.Widget.initTemplate(gobject.ext.as(gtk.Widget, self));
}

/// Marks an instance disposed and reports whether cleanup should run.
pub fn beginDispose(comptime Self: type, self: *Self) bool {
    const data = stateOf(Self, self);
    if (data.disposed) return false;
    data.disposed = true;
    return true;
}

/// Disposes the template children of an instance.
pub fn disposeTemplate(comptime Self: type, self: *Self) void {
    gtk.Widget.disposeTemplate(gobject.ext.as(gtk.Widget, self), Self.getGObjectType());
}

/// Chains dispose to the parent GObject class.
pub fn chainDispose(comptime Self: type, self: *Self) void {
    gobject.Object.virtual_methods.dispose.call(Self.Class.parent, gobject.ext.as(Self.Parent, self));
}

/// Runs the template dispose protocol and chains to the parent.
pub fn dispose(comptime Self: type, self: *Self) void {
    if (beginDispose(Self, self)) disposeTemplate(Self, self);
    chainDispose(Self, self);
}
