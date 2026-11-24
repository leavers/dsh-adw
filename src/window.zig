const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const ThemeSelector = @import("theme_selector.zig").ThemeSelector;
const WebView = @import("web_view.zig").WebView;
const template = @import("host/template.zig");

const hot_zone: f64 = 8;
const leave_margin: f64 = 12;

const reload_accels = [_]?[*:0]const u8{ "F5", null };
const fullscreen_accels = [_]?[*:0]const u8{ "F11", null };
const close_accels = [_]?[*:0]const u8{ "<control>w", null };

pub const Window = extern struct {
    parent_instance: Parent,

    pub const Parent = adw.ApplicationWindow;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwWindow", template.Methods(Self).instanceInit);

    pub const Class = template.Class(Self, classInit);

    pub const signals = struct {
        pub const closed = struct {
            pub const name = "closed";
            pub const connect = impl.connect;
            const impl = gobject.ext.defineSignal(name, Self, &.{}, void);
        };
    };

    pub const State = struct {
        app: ?*adw.Application = null,
        web_view: ?*WebView = null,
        view_slot: ?*gtk.Box = null,
        theme_selector_slot: ?*gtk.Box = null,
        header: ?*adw.HeaderBar = null,
        header_revealer: ?*gtk.Revealer = null,
        window_title: ?*adw.WindowTitle = null,
        theme_popover: ?*gtk.Popover = null,
        pointer_y: f64 = 0,
        disposed: bool = false,
    };

    const template_children = [_][:0]const u8{
        "header",
        "window_title",
        "header_revealer",
        "theme_popover",
        "view_slot",
        "theme_selector_slot",
    };

    /// Loads the template, binds children, and registers the closed signal.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/window.ui");
        signals.closed.impl.register(.{});
        inline for (template_children) |name| {
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, State, Class.offset, .{});
        }
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub const state = template.Methods(Self).state;

    /// Returns the window as its GtkWindow base type.
    pub fn native(self: *Self) *gtk.Window {
        return gobject.ext.as(gtk.Window, self);
    }

    pub const widget = template.Methods(Self).widget;

    /// Creates a window bound to the given application.
    pub fn create(app: *adw.Application) !*Self {
        const self = template.newInstance(Self);
        self.state().app = app;
        self.setup() catch |err| {
            gtk.Window.destroy(self.native());
            return err;
        };
        return self;
    }

    /// Builds the web view, selector, chrome, and signals.
    fn setup(self: *Self) !void {
        const data = self.state();
        const app = data.app orelse return error.ApplicationNotReady;
        gtk.Window.setApplication(self.native(), gobject.ext.as(gtk.Application, app));

        const view = try WebView.create();
        data.web_view = view;
        gtk.Box.append(data.view_slot.?, view.widget());

        const theme_selector = ThemeSelector.create();
        gtk.Box.append(data.theme_selector_slot.?, theme_selector.widget());

        self.registerActions();
        self.registerAccels(app);
        self.connectChrome();

        _ = gobject.signalConnectData(@ptrCast(@alignCast(self.native())), "destroy", @ptrCast(&onDestroy), self, null, .{});
        _ = WebView.signals.title_changed.connect(view, *Window, onTitle, self, .{});
    }

    /// Registers window-scoped actions.
    fn registerActions(self: *Self) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        actions.add(Self, self, map, .{ .name = "reload", .callback = &onReload });
        actions.add(Self, self, map, .{
            .name = "load-uri",
            .callback = &onLoadUri,
            .parameter_type = glib.VariantType.new("s"),
        });
        actions.add(Self, self, map, .{
            .name = "fullscreen",
            .callback = &onFullscreen,
            .state = glib.Variant.newBoolean(0),
        });
        actions.add(Self, self, map, .{ .name = "close", .callback = &onClose });
    }

    /// Installs keyboard accelerators for window actions.
    fn registerAccels(self: *Self, app: *adw.Application) void {
        _ = self;
        const application = gobject.ext.as(gtk.Application, app);
        gtk.Application.setAccelsForAction(application, "win.reload", @ptrCast(&reload_accels));
        gtk.Application.setAccelsForAction(application, "win.fullscreen", @ptrCast(&fullscreen_accels));
        gtk.Application.setAccelsForAction(application, "win.close", @ptrCast(&close_accels));
    }

    /// Connects pointer and popover signals that control the header.
    fn connectChrome(self: *Self) void {
        const data = self.state();
        const motion = gtk.EventControllerMotion.new();
        gtk.Widget.addController(self.widget(), @ptrCast(@alignCast(motion)));
        _ = gobject.signalConnectData(@ptrCast(@alignCast(motion)), "motion", @ptrCast(&onMotion), self, null, .{});
        _ = gobject.signalConnectData(@ptrCast(@alignCast(motion)), "enter", @ptrCast(&onEnter), self, null, .{});
        _ = gobject.signalConnectData(@ptrCast(@alignCast(motion)), "leave", @ptrCast(&onLeave), self, null, .{});
        if (data.theme_popover) |popover| {
            _ = gobject.signalConnectData(@ptrCast(@alignCast(popover)), "notify::visible", @ptrCast(&onPopoverVisible), self, null, .{});
        }
    }

    /// Reloads the web view through its action.
    fn onReload(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        _ = gtk.Widget.activateAction(view.widget(), "view.reload", null);
    }

    /// Forwards a URI to the web view's load action.
    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load-uri", parameter);
    }

    /// Toggles fullscreen and updates the action state.
    fn onFullscreen(action: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const window = self.native();
        const fullscreen = gtk.Window.isFullscreen(window) != 0;
        if (fullscreen) {
            gtk.Window.unfullscreen(window);
        } else {
            gtk.Window.fullscreen(window);
        }
        gio.SimpleAction.setState(action, glib.Variant.newBoolean(@intFromBool(!fullscreen)));
    }

    /// Closes the window.
    fn onClose(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.close(self.native());
    }

    /// Reveals or conceals the header from pointer position.
    fn onMotion(_: *gtk.EventControllerMotion, _: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.state().pointer_y = y;
        if (y <= hot_zone) {
            self.revealHeader();
        } else if (y > self.headerBottom() + leave_margin) {
            self.concealHeader();
        }
    }

    /// Reveals the header when the pointer enters the window.
    fn onEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.revealHeader();
    }

    /// Conceals the header when the pointer leaves the window.
    fn onLeave(_: *gtk.EventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.concealHeader();
    }

    /// Keeps the header visible while the popover is open.
    fn onPopoverVisible(_: *gtk.Popover, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.popoverVisible()) self.revealHeader() else self.concealHeader();
    }

    /// Reveals the header revealer.
    fn revealHeader(self: *Self) void {
        const data = self.state();
        if (data.header_revealer) |revealer| gtk.Revealer.setRevealChild(revealer, 1);
    }

    /// Conceals the header unless the popover is open.
    fn concealHeader(self: *Self) void {
        if (self.popoverVisible()) return;
        const data = self.state();
        if (data.header_revealer) |revealer| gtk.Revealer.setRevealChild(revealer, 0);
    }

    /// Reports whether the theme popover is visible.
    fn popoverVisible(self: *Self) bool {
        const data = self.state();
        const popover = data.theme_popover orelse return false;
        return gtk.Widget.getVisible(gobject.ext.as(gtk.Widget, popover)) != 0;
    }

    /// Returns the header height in pixels.
    fn headerBottom(self: *Self) f64 {
        const data = self.state();
        const header = data.header orelse return 0;
        return @floatFromInt(gtk.Widget.getHeight(gobject.ext.as(gtk.Widget, header)));
    }

    /// Synchronizes the window title with the web view title.
    fn onTitle(_: *WebView, title: [*:0]const u8, data: *Window) callconv(.c) void {
        const self = data;
        const window_title = self.state().window_title orelse return;
        adw.WindowTitle.setTitle(window_title, title);
        gtk.Window.setTitle(self.native(), title);
    }

    /// Emits closed when the native window is destroyed.
    fn onDestroy(_: *gtk.Window, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        signals.closed.impl.emit(self, null, .{}, null);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
