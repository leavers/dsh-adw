//! GObject plumbing for widget and application subclasses: class registration,
//! private state, Blueprint template wiring, and the dispose protocol.
const std = @import("std");
const gtk = @import("gtk");
const gobject = @import("gobject");
const names = @import("../shared/names.zig");

/// Generates the `GtkBuildable` child handler for a class that routes its own
/// children. `route` returns whether it took the child; a false falls through
/// to the parent class, which is how untagged template children stay ordinary
/// box children.
fn buildableFor(
    comptime Self: type,
    comptime route: *const fn (*Self, *gtk.Widget, ?[*:0]const u8) bool,
) type {
    return struct {
        /// Parent vtable saved when the class installed the handler.
        var parent: *gtk.BuildableIface = undefined;

        /// Installs `addChild` as the class's child handler.
        pub fn init(iface: *gtk.BuildableIface) callconv(.c) void {
            parent = @ptrCast(@alignCast(gobject.TypeInterface.peekParent(@ptrCast(@alignCast(iface))).?));
            iface.f_add_child = @ptrCast(&addChild);
        }

        /// Routes the child through `route`, or to the parent class.
        fn addChild(
            buildable_object: *gtk.Buildable,
            builder: *gtk.Builder,
            child: *gobject.Object,
            child_type: ?[*:0]const u8,
        ) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(buildable_object));
            if (gobject.ext.cast(gtk.Widget, child)) |child_widget| {
                if (route(self, child_widget, child_type)) return;
            }
            parent.f_add_child.?(buildable_object, builder, child, child_type);
        }
    };
}

/// Generates a GObject class struct with template and callback helpers.
fn ClassStruct(
    comptime Self: type,
    comptime Private: ?type,
    comptime class_init: *const fn (*anyopaque) callconv(.c) void,
) type {
    return extern struct {
        /// Base GObject class struct embedded at offset 0 for C ABI inheritance.
        parent_class: Self.Parent.Class,
        /// Instance struct type paired with this class.
        pub const Instance = Self;
        /// Resolved parent class pointer populated during GType registration.
        pub var parent: *Self.Parent.Class = undefined;

        /// Calls the user-provided class initializer.
        pub fn init(class: *@This()) callconv(.c) void {
            class_init(class);
        }

        /// Upcasts this class struct to a parent class or interface type.
        pub fn as(class: *@This(), comptime T: type) *T {
            return gobject.ext.as(T, class);
        }

        /// Loads a Blueprint template from the application resource bundle.
        pub fn setTemplate(class: *@This(), comptime template_file: [:0]const u8) void {
            gtk.Widget.Class.setTemplateFromResource(
                class.as(gtk.Widget.Class),
                names.resource_base_path ++ template_file,
            );
        }

        /// Binds a template child for lookup through `Gtk.Widget.getTemplateChild`.
        pub fn bindTemplateChild(class: *@This(), comptime name: [:0]const u8) void {
            gtk.Widget.Class.bindTemplateChildFull(class.as(gtk.Widget.Class), name, 0, 0);
        }

        /// Binds a template child widget to the matching field in Private.
        pub fn bindTemplateChildPrivate(
            class: *@This(),
            comptime name: [:0]const u8,
            comptime options: gtk.ext.BindTemplateChildOptions,
        ) void {
            const P = Private orelse @compileError("bindTemplateChildPrivate requires a Private struct");
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, P, P.offset, options);
        }

        /// Binds a template callback symbol after verifying its C ABI signature.
        pub fn bindTemplateCallback(
            class: *@This(),
            comptime name: [:0]const u8,
            comptime func: anytype,
        ) void {
            comptime {
                const ptr_ti = @typeInfo(@TypeOf(func));
                if (ptr_ti != .pointer or ptr_ti.pointer.size != .one) {
                    @compileError("bound callback must be a single-item function pointer");
                }
                const fn_ti = @typeInfo(ptr_ti.pointer.child);
                if (fn_ti != .@"fn") {
                    @compileError("bound callback must point to a function");
                }
                if (fn_ti.@"fn".return_type == bool) {
                    @compileError("bound callback must return c_int instead of bool");
                }
            }
            gtk.Widget.Class.bindTemplateCallbackFull(class.as(gtk.Widget.Class), name, @ptrCast(func));
        }
    };
}

/// Shared GObject and template plumbing for a subclass with optional Private state.
pub fn Common(comptime Self: type, comptime Private: ?type) type {
    return struct {
        /// Upcasts an instance to a parent class or implemented interface.
        pub fn as(self: *Self, comptime T: type) *T {
            return gobject.ext.as(T, self);
        }

        /// Casts the instance to its GtkWidget base type.
        pub fn widget(self: *Self) *gtk.Widget {
            return as(self, gtk.Widget);
        }

        /// Returns a borrowed child declared in this widget's template.
        pub fn templateChild(self: *Self, comptime name: [:0]const u8, comptime T: type) *T {
            const child = gtk.Widget.getTemplateChild(widget(self), Self.getGObjectType(), name);
            // Only children registered with `bindTemplateChild*` are found; a
            // miss here means the class forgot the binding, and GTK types the
            // lookup as non-optional, so test the address.
            std.debug.assert(@intFromPtr(child) != 0);
            return @ptrCast(@alignCast(child));
        }

        /// Returns the private state block for an instance. Keep non-pub on Self.
        pub const private = if (Private) |P| (struct {
            /// Looks up the instance's Private struct by GType offset.
            fn private(self: *Self) *P {
                return gobject.ext.impl_helpers.getPrivate(self, P, P.offset);
            }
        }).private else {};

        /// Generates the class struct for the subclass.
        pub fn Class(comptime class_init: *const fn (*anyopaque) callconv(.c) void) type {
            return ClassStruct(Self, Private, class_init);
        }

        /// Registers the GObject subclass and its Private state block.
        pub fn defineClass(
            comptime name: [:0]const u8,
            instance_init: *const fn (*Self, *Self.Class) callconv(.c) void,
            comptime implements: []const gobject.ext.InterfaceImplementation,
        ) fn () callconv(.c) gobject.Type {
            return gobject.ext.defineClass(Self, .{
                .name = name,
                .instanceInit = instance_init,
                .classInit = &Self.Class.init,
                .parent_class = &Self.Class.parent,
                .implements = implements,
                .private = if (Private) |P| .{ .Type = P, .offset = &P.offset } else null,
            });
        }

        /// Creates an instance of the subclass with default properties.
        pub fn newInstance() *Self {
            return gobject.ext.newInstance(Self, .{});
        }

        /// Defines a boolean GObject property backed by a Private field.
        pub fn boolProperty(comptime prop_name: [:0]const u8, comptime field_name: []const u8) type {
            return struct {
                /// GObject property name registered on the class.
                pub const name = prop_name;
                /// Property definition and accessor descriptor for gobject-ext.
                pub const impl = gobject.ext.defineProperty(name, Self, bool, .{
                    .default = false,
                    .accessor = gobject.ext.privateFieldAccessor(Self, Private.?, &Private.?.offset, field_name),
                });
            };
        }

        /// Initializes Private state and template children for an instance.
        pub fn initInstance(self: *Self) void {
            if (Private != null) private(self).* = .{};
            gtk.Widget.initTemplate(widget(self));
        }

        /// Default instance_init callback for template subclasses needing no extra setup.
        pub fn instanceInit(self: *Self, _: *Self.Class) callconv(.c) void {
            initInstance(self);
        }

        /// Marks an instance disposed and reports whether cleanup should run.
        pub fn beginDispose(self: *Self) bool {
            const data = private(self);
            if (data.disposed) return false;
            data.disposed = true;
            return true;
        }

        /// Disposes the template children of an instance.
        pub fn disposeTemplate(self: *Self) void {
            gtk.Widget.disposeTemplate(widget(self), Self.getGObjectType());
        }

        /// Chains dispose to the parent GObject class.
        pub fn chainDispose(self: *Self) void {
            gobject.Object.virtual_methods.dispose.call(Self.Class.parent, as(self, Self.Parent));
        }

        /// Runs the template dispose protocol and chains to the parent.
        pub fn dispose(self: *Self) callconv(.c) void {
            if (beginDispose(self)) disposeTemplate(self);
            chainDispose(self);
        }

        /// `GtkBuildable` child handler for this class, see `buildableFor`.
        pub fn buildable(
            comptime route: *const fn (*Self, *gtk.Widget, ?[*:0]const u8) bool,
        ) type {
            return buildableFor(Self, route);
        }
    };
}
