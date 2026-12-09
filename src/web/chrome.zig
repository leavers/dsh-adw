const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const gobject = @import("gobject");
const gtk = @import("gtk");
const settings = @import("../preferences/settings.zig");
const ThemeSelector = @import("../widgets/theme_selector.zig").ThemeSelector;
const template = @import("../host/template.zig");

const hot_zone: f64 = 8;
const leave_margin: f64 = 12;

/// Toolbar view hosting the auto-hiding header bar above the web view.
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
        /// Toolbar view laying out the header bar and the web view below it.
        toolbar: ?*adw.ToolbarView = null,
        /// Menu button showing the current zoom percentage; resets it.
        zoom_percent: c_uint = 100,
        /// Formatted `zoom_percent`, exposed as the `zoom-label` property.
        zoom_label: [12]u8 = undefined,
        /// Whether the theme popover is currently open, pinning the header open.
        popover_open: bool = false,
        /// Whether the header bar hides until the pointer nears the top edge.
        header_hidden: bool = false,
        /// Whether the top bars are currently revealed; starts at the
        /// `Adw.ToolbarView` default.
        revealed: bool = true,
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
    pub const getGObjectType = C.defineClass("dsh-adw-chrome", &init, &.{
        gobject.ext.implement(gtk.Buildable, .{ .init = &buildableInit }),
    });

    /// GObject class struct generated for `Chrome`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{"toolbar"};

    /// GObject properties exposed by `Chrome` for Blueprint bindings.
    pub const properties = struct {
        /// Whether the window is fullscreen.
        pub const fullscreened = C.boolProperty("fullscreened", "fullscreened");
        /// Mirrors the selected tab's WebView percentage on the menu's reset button.
        pub const @"zoom-percent" = gobject.ext.defineProperty("zoom-percent", Self, c_uint, .{
            .minimum = 0,
            .maximum = 500,
            .default = 100,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .setter = &setZoomPercent }),
        });
        /// Whether the header bar hides until the pointer nears the top edge.
        pub const @"header-hidden" = gobject.ext.defineProperty("header-hidden", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .setter = &applyHeaderMode }),
        });
        /// Percentage text bound to the menu's reset button label.
        pub const @"zoom-label" = gobject.ext.defineProperty("zoom-label", Self, ?[:0]const u8, .{
            .default = "100%",
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getZoomLabel }),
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
        class.bindTemplateChild("header");
        class.bindTemplateCallback("on_motion", &onMotion);
        class.bindTemplateCallback("on_enter", &onEnter);
        class.bindTemplateCallback("on_leave", &onLeave);
        class.bindTemplateCallback("on_popover_visible", &onPopoverVisible);
        gobject.ext.registerProperties(class, &.{
            properties.@"zoom-percent",
            properties.@"zoom-label",
            properties.@"header-hidden",
            properties.fullscreened.impl,
        });
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Applies the stored header-bar mode and follows later changes to it.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        _ = gobject.signalConnectData(@ptrCast(C.as(self, gobject.Object)), "notify::fullscreened", @ptrCast(&onFullscreened), self, null, .{});
        var store = settings.Store.open() catch return;
        defer store.deinit();
        if (!store.header_available) return;
        gio.Settings.bind(store.settings, settings.hide_header_bar, C.as(self, gobject.Object), "header-hidden", .{ .get = true });
    }

    /// Auto-hides the header in fullscreen and moves the exit button into the
    /// place the window controls leave, as Epiphany does.
    fn onFullscreened(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const state = private(self);
        const fullscreen = state.fullscreened;
        const header = C.templateChild(self, "header", adw.HeaderBar);
        adw.HeaderBar.setShowStartTitleButtons(header, @intFromBool(!fullscreen));
        adw.HeaderBar.setShowEndTitleButtons(header, @intFromBool(!fullscreen));
        self.applyHeaderMode(state.header_hidden);
    }

    /// Lays the web view below the header bar, or under it while it hides.
    fn applyHeaderMode(self: *Self, hidden: bool) void {
        const data = private(self);
        data.header_hidden = hidden;
        const auto_hide = self.autoHide();
        if (data.toolbar) |toolbar| adw.ToolbarView.setExtendContentToTopEdge(toolbar, @intFromBool(auto_hide));
        self.setHeaderRevealed(!auto_hide);
    }

    /// Whether the header hides until the pointer nears the top edge: always in
    /// fullscreen, and by preference otherwise.
    fn autoHide(self: *Self) bool {
        const data = private(self);
        return data.header_hidden or data.fullscreened;
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Overrides GtkBuildable.add_child so template children become the toolbar content.
    fn buildableInit(iface: *gtk.BuildableIface) callconv(.c) void {
        parent_buildable = @ptrCast(@alignCast(gobject.TypeInterface.peekParent(@ptrCast(@alignCast(iface))).?));
        iface.f_add_child = @ptrCast(&addChild);
    }

    /// Routes widget children declared on dsh-adw-chrome into the toolbar and header bar.
    fn addChild(
        buildable: *gtk.Buildable,
        builder: *gtk.Builder,
        child: *gobject.Object,
        child_type: ?[*:0]const u8,
    ) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(buildable));
        if (gobject.ext.cast(gtk.Widget, child)) |child_widget| {
            if (child_type == null) {
                if (private(self).toolbar) |toolbar| {
                    adw.ToolbarView.setContent(toolbar, child_widget);
                    return;
                }
            } else if (std.mem.eql(u8, std.mem.span(child_type.?), "tab-view")) {
                if (private(self).toolbar) |toolbar| {
                    adw.ToolbarView.setContent(toolbar, child_widget);
                    return;
                }
            } else if (std.mem.eql(u8, std.mem.span(child_type.?), "tab-bar")) {
                adw.HeaderBar.setTitleWidget(C.templateChild(self, "header", adw.HeaderBar), child_widget);
                return;
            }
        }
        parent_buildable.f_add_child.?(buildable, builder, child, child_type);
    }

    /// Reveals or conceals the header from pointer position.
    fn onMotion(_: *gtk.EventControllerMotion, _: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (y <= hot_zone) {
            self.setHeaderRevealed(true);
        } else if (y > self.headerBottom() + leave_margin and !pointerButtonHeld(self)) {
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
        if (pointerButtonHeld(self)) return;
        self.setHeaderRevealed(false);
    }

    /// Reports whether a pointer button is down. Dragging the window moves it
    /// under a held pointer, which GTK reports as motion past the header and as
    /// a leave; the header must not hide until the drag ends.
    fn pointerButtonHeld(self: *Self) bool {
        const native = gtk.Widget.getNative(C.widget(self)) orelse return false;
        const surface = gtk.Native.getSurface(native) orelse return false;
        const seat = gdk.Display.getDefaultSeat(gdk.Surface.getDisplay(surface)) orelse return false;
        const pointer = gdk.Seat.getPointer(seat) orelse return false;
        var mask: gdk.ModifierType = @bitCast(@as(c_uint, 0));
        _ = gdk.Surface.getDevicePosition(surface, pointer, null, null, &mask);
        return mask.button1_mask;
    }

    /// Keeps the header visible while the theme popover is open.
    fn onPopoverVisible(popover: *gtk.Popover, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const open = gtk.Widget.getVisible(gobject.ext.as(gtk.Widget, popover)) != 0;
        private(self).popover_open = open;
        self.setHeaderRevealed(open);
    }

    /// Reveals or conceals the header unless the popover pins it open or the
    /// header bar is configured to stay visible.
    fn setHeaderRevealed(self: *Self, reveal: bool) void {
        const data = private(self);
        const next = reveal or data.popover_open or !self.autoHide();
        if (data.revealed == next) return;
        data.revealed = next;
        if (data.toolbar) |toolbar| adw.ToolbarView.setRevealTopBars(toolbar, @intFromBool(next));
    }

    /// Stores a zoom percentage and republishes its formatted text.
    fn setZoomPercent(self: *Self, percent: c_uint) void {
        private(self).zoom_percent = percent;
        C.as(self, gobject.Object).notify("zoom-label");
    }

    /// Formats the stored zoom percentage for the menu's reset button.
    fn getZoomLabel(self: *Self) ?[:0]const u8 {
        const data = private(self);
        return std.mem.printSentinel(&data.zoom_label, "{d}%", .{data.zoom_percent}, 0) catch unreachable;
    }

    /// Returns the header height in pixels.
    fn headerBottom(self: *Self) f64 {
        const toolbar = private(self).toolbar orelse return 0;
        return @floatFromInt(adw.ToolbarView.getTopBarHeight(toolbar));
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
