const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const Application = @import("application.zig").Application;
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

    pub const getGObjectType = template.defineClass(Self, "DshAdwWindow", &instanceInit);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        app: ?*Application = null,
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

    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/window.ui");
        inline for (template_children) |name| {
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, State, Class.offset, .{});
        }
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    fn instanceInit(self: *Self, _: *Class) callconv(.c) void {
        template.initInstance(Self, self);
    }

    pub fn state(self: *Self) *State {
        return template.state(Self, self);
    }

    pub fn native(self: *Self) *gtk.Window {
        return gobject.ext.as(gtk.Window, self);
    }

    pub fn widget(self: *Self) *gtk.Widget {
        return gobject.ext.as(gtk.Widget, self);
    }

    pub fn create(app: *Application) !*Self {
        const self = template.newInstance(Self);
        self.state().app = app;
        self.setup() catch |err| {
            gtk.Window.destroy(self.native());
            return err;
        };
        return self;
    }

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

    fn registerAccels(self: *Self, app: *Application) void {
        _ = self;
        const application = gobject.ext.as(gtk.Application, app);
        gtk.Application.setAccelsForAction(application, "win.reload", @ptrCast(&reload_accels));
        gtk.Application.setAccelsForAction(application, "win.fullscreen", @ptrCast(&fullscreen_accels));
        gtk.Application.setAccelsForAction(application, "win.close", @ptrCast(&close_accels));
    }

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

    fn onReload(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        _ = gtk.Widget.activateAction(view.widget(), "view.reload", null);
    }

    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load-uri", parameter);
    }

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

    fn onClose(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.close(self.native());
    }

    fn onMotion(_: *gtk.EventControllerMotion, _: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.state().pointer_y = y;
        if (y <= hot_zone) {
            self.revealHeader();
        } else if (y > self.headerBottom() + leave_margin) {
            self.concealHeader();
        }
    }

    fn onEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.revealHeader();
    }

    fn onLeave(_: *gtk.EventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.concealHeader();
    }

    fn onPopoverVisible(_: *gtk.Popover, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.popoverVisible()) self.revealHeader() else self.concealHeader();
    }

    fn revealHeader(self: *Self) void {
        const data = self.state();
        if (data.header_revealer) |revealer| gtk.Revealer.setRevealChild(revealer, 1);
    }

    fn concealHeader(self: *Self) void {
        if (self.popoverVisible()) return;
        const data = self.state();
        if (data.header_revealer) |revealer| gtk.Revealer.setRevealChild(revealer, 0);
    }

    fn popoverVisible(self: *Self) bool {
        const data = self.state();
        const popover = data.theme_popover orelse return false;
        return gtk.Widget.getVisible(gobject.ext.as(gtk.Widget, popover)) != 0;
    }

    fn headerBottom(self: *Self) f64 {
        const data = self.state();
        const header = data.header orelse return 0;
        return @floatFromInt(gtk.Widget.getHeight(gobject.ext.as(gtk.Widget, header)));
    }

    fn onTitle(_: *WebView, title: [*:0]const u8, data: *Window) callconv(.c) void {
        const self = data;
        const window_title = self.state().window_title orelse return;
        adw.WindowTitle.setTitle(window_title, title);
        gtk.Window.setTitle(self.native(), title);
    }

    fn onDestroy(_: *gtk.Window, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const app = self.state().app orelse return;
        if (app.state().window == self) app.state().window = null;
    }

    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
