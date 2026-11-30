const std = @import("std");
const adw = @import("adw");
const gobject = @import("gobject");
const gtk = @import("gtk");
const ThemeSelector = @import("../widgets/theme_selector.zig").ThemeSelector;
const template = @import("../host/template.zig");

const hot_zone: f64 = 8;
const leave_margin: f64 = 12;

/// Overlay chrome container hosting the auto-hiding header bar and theme popover.
pub const Chrome = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Bin`).
    pub const Parent = adw.Bin;
    /// Interfaces implemented by `Chrome` (`Gtk.Buildable`).
    pub const Implements = [_]type{gtk.Buildable};

    /// Alias for this subclass type.
    const Self = @This();

    /// Parent `GtkBuildableIface` vtable saved during interface initialization.
    var parent_buildable: *gtk.BuildableIface = undefined;

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Overlay hosting the main content and floating header revealer.
        overlay: ?*gtk.Overlay = null,
        /// Header bar revealed when the pointer nears the top edge.
        header: ?*adw.HeaderBar = null,
        /// Menu button showing the current zoom percentage; resets it.
        zoom_reset: ?*gtk.Button = null,
        /// Whether the theme popover is currently open, pinning the header open.
        popover_open: bool = false,
        /// Whether the header bar revealer is currently shown.
        header_revealed: bool = false,
        /// Mirrors the window fullscreen state for the header and menu.
        fullscreened: bool = false,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-chrome` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-chrome", C.instanceInit, &.{
        gobject.ext.implement(gtk.Buildable, .{ .init = &buildableInit }),
    });

    /// GObject class struct generated for `Chrome`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{
        "overlay",
        "header",
        "zoom_reset",
    };

    /// GObject properties exposed by `Chrome` for Blueprint bindings.
    pub const properties = struct {
        /// Whether the overlay header bar is currently revealed.
        pub const @"header-revealed" = C.boolProperty("header-revealed", "header_revealed");
        /// Whether the window is fullscreen.
        pub const fullscreened = C.boolProperty("fullscreened", "fullscreened");
        /// Mirrors the WebView percentage on the menu's reset button.
        pub const @"zoom-percent" = gobject.ext.defineProperty("zoom-percent", Self, c_uint, .{
            .minimum = 0,
            .maximum = 500,
            .default = 100,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .setter = &setZoomPercent }),
        });
    };

    /// Loads the template, binds children, registers properties, and installs callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = ThemeSelector.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/chrome.ui");
        inline for (template_children) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_motion", &onMotion);
        class.bindTemplateCallback("on_enter", &onEnter);
        class.bindTemplateCallback("on_leave", &onLeave);
        class.bindTemplateCallback("on_popover_visible", &onPopoverVisible);
        gobject.ext.registerProperties(class, &.{
            properties.@"header-revealed".impl,
            properties.fullscreened.impl,
            properties.@"zoom-percent",
        });
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Overrides GtkBuildable.add_child so template children populate the inner overlay.
    fn buildableInit(iface: *gtk.BuildableIface) callconv(.c) void {
        parent_buildable = @ptrCast(@alignCast(gobject.TypeInterface.peekParent(@ptrCast(@alignCast(iface))).?));
        iface.f_add_child = @ptrCast(&addChild);
    }

    /// Routes widget children declared on dsh-adw-chrome into its inner overlay.
    fn addChild(
        buildable: *gtk.Buildable,
        builder: *gtk.Builder,
        child: *gobject.Object,
        child_type: ?[*:0]const u8,
    ) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(buildable));
        if (child_type == null) {
            if (gobject.ext.cast(gtk.Widget, child)) |child_widget| {
                if (private(self).overlay) |overlay| {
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
        private(self).popover_open = open;
        self.setHeaderRevealed(open);
    }

    /// Reveals or conceals the header unless the popover keeps it open.
    fn setHeaderRevealed(self: *Self, reveal: bool) void {
        const data = private(self);
        const next = reveal or data.popover_open;
        if (data.header_revealed == next) return;
        data.header_revealed = next;
        C.as(self, gobject.Object).notifyByPspec(properties.@"header-revealed".impl.param_spec);
    }

    /// Mirrors a zoom percentage onto the menu's reset button.
    fn setZoomPercent(self: *Self, percent: c_uint) void {
        const button = private(self).zoom_reset orelse return;
        var buffer: [12]u8 = undefined;
        gtk.Button.setLabel(button, std.mem.printSentinel(&buffer, "{d}%", .{percent}, 0) catch unreachable);
    }

    /// Returns the header height in pixels.
    fn headerBottom(self: *Self) f64 {
        const header = private(self).header orelse return 0;
        return @floatFromInt(gtk.Widget.getHeight(gobject.ext.as(gtk.Widget, header)));
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            // AdwBin keeps a raw pointer to its child; clear it before the
            // template tears the child down so dispose cannot unparent twice.
            adw.Bin.setChild(C.as(self, adw.Bin), null);
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
