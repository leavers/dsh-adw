const adw = @import("adw");
const gobject = @import("gobject");
const gtk = @import("gtk");
const ThemeSelector = @import("theme_selector.zig").ThemeSelector;
const template = @import("host/template.zig");

const hot_zone: f64 = 8;
const leave_margin: f64 = 12;

pub const Chrome = extern struct {
    parent_instance: Parent,

    pub const Parent = adw.Bin;
    pub const Implements = [_]type{gtk.Buildable};

    const Self = @This();

    var parent_buildable: *gtk.BuildableIface = undefined;

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "DshAdwChrome",
        .instanceInit = template.Methods(Self).instanceInit,
        .classInit = &Self.Class.init,
        .parent_class = &Self.Class.parent,
        .private = .{ .Type = Self.State, .offset = &Self.Class.offset },
        .implements = &.{
            gobject.ext.implement(gtk.Buildable, .{ .init = &buildableInit }),
        },
    });

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        overlay: ?*gtk.Overlay = null,
        header: ?*adw.HeaderBar = null,
        header_revealer: ?*gtk.Revealer = null,
        popover_open: bool = false,
        disposed: bool = false,
    };

    const template_children = [_][:0]const u8{
        "overlay",
        "header",
        "header_revealer",
    };

    /// Loads the template, binds children, and installs chrome callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = ThemeSelector.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/chrome.ui");
        inline for (template_children) |name| {
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, State, Class.offset, .{});
        }
        const widget_class = gobject.ext.as(gtk.Widget.Class, class);
        gtk.Widget.Class.bindTemplateCallbackFull(widget_class, "on_motion", @ptrCast(&onMotion));
        gtk.Widget.Class.bindTemplateCallbackFull(widget_class, "on_enter", @ptrCast(&onEnter));
        gtk.Widget.Class.bindTemplateCallbackFull(widget_class, "on_leave", @ptrCast(&onLeave));
        gtk.Widget.Class.bindTemplateCallbackFull(widget_class, "on_popover_visible", @ptrCast(&onPopoverVisible));
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub const state = template.Methods(Self).state;

    pub const widget = template.Methods(Self).widget;

    /// Overrides GtkBuildable.add_child so template children populate the inner overlay.
    fn buildableInit(iface: *gtk.BuildableIface) callconv(.c) void {
        parent_buildable = @ptrCast(@alignCast(gobject.TypeInterface.peekParent(@ptrCast(@alignCast(iface))).?));
        iface.f_add_child = @ptrCast(&addChild);
    }

    /// Routes widget children declared on DshAdwChrome into its inner overlay.
    fn addChild(
        buildable: *gtk.Buildable,
        builder: *gtk.Builder,
        child: *gobject.Object,
        child_type: ?[*:0]const u8,
    ) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(buildable));
        if (child_type == null) {
            if (gobject.ext.cast(gtk.Widget, child)) |child_widget| {
                if (self.state().overlay) |overlay| {
                    gtk.Overlay.setChild(overlay, child_widget);
                    return;
                }
            }
        }
        parent_buildable.f_add_child.?(buildable, builder, child, child_type);
    }

    /// Reveals or conceals the header from pointer position.
    fn onMotion(_: *gtk.EventControllerMotion, _: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (y <= hot_zone) {
            self.setHeaderRevealed(true);
        } else if (y > self.headerBottom() + leave_margin) {
            self.setHeaderRevealed(false);
        }
    }

    /// Reveals the header when the pointer enters the overlay.
    fn onEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.setHeaderRevealed(true);
    }

    /// Conceals the header when the pointer leaves the overlay.
    fn onLeave(_: *gtk.EventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.setHeaderRevealed(false);
    }

    /// Keeps the header visible while the theme popover is open.
    fn onPopoverVisible(popover: *gtk.Popover, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const open = gtk.Widget.getVisible(gobject.ext.as(gtk.Widget, popover)) != 0;
        self.state().popover_open = open;
        self.setHeaderRevealed(open);
    }

    /// Reveals or conceals the header unless the popover keeps it open.
    fn setHeaderRevealed(self: *Self, reveal: bool) void {
        const data = self.state();
        const revealer = data.header_revealer orelse return;
        gtk.Revealer.setRevealChild(revealer, @intFromBool(reveal or data.popover_open));
    }

    /// Returns the header height in pixels.
    fn headerBottom(self: *Self) f64 {
        const header = self.state().header orelse return 0;
        return @floatFromInt(gtk.Widget.getHeight(gobject.ext.as(gtk.Widget, header)));
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
