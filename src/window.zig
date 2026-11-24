const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const Chrome = @import("chrome.zig").Chrome;
const WebView = @import("web_view.zig").WebView;
const template = @import("host/template.zig");

pub const Window = extern struct {
    parent_instance: Parent,

    pub const Parent = adw.ApplicationWindow;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwWindow", &init);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        web_view: ?*WebView = null,
        disposed: bool = false,
    };

    const template_children = [_][:0]const u8{"web_view"};

    /// Loads the template, binds children, and installs template callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = Chrome.getGObjectType();
        _ = WebView.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/window.ui");
        inline for (template_children) |name| {
            gtk.ext.impl_helpers.bindTemplateChildPrivate(class, name, State, Class.offset, .{});
        }
        gtk.Widget.Class.bindTemplateCallbackFull(
            gobject.ext.as(gtk.Widget.Class, class),
            "on_title",
            @ptrCast(&onTitle),
        );
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub const state = template.Methods(Self).state;

    /// Returns the window as its GtkWindow base type.
    pub fn native(self: *Self) *gtk.Window {
        return gobject.ext.as(gtk.Window, self);
    }

    pub const widget = template.Methods(Self).widget;

    /// Initializes the template and registers window-scoped actions.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        template.initInstance(Self, self);
        self.registerActions();
    }

    /// Creates a window bound to the given application.
    pub fn new(app: *adw.Application) *Self {
        return gobject.ext.newInstance(Self, .{ .application = app });
    }

    /// Registers window-scoped actions.
    fn registerActions(self: *Self) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        actions.add(Self, self, map, .{ .name = "reload", .callback = &onReload });
        actions.add(Self, self, map, .{
            .name = "load-uri",
            .callback = &onLoadUri,
            .parameter_type = "s",
        });
        const fullscreen = gio.PropertyAction.new("fullscreen", @ptrCast(@alignCast(self)), "fullscreened");
        map.addAction(gobject.ext.as(gio.Action, fullscreen));
        fullscreen.unref();
        actions.add(Self, self, map, .{ .name = "close", .callback = &onClose });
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

    /// Closes the window.
    fn onClose(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.close(self.native());
    }

    /// Synchronizes the window title with the web view title.
    fn onTitle(_: *WebView, title: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.setTitle(self.native(), title);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
