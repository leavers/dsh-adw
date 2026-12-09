//! Header bar with `start`, `mid`, and `end` slots. See `HeaderBar`.
const std = @import("std");
const gobject = @import("gobject");
const gtk = @import("gtk");
const template = @import("../host/template.zig");

/// Header bar that keeps its row at the left edge and packs children into one
/// of three slots.
///
/// `AdwHeaderBar` lays its title widget out with a `GtkCenterBox`, which
/// centres it and so pushes the whole row right by the wider of the two side
/// boxes. The tabs must start at the bar's left edge, so this is a plain box
/// wearing the `headerbar` CSS node name, with the row split into slots
/// instead of a centre widget:
///
/// - `[start]` and `[end]` are declared any number of times and append to
///   their slot, like `AdwHeaderBar`'s tags of the same name. The start slot
///   also carries the left window controls, so a start child sits right after
///   them.
/// - `[mid]` takes whatever width they leave and keeps its children
///   left-aligned. This is where the tab row goes.
///
/// The row sits inside a `GtkWindowHandle`, and the template puts that handle
/// directly under the box: Adwaita's stylesheet only pads a
/// `headerbar > windowhandle > box` subtree, and the handle is also what makes
/// the empty space drag the window.
pub const HeaderBar = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Gtk.Box`).
    pub const Parent = gtk.Box;
    /// Interfaces implemented by `HeaderBar` (`Gtk.Buildable`).
    pub const Implements = [_]type{gtk.Buildable};

    /// Alias for this subclass type.
    const Self = @This();

    /// Parent `GtkBuildableIface` vtable saved during interface initialization.
    var parent_buildable: *gtk.BuildableIface = undefined;

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Slot holding children tagged `[start]`.
        start_slot: ?*gtk.Box = null,
        /// Slot holding children tagged `[mid]`; takes the remaining width.
        mid_slot: ?*gtk.Box = null,
        /// Slot holding children tagged `[end]`.
        end_slot: ?*gtk.Box = null,
        /// Whether the window is fullscreen; hides the window controls.
        fullscreened: bool = false,
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-header-bar` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-header-bar", &init, &.{
        gobject.ext.implement(gtk.Buildable, .{ .init = &buildableInit }),
    });

    /// GObject class struct generated for `HeaderBar`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{ "start_slot", "mid_slot", "end_slot" };

    /// GObject properties exposed by `HeaderBar` for Blueprint bindings.
    pub const properties = struct {
        /// Whether the window is fullscreen.
        pub const fullscreened = C.boolProperty("fullscreened", "fullscreened");
    };

    /// Loads the template, binds the slots, and registers the property.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        gtk.Widget.Class.setCssName(class.as(gtk.Widget.Class), "headerbar");
        class.setTemplate("/ui/header-bar.ui");
        inline for (template_children) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        gobject.ext.registerProperties(class, &.{properties.fullscreened.impl});
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Initializes the private state and template children.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Overrides GtkBuildable.add_child so tagged children become slot children.
    fn buildableInit(iface: *gtk.BuildableIface) callconv(.c) void {
        parent_buildable = @ptrCast(@alignCast(gobject.TypeInterface.peekParent(@ptrCast(@alignCast(iface))).?));
        iface.f_add_child = @ptrCast(&addChild);
    }

    /// Routes a tagged child into its slot; untagged children stay box children.
    fn addChild(
        buildable: *gtk.Buildable,
        builder: *gtk.Builder,
        child: *gobject.Object,
        child_type: ?[*:0]const u8,
    ) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(buildable));
        if (gobject.ext.cast(gtk.Widget, child)) |child_widget| {
            if (child_type) |tag| {
                if (slotFor(private(self), std.mem.span(tag))) |slot| {
                    gtk.Box.append(slot, child_widget);
                    return;
                }
            }
        }
        parent_buildable.f_add_child.?(buildable, builder, child, child_type);
    }

    /// Returns the slot a buildable tag names.
    fn slotFor(data: *Private, tag: []const u8) ?*gtk.Box {
        if (std.mem.eql(u8, tag, "start")) return data.start_slot;
        if (std.mem.eql(u8, tag, "mid")) return data.mid_slot;
        if (std.mem.eql(u8, tag, "end")) return data.end_slot;
        return null;
    }

    /// Disposes the instance and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        C.dispose(self);
    }
};
