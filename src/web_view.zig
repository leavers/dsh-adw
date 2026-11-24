const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const template = @import("host/template.zig");
const webkit = @import("webkit_abi");
const names = @import("names.zig");
const allocator = std.heap.page_allocator;

pub const WebView = extern struct {
    parent_instance: Parent,

    pub const Parent = gtk.Box;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwWebView", &instanceInit);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        web_view: ?*webkit.WebView = null,
        group: ?*gio.SimpleActionGroup = null,
        disposed: bool = false,
    };

    pub const signals = struct {
        pub const title_changed = struct {
            pub const name = "title-changed";
            pub const connect = impl.connect;
            const impl = gobject.ext.defineSignal(name, Self, &.{[*:0]const u8}, void);
        };
    };

    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        template.setTemplate(Self, class, "/ui/web-view.ui");
        signals.title_changed.impl.register(.{});
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    fn instanceInit(self: *Self, _: *Class) callconv(.c) void {
        template.initInstance(Self, self);
    }

    pub fn state(self: *Self) *State {
        return template.state(Self, self);
    }

    pub fn widget(self: *Self) *gtk.Widget {
        return gobject.ext.as(gtk.Widget, self);
    }

    pub fn create() !*Self {
        const self = template.newInstance(Self);
        const data = self.state();

        const base = try dataDirectory();
        defer allocator.free(base);
        const data_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/data", .{base}, 0);
        defer allocator.free(data_dir);
        const cache_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/cache", .{base}, 0);
        defer allocator.free(cache_dir);
        try std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), data_dir);
        try std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), cache_dir);

        const session = webkit.webkit_network_session_new(data_dir, cache_dir);
        const object = gobject.Object.new(
            webkit.webkit_web_view_get_type(),
            "network-session",
            session,
            @as(?[*:0]const u8, null),
        );
        gobject.Object.unref(@ptrCast(@alignCast(session)));

        const web_widget: *gtk.Widget = @ptrCast(@alignCast(object));
        gtk.Widget.setHexpand(web_widget, 1);
        gtk.Widget.setVexpand(web_widget, 1);
        data.web_view = @ptrCast(@alignCast(object));
        gtk.Box.append(gobject.ext.as(gtk.Box, self), web_widget);

        _ = gobject.signalConnectData(object, "create", @ptrCast(&onCreate), self, null, .{});
        _ = gobject.signalConnectData(object, "notify::title", @ptrCast(&onTitle), self, null, .{});

        const group = gio.SimpleActionGroup.new();
        data.group = group;
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "reload",
            .callback = &onReload,
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "load-uri",
            .callback = &onLoadUri,
            .parameter_type = glib.VariantType.new("s"),
        });
        gtk.Widget.insertActionGroup(self.widget(), "view", gobject.ext.as(gio.ActionGroup, group));
        gobject.Object.unref(@ptrCast(@alignCast(group)));

        return self;
    }

    fn dataDirectory() ![:0]u8 {
        if (glib.getenv("XDG_DATA_HOME")) |value| {
            return std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw", .{std.mem.span(value)}, 0);
        }
        const home = glib.getenv("HOME") orelse return error.HomeNotSet;
        return std.fmt.allocPrintSentinel(allocator, "{s}/.local/share/dsh-adw", .{std.mem.span(home)}, 0);
    }

    fn onReload(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.state().web_view) |view| webkit.webkit_web_view_reload(view);
    }

    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        webkit.webkit_web_view_load_uri(view, glib.Variant.getString(parameter.?, null));
    }

    fn onCreate(
        _: *webkit.WebView,
        action: *webkit.NavigationAction,
        _: ?*anyopaque,
    ) callconv(.c) ?*gtk.Widget {
        const request = webkit.webkit_navigation_action_get_request(action);
        const uri = webkit.webkit_uri_request_get_uri(request);
        _ = gio.AppInfo.launchDefaultForUri(uri, null, null);
        return null;
    }

    fn onTitle(_: *webkit.WebView, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        const title = webkit.webkit_web_view_get_title(view) orelse return;
        signals.title_changed.impl.emit(self, null, .{title}, null);
    }

    fn dispose(self: *Self) callconv(.c) void {
        template.dispose(Self, self);
    }
};
