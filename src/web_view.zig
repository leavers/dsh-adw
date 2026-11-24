const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const template = @import("host/template.zig");
const webkit = @import("webkit_abi");
const allocator = std.heap.page_allocator;

pub const WebView = extern struct {
    parent_instance: Parent,

    pub const Parent = adw.Bin;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwWebView", &init);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        web_view: ?*webkit.WebView = null,
        disposed: bool = false,
    };

    pub const signals = struct {
        pub const title_changed = struct {
            pub const name = "title-changed";
            pub const connect = impl.connect;
            const impl = gobject.ext.defineSignal(name, Self, &.{[*:0]const u8}, void);
        };
    };

    /// Registers the title signal and dispose hook.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        signals.title_changed.impl.register(.{});
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub const state = template.Methods(Self).state;

    pub const widget = template.Methods(Self).widget;

    /// Initializes the WebKit view and view-scoped actions.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        self.state().* = .{};
        gtk.Widget.setHexpand(self.widget(), 1);
        gtk.Widget.setVexpand(self.widget(), 1);
        self.setup() catch |err| {
            std.debug.print("Cannot initialize web view: {s}\n", .{@errorName(err)});
        };
    }

    /// Creates the WebKit view and its view-scoped actions.
    fn setup(self: *Self) !void {
        const data = self.state();

        const data_dir = try ensureSubdir(glib.getUserDataDir(), "dsh-adw/data");
        defer allocator.free(data_dir);
        const cache_dir = try ensureSubdir(glib.getUserCacheDir(), "dsh-adw");
        defer allocator.free(cache_dir);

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
        adw.Bin.setChild(gobject.ext.as(adw.Bin, self), web_widget);

        _ = gobject.signalConnectData(object, "create", @ptrCast(&onCreate), self, null, .{});
        _ = gobject.signalConnectData(object, "notify::title", @ptrCast(&onTitle), self, null, .{});

        const group = gio.SimpleActionGroup.new();
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "reload",
            .callback = &onReload,
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "load-uri",
            .callback = &onLoadUri,
            .parameter_type = "s",
        });
        gtk.Widget.insertActionGroup(self.widget(), "view", gobject.ext.as(gio.ActionGroup, group));
        gobject.Object.unref(@ptrCast(@alignCast(group)));
    }

    /// Joins a base directory and relative path, creating missing parents.
    fn ensureSubdir(base: [*:0]const u8, sub: []const u8) ![:0]u8 {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ std.mem.span(base), sub }, 0);
        errdefer allocator.free(path);
        if (glib.mkdirWithParents(path, 0o700) != 0) return error.DirectoryCreateFailed;
        return path;
    }

    /// Reloads the current document.
    fn onReload(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (self.state().web_view) |view| webkit.webkit_web_view_reload(view);
    }

    /// Loads a URI received from the load-uri action.
    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        webkit.webkit_web_view_load_uri(view, glib.Variant.getString(parameter.?, null));
    }

    /// Opens new-window requests in the default browser.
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

    /// Emits title-changed with the current document title.
    fn onTitle(_: *webkit.WebView, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.state().web_view orelse return;
        const title = webkit.webkit_web_view_get_title(view) orelse return;
        signals.title_changed.impl.emit(self, null, .{title}, null);
    }

    /// Clears the child widget and chains to the parent dispose.
    fn dispose(self: *Self) callconv(.c) void {
        if (template.beginDispose(Self, self)) {
            adw.Bin.setChild(gobject.ext.as(adw.Bin, self), null);
        }
        template.chainDispose(Self, self);
    }
};
