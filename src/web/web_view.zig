const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const auth = @import("../connect/cookie.zig");
const coordinator = @import("../connect/coordinator.zig");
const job = @import("../connect/job.zig");
const probe = @import("../connect/probe.zig");
const url = @import("../connect/url.zig");
const watch = @import("../session/watch.zig");
const permission_store = @import("permission_store.zig");
const actions = @import("../actions.zig");
const template = @import("../host/template.zig");
const webkit = @import("webkit_abi");
const context_menu = @import("context_menu.zig");
const menu = @import("menu.zig");
const zoom = @import("zoom.zig");
const settings = @import("../preferences/settings.zig");
const web_fonts = @import("web_fonts.zig");
const permissions = @import("permissions.zig");
const allocator = std.heap.page_allocator;

pub const Load = @import("../session/load.zig").Load;

/// States exposed to the selected tab's connection banner.
pub const Connection = enum(c_uint) {
    /// No banner, also used for ordinary pages.
    online,
    /// Waiting for the connection worker, which may start a new generation.
    connecting,
    /// Waiting for WebKit to store a cookie for one specific generation.
    authorizing,
    /// A local service is unreachable or its process exited.
    offline,
    /// Another service occupies the address.
    changed,
    /// Credentials are required before loading.
    auth,
    /// A manual address challenged the anonymous monitor, not the WebKit session.
    challenge,
    /// A live owned child failed its liveness probes.
    unresponsive,
    /// A manual recheck failed too, so offer the chooser.
    still_unresponsive,
    /// A different generation is available for explicit reload.
    replaced,
    /// A connection or cookie operation failed.
    failed,
    /// A network retry failed. A subsequent healthy probe can dismiss it.
    retry_failed,
    /// WebKit failed to load the bound remote document.
    remote,

    /// A later anonymous success cannot rebind a revoked home.
    fn revokeScope(self: Connection, controller: *permissions.Controller) void {
        switch (self) {
            .offline, .changed, .auth, .challenge, .replaced => controller.setScope("", "", ""),
            else => {},
        }
    }

    /// Both phases prevent another click until the attempt ends.
    fn busy(self: Connection) bool {
        return self == .connecting or self == .authorizing;
    }
};

/// Adoption publishes a replacement before the requesting job returns its Link.
fn observedConnection(previous: Connection, status: watch.State) Connection {
    if (previous.busy() and status != .offline and status != .exited and status != .changed and
        !(status == .replaced and previous == .authorizing)) return previous;
    if (status == .online and (previous == .failed or previous == .auth or previous == .changed)) return previous;
    if (status == .unresponsive and previous == .still_unresponsive) return previous;
    return switch (status) {
        .revoked => previous,
        .online => .online,
        .offline, .exited => .offline,
        .changed => .changed,
        .auth => .auth,
        .unresponsive => .unresponsive,
        .replaced, .updated => .replaced,
    };
}

/// Use the monitor's loopback and service-path rules for remote failure handling.
fn isLocal(uri: []const u8) bool {
    const key = probe.normalize(allocator, uri) catch return false;
    allocator.free(key);
    return true;
}

/// Never navigate a restored tab or a pending cookie to a retired process.
fn currentGeneration(target: *const coordinator.Target) bool {
    if (target.source == .manual or target.source == .attached) return true;
    const live = coordinator.live(target.source) orelse return false;
    return live.generation == target.generation and std.mem.eql(u8, live.uri, target.uri);
}

/// Compares normalized origins, including the scheme and effective port.
fn sameOrigin(clean: []const u8, uri: []const u8) bool {
    const origin = (permission_store.normalizeOrigin(allocator, clean) catch null) orelse return false;
    defer allocator.free(origin);
    const actual = (permission_store.normalizeOrigin(allocator, uri) catch null) orelse return false;
    defer allocator.free(actual);
    return std.mem.eql(u8, origin, actual);
}

/// WebKit already limits load-failed to the main frame. Match the service path too.
fn offersRetry(clean: []const u8, failing: []const u8, failure: *const glib.Error) bool {
    if (failure.f_domain == webkit.webkit_policy_error_quark() or failure.f_domain == gio.TlsError.quark() or
        failure.matches(webkit.webkit_network_error_quark(), webkit.network_cancelled) != 0 or
        failure.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.cancelled)) != 0) return false;
    if (!sameOrigin(clean, failing)) return false;
    const target = std.Uri.parse(clean) catch return false;
    const document = std.Uri.parse(failing) catch return false;
    return std.mem.eql(u8, target.path.percent_encoded, document.path.percent_encoded);
}

/// Never copy a launch URL or a cookie into the closed-tab stack.
fn snapshot(binding: ?*const coordinator.Target, uri: [:0]const u8, scope: ?[:0]const u8) ?*glib.Variant {
    const target = binding orelse return (Load{ .uri = uri.ptr }).pack();
    if (!sameOrigin(target.uri, uri)) return (Load{ .uri = uri.ptr }).pack();
    const route = url.route(allocator, uri) catch return null;
    defer allocator.free(route);
    return (Load{
        .uri = route.ptr,
        .source = @backingInt(target.source),
        .generation = target.generation,
        .binding = target.binding,
        .listener = target.listener,
        .revoked = @intFromBool(target.revoked),
        .clean = target.uri.ptr,
        .scope = if (target.revoked) "" else switch (target.source) {
            .manual, .attached => "",
            .user, .builtin => if (currentGeneration(target)) scope orelse "" else "",
        },
    }).pack();
}

/// WebKit filters cookies by URI, but cookie domains do not distinguish ports.
fn sessionPair(clean: [:0]const u8, list: ?*glib.List) !?[]u8 {
    var node = list orelse return null;
    const parsed = try url.parse(allocator, clean);
    defer url.deinit(allocator, parsed);
    const name = try auth.cookieName(allocator, parsed.authority);
    defer allocator.free(name);
    const uri = glib.Uri.parse(clean, .{ .encoded_path = true }, null) orelse return error.InvalidUrl;
    defer uri.unref();
    while (true) : (node = node.f_next orelse break) {
        const cookie: *webkit.Cookie = @ptrCast(node.f_data.?);
        if (!std.mem.eql(u8, name, std.mem.span(webkit.soup_cookie_get_name(cookie)))) continue;
        if (!cookie.appliesTo(uri)) continue;
        const value = std.mem.span(webkit.soup_cookie_get_value(cookie));
        if (value.len == 0 or std.mem.indexOfAny(u8, value, ";\r\n") != null) continue;
        return try std.fmt.allocPrint(allocator, "{s}={s}", .{ name, value });
    }
    return null;
}

/// Wrapper around `WebKitWebView` exposing navigation actions and title updates.
pub const WebView = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Bin`).
    pub const Parent = adw.Bin;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Settings handle watched for font changes while the view is alive.
        font_store: ?settings.Store = null,
        /// Permission prompt queue and notification bridge for this view.
        permissions: ?*permissions.Controller = null,
        /// Owned identity of the service, independent of the current route.
        target: ?coordinator.Target = null,
        /// A probe cannot complete a navigation aborted before WebKit loaded the URI.
        navigated: bool = false,
        /// Status mirrored by the selected tab’s banner.
        connection: Connection = .online,
        /// Local status feed while the tab is attached.
        subscription: ?*watch.Subscription = null,
        /// Invalidates old attempts when a page moves or changes identity.
        serial: u64 = 0,
        /// Protects the security page if WebKit also emits load-failed.
        tls_failure: bool = false,
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,
        /// The `view` action group, borrowed from the widget that holds it.
        action_group: ?*gio.ActionGroup = null,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-web-view` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-web-view", &init, &.{});

    /// GObject class struct generated for `WebView`.
    pub const Class = C.Class(classInit);

    /// Each request belongs to a ref-held tab and one generation of its binding.
    const Pending = struct {
        /// Tab held by the job or cookie operation.
        view: *Self,
        /// Request number captured before dispatch.
        serial: u64,
        /// A second timeout offers a different connection.
        recheck: bool = false,
        /// Navigation and permission metadata awaiting a successful cookie write.
        load: ?*glib.Variant = null,

        /// Reject completions after close, transfer, rebinding or another retry.
        fn current(self: Pending) ?*Self {
            const state = private(self.view);
            if (state.disposed or state.serial != self.serial or state.target == null or gtk.Widget.getRoot(self.view.widget()) == null) return null;
            return self.view;
        }
    };

    /// Custom GObject signals emitted by `WebView`.
    pub const signals = struct {
        /// A sanitized snapshot for the window's duplicate or restore action.
        pub const snapshot_ready = gobject.ext.defineSignal("snapshot-ready", Self, &.{ *glib.Variant, c_int }, void);
        /// Requests the connection chooser when reconnect cannot use the old service.
        pub const authentication_required = gobject.ext.defineSignal("authentication-required", Self, &.{}, void);
        /// Emitted whenever the loaded page's `title` property changes.
        pub const title_changed = struct {
            /// GObject signal name.
            pub const name = "title-changed";
            /// Typed connection helper generated by `gobject.ext.defineSignal`.
            pub const connect = impl.connect;
            /// Signal descriptor registered in `classInit`.
            const impl = gobject.ext.defineSignal(name, Self, &.{[*:0]const u8}, void);
        };
    };

    /// GObject properties exposed by `WebView` for Blueprint bindings.
    pub const properties = struct {
        /// Rounded for display; the engine keeps the full zoom factor.
        pub const @"zoom-percent" = gobject.ext.defineProperty("zoom-percent", Self, c_uint, .{
            .minimum = 0,
            .maximum = 500,
            .default = 100,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .getter = &getZoomPercent }),
        });
        /// Connection state for the window to mirror in the banner.
        pub const connection = gobject.ext.defineProperty("connection", Self, c_uint, .{
            .minimum = 0,
            .maximum = @backingInt(Connection.remote),
            .default = 0,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .getter = &getConnection }),
        });
    };

    /// Registers the title signal and dispose hook.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        signals.title_changed.impl.register(.{});
        signals.snapshot_ready.register(.{});
        signals.authentication_required.register(.{});
        gobject.ext.registerProperties(class, &.{
            properties.@"zoom-percent",
            properties.connection,
        });
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Initializes the WebKit view and view-scoped actions.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        private(self).* = .{};
        gtk.Widget.setHexpand(self.widget(), 1);
        gtk.Widget.setVexpand(self.widget(), 1);
        self.setup() catch |err| {
            std.debug.print("Cannot initialize web view: {s}\n", .{@errorName(err)});
        };
    }

    /// Creates a WebKit view for a tab.
    pub fn new() *Self {
        return C.newInstance();
    }

    /// Creates the WebKit view and its view-scoped actions.
    fn setup(self: *Self) !void {
        configureWebContext();
        const object = gobject.Object.new(
            webkit.webkit_web_view_get_type(),
            "network-session",
            try sharedSession(),
            @as(?[*:0]const u8, null),
        );

        const web_widget: *gtk.Widget = @ptrCast(@alignCast(object));
        const data = private(self);
        gtk.Widget.setHexpand(web_widget, 1);
        gtk.Widget.setVexpand(web_widget, 1);
        const web_view: *webkit.WebView = @ptrCast(@alignCast(object));
        if (glib.getenv("DSH_TEST_MOCK_MEDIA")) |value| {
            if (std.mem.eql(u8, std.mem.span(value), "1")) {
                webkit.webkit_settings_set_enable_mock_capture_devices(
                    webkit.webkit_web_view_get_settings(web_view),
                    1,
                );
            }
        }
        // Make the webview tranparent so as to let the window's theme show through until the page paints its own background.
        webkit.webkit_web_view_set_background_color(web_view, &.{ .f_red = 0, .f_green = 0, .f_blue = 0, .f_alpha = 0 });
        // The Harness paints `body` white until its theme tokens arrive; take the canvas over
        // for its documents only, so ordinary pages keep their own background.
        const sheet = webkit.webkit_user_style_sheet_new(
            "html[data-ds-theme-source] body { background-color: var(--dsw-alias-bg-base, transparent) !important; }",
            webkit.inject_top_frame,
            webkit.user_style_level_user,
            null,
            null,
        );
        webkit.webkit_user_content_manager_add_style_sheet(webkit.webkit_web_view_get_user_content_manager(web_view), sheet);
        webkit.webkit_user_style_sheet_unref(sheet);
        adw.Bin.setChild(gobject.ext.as(adw.Bin, self), web_widget);
        self.watchFonts();
        data.permissions = permissions.Controller.create(self.widget()) catch null;

        _ = gobject.signalConnectObject(@ptrCast(object), "load-changed", @ptrCast(&onLoadChanged), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "load-failed", @ptrCast(&onLoadFailed), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "load-failed-with-tls-errors", @ptrCast(&onTlsFailure), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "create", @ptrCast(&onCreate), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "context-menu", @ptrCast(&onContextMenu), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "permission-request", @ptrCast(&onPermissionRequest), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "query-permission-state", @ptrCast(&onQueryPermissionState), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "show-notification", @ptrCast(&onShowNotification), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "notify::title", @ptrCast(&onTitle), C.as(self, gobject.Object), .{});
        _ = gobject.signalConnectObject(@ptrCast(object), "notify::zoom-level", @ptrCast(&onZoomLevel), C.as(self, gobject.Object), .{});

        const scroll = gtk.EventControllerScroll.new(.{ .vertical = true, .discrete = true });
        const controller = gobject.ext.as(gtk.EventController, scroll);
        gtk.EventController.setPropagationPhase(controller, .capture);
        _ = gtk.EventControllerScroll.signals.scroll.connect(scroll, *Self, &onScroll, self, .{});
        gtk.Widget.addController(self.widget(), controller);
        self.registerActions();
    }

    /// Applies the stored fonts and follows later changes to them.
    fn watchFonts(self: *Self) void {
        var store = settings.Store.open() catch return;
        if (!store.fonts_available) {
            store.deinit();
            return;
        }
        const data = private(self);
        data.font_store = store;
        inline for (.{ settings.custom_fonts, settings.serif_font, settings.sans_font, settings.mono_font }) |key| {
            _ = gobject.signalConnectObject(@ptrCast(store.settings), "changed::" ++ key, @ptrCast(&onFontsChanged), C.as(self, gobject.Object), .{});
        }
        const child = self.childView() orelse return;
        web_fonts.apply(child, store.settings);
    }

    /// Returns the WebKit child currently owned by this bin.
    fn childView(self: *Self) ?*webkit.WebView {
        const child = adw.Bin.getChild(C.as(self, adw.Bin)) orelse return null;
        return @ptrCast(@alignCast(child));
    }

    /// Reapplies the fonts when one of their keys changes.
    fn onFontsChanged(store: *gio.Settings, _: [*:0]const u8, self: *Self) callconv(.c) void {
        if (self.childView()) |child| web_fonts.apply(child, store);
    }

    /// Registers the `view.*` action group on this widget.
    fn registerActions(self: *Self) void {
        const group = gio.SimpleActionGroup.new();
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "reload",
            .callback = &onReload(webkit.webkit_web_view_reload),
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "reload-bypass-cache",
            .callback = &onReload(webkit.webkit_web_view_reload_bypass_cache),
        });
        inline for (.{ .{ "zoom-in", .in }, .{ "zoom-out", .out }, .{ "zoom-reset", .reset } }) |entry| {
            actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
                .name = entry[0],
                .callback = &onZoom(entry[1]),
            });
        }
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "load",
            .callback = &onLoad,
            .parameter_type = Load.format,
        });
        const map = gobject.ext.as(gio.ActionMap, group);
        actions.add(Self, self, map, .{ .name = "snapshot", .callback = &onSnapshot, .parameter_type = "b" });
        actions.add(Self, self, map, .{ .name = "reconnect", .callback = &onReconnect });
        actions.add(Self, self, map, .{ .name = "select", .callback = &onSelect });
        actions.add(Self, self, map, .{ .name = "attach", .callback = &onAttach });
        actions.add(Self, self, map, .{ .name = "detach", .callback = &onDetach });
        inline for (@typeInfo(menu.Action).@"enum".field_names) |name| {
            const entry = @field(menu.Action, name);
            actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
                .name = entry.name(),
                .callback = &onEditing(entry),
            });
        }
        gtk.Widget.insertActionGroup(self.widget(), "view", gobject.ext.as(gio.ActionGroup, group));
        // The widget keeps the group alive, so the borrowed pointer lasts as long as the view.
        private(self).action_group = gobject.ext.as(gio.ActionGroup, group);
        gobject.Object.unref(@ptrCast(@alignCast(group)));
    }

    /// Joins a base directory and relative path, creating missing parents.
    fn ensureSubdir(base: [*:0]const u8, sub: []const u8) ![:0]u8 {
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ std.mem.span(base), sub }, 0);
        errdefer allocator.free(path);
        if (glib.mkdirWithParents(path, 0o700) != 0) return error.DirectoryCreateFailed;
        return path;
    }

    /// One session for the whole process, so a tab opened from another tab
    /// reuses its cookies instead of handshaking again. Never released: the
    /// app owns it for its lifetime, like the tray flag in `src/tray.zig`.
    /// Process-wide WebKit network session reused across views.
    var shared_session: ?*webkit.NetworkSession = null;
    /// Guards one-time configuration of the default WebKit context.
    var context_configured: bool = false;

    /// Configures the default `WebKitWebContext` once before spawning a web process.
    fn configureWebContext() void {
        if (context_configured) return;
        context_configured = true;
        const context = webkit.webkit_web_context_get_default();
        // Spell checking needs an enchant backend Linux does not guarantee, and
        // every backend WebKit cannot load is a warning the first time a menu opens.
        webkit.webkit_web_context_set_spell_checking_enabled(context, 0);
        _ = gobject.signalConnectData(
            @ptrCast(@alignCast(context)),
            "initialize-notification-permissions",
            @ptrCast(&onInitializeNotificationPermissions),
            null,
            null,
            .{},
        );

        // WebKit's Bubblewrap sandbox hides `$XDG_RUNTIME_DIR/pipewire-0`, so
        // GStreamer's `pipewiredeviceprovider` fails on audio initialization and
        // cannot fall back if WebKit's 10ms Camera portal query times out.
        const runtime_dir = if (glib.getenv("PIPEWIRE_RUNTIME_DIR")) |dir|
            std.mem.span(dir)
        else
            std.mem.span(glib.getUserRuntimeDir());
        if (runtime_dir.len > 0) {
            if (std.fmt.allocPrintSentinel(allocator, "{s}/pipewire-0", .{runtime_dir}, 0)) |pw_socket| {
                defer allocator.free(pw_socket);
                if (glib.fileTest(pw_socket, .{ .exists = true }) != 0) {
                    webkit.webkit_web_context_add_path_to_sandbox(context, pw_socket, 1);
                }
            } else |_| {}
        }
        const system_pw = "/run/pipewire/pipewire-0";
        if (glib.fileTest(system_pw, .{ .exists = true }) != 0) {
            webkit.webkit_web_context_add_path_to_sandbox(context, system_pw, 1);
        }
    }

    /// Seeds saved notification decisions whenever WebKit launches a web process.
    fn onInitializeNotificationPermissions(context: *webkit.Context, _: ?*anyopaque) callconv(.c) void {
        permissions.initializeNotificationPermissions(context);
    }

    /// Returns the process-wide session, creating it and its cookie store once.
    fn sharedSession() !*webkit.NetworkSession {
        if (shared_session) |existing| return existing;
        const data_dir = try ensureSubdir(glib.getUserDataDir(), "dsh-adw/data");
        defer allocator.free(data_dir);
        const cache_dir = try ensureSubdir(glib.getUserCacheDir(), "dsh-adw");
        defer allocator.free(cache_dir);
        const cookies = try std.fmt.allocPrintSentinel(allocator, "{s}/cookies.sqlite", .{data_dir}, 0);

        const created = webkit.webkit_network_session_new(data_dir, cache_dir);
        const manager = webkit.webkit_network_session_get_cookie_manager(created);
        webkit.webkit_cookie_manager_set_persistent_storage(manager, cookies, webkit.persistent_storage_sqlite);
        webkit.webkit_cookie_manager_set_accept_policy(manager, webkit.policy_accept_always);
        allocator.free(cookies);
        shared_session = created;
        return created;
    }

    /// Builds a reload action that delegates to `reload`.
    fn onReload(comptime reload: fn (*webkit.WebView) callconv(.c) void) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Reloads the underlying view.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(data.?));
                if (self.childView()) |child| reload(child);
            }
        }.activate;
    }

    /// Builds an action that runs a menu row on the focused editor.
    fn onEditing(comptime action: menu.Action) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Runs the editing action.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(data.?));
                if (self.childView()) |child| context_menu.run(child, action);
            }
        }.activate;
    }

    /// Builds a zoom action that applies `command` once.
    fn onZoom(comptime command: zoom.Command) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Steps the page zoom by one preset.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(data.?));
                self.stepZoom(command, 1);
            }
        }.activate;
    }

    /// Zooms with Ctrl plus the wheel, one preset per notch.
    fn onScroll(scroll: *gtk.EventControllerScroll, _: f64, dy: f64, self: *Self) callconv(.c) c_int {
        const controller = gobject.ext.as(gtk.EventController, scroll);
        if (dy == 0 or !gtk.EventController.getCurrentEventState(controller).control_mask) return 0;
        self.stepZoom(if (dy < 0) .in else .out, @abs(dy));
        return 1;
    }

    /// Moves the page zoom by `notches` presets in the requested direction.
    fn stepZoom(self: *Self, command: zoom.Command, notches: f64) void {
        const child = self.childView() orelse return;
        const current = webkit.webkit_web_view_get_zoom_level(child);
        var factor = current;
        var remaining = notches;
        while (remaining > 0) : (remaining -= 1) {
            const next = zoom.next(factor, command);
            if (next == factor) break;
            factor = next;
        }
        if (factor != current) webkit.webkit_web_view_set_zoom_level(child, factor);
    }

    /// Returns the current zoom factor as a whole percentage.
    fn getZoomPercent(self: *Self) c_uint {
        const child = self.childView() orelse return 100;
        return @intFromFloat(@round(webkit.webkit_web_view_get_zoom_level(child) * 100));
    }

    /// Returns the URI of the document currently shown, if any.
    fn getCurrentUri(self: *Self) ?[:0]const u8 {
        const child = self.childView() orelse return null;
        const uri = webkit.webkit_web_view_get_uri(child) orelse return null;
        return std.mem.span(uri);
    }

    /// Returns the bound `dsh-home` scope encoded as `origin\nkey\nlabel`, if any.
    fn getPermissionScope(self: *Self) ?[:0]const u8 {
        const controller = private(self).permissions orelse return null;
        return controller.serializedScope();
    }

    /// Republishes the engine's zoom level as the `zoom-percent` property.
    fn onZoomLevel(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        C.as(self, gobject.Object).notify("zoom-percent");
    }

    /// Reports the visible banner without passing widgets across the tab boundary.
    fn getConnection(self: *Self) c_uint {
        return @backingInt(private(self).connection);
    }

    /// A new binding must update the share target even if the banner stays hidden.
    fn setConnection(self: *Self, state: Connection) void {
        const data = private(self);
        if (data.permissions) |controller| state.revokeScope(controller);
        data.connection = state;
        C.as(self, gobject.Object).notify("connection");
    }

    /// The active window selects its own share target, including ordinary tabs.
    fn onSelect(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const state = private(self);
        watch.select(if (state.target) |*target| target else null, state.connection == .online);
    }

    /// Copies the route and target. Only a live owned generation can restore its scope.
    fn onSnapshot(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const target = if (private(self).target) |*value| value else null;
        const uri = self.getCurrentUri() orelse if (target) |value| value.uri else return;
        const payload = snapshot(target, uri, self.getPermissionScope()) orelse return;
        signals.snapshot_ready.emit(self, null, .{ payload, parameter.?.getBoolean() }, null);
    }

    /// Ends work for the old page even when a job holds a reference over a drag.
    fn detach(self: *Self) void {
        const state = private(self);
        state.serial +%= 1;
        if (state.subscription) |sub| watch.unsubscribe(sub);
        state.subscription = null;
        if (state.connection.busy()) state.connection = .failed;
    }

    /// Keeps the binding across a transfer, but stops listening until reattached.
    fn onDetach(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.detach();
    }

    /// Resumes monitoring after transfer into a different window.
    fn onAttach(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.subscribe();
        const state = private(self);
        if (state.subscription) |sub| {
            if (state.connection == .offline or state.connection == .retry_failed or state.connection == .challenge) sub.state = .offline;
        }
    }

    /// All bound tabs receive revocations. The monitor polls only local services.
    fn subscribe(self: *Self) void {
        const state = private(self);
        const target = if (state.target) |*value| value else return;
        if (state.subscription == null) {
            state.subscription = watch.subscribe(target, self, &onState);
        }
    }

    /// Releases a target and the permissions tied to its previous identity.
    fn unbind(self: *Self) void {
        self.detach();
        const state = private(self);
        if (state.target) |target| target.deinit();
        state.target = null;
        if (state.permissions) |controller| controller.setScope("", "", "");
    }

    /// Only an explicit built-in runtime switch can refresh other windows.
    fn onState(context: *anyopaque, status: watch.State, replacement: ?*const coordinator.Link) void {
        const self: *Self = @ptrCast(@alignCast(context));
        const state = private(self);
        const target = state.target orelse return;
        if (status == .updated and target.source == .builtin) return self.loadVerified(replacement.?.*);
        if (status == .online and !state.navigated) return;
        if (status == .revoked) {
            state.target.?.revoked = true;
            if (state.permissions) |controller| controller.setScope("", "", "");
            if (state.connection == .authorizing) {
                state.serial +%= 1;
                self.setConnection(.failed);
            }
            return;
        }
        const observed = observedConnection(state.connection, status);
        const next: Connection = if (observed == .auth and target.source == .manual and state.connection != .auth) .challenge else observed;
        if (state.connection == next) return;
        if (state.connection.busy()) state.serial +%= 1;
        self.setConnection(next);
    }

    /// An anonymous challenge says nothing about a manual tab’s WebKit session.
    fn onReconnect(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const state = private(self);
        switch (state.connection) {
            .connecting, .authorizing, .online => return,
            .auth, .still_unresponsive, .changed => {},
            else => return self.reconnect(),
        }
        signals.authentication_required.emit(self, null, .{}, null);
    }

    /// Starts exactly one attempt for this tab's current service.
    fn reconnect(self: *Self) void {
        const state = private(self);
        const target = state.target orelse return;
        const pending = allocator.create(Pending) catch return self.setConnection(.failed);
        state.serial +%= 1;
        pending.* = .{ .view = self, .serial = state.serial, .recheck = state.connection == .unresponsive };
        self.setConnection(.connecting);
        if (target.source != .manual) return startRetry(pending, null);
        const session = webkit.webkit_web_view_get_network_session(self.childView().?);
        _ = C.as(self, gobject.Object).ref();
        webkit.webkit_cookie_manager_get_cookies(webkit.webkit_network_session_get_cookie_manager(session), target.uri, null, &onCookies, pending);
    }

    /// Finish even if the tab moved or closed before WebKit returned the list.
    fn onCookies(manager: ?*anyopaque, result: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(data.?));
        const view = pending.view;
        defer C.as(view, gobject.Object).unref();
        var failure: ?*glib.Error = null;
        const list = webkit.webkit_cookie_manager_get_cookies_finish(@ptrCast(manager.?), result, &failure);
        defer if (list) |items| glib.List.freeFull(items, @ptrCast(&webkit.soup_cookie_free));
        if (failure) |err| {
            err.free();
            if (pending.current()) |self| self.setConnection(.failed);
            return allocator.destroy(pending);
        }
        startRetry(pending, list);
    }

    /// Copy only this service's session before returning control to WebKit.
    fn startRetry(pending: *Pending, list: ?*glib.List) void {
        const self = pending.current() orelse return allocator.destroy(pending);
        const target = private(self).target.?;
        const request = target.clone() catch {
            allocator.destroy(pending);
            return self.setConnection(.failed);
        };
        const session = sessionPair(target.uri, list) catch {
            request.deinit();
            allocator.destroy(pending);
            return self.setConnection(.failed);
        };
        job.start(self.widget(), pending, .{ .reconnect = .{ .target = request, .session = session } }, &onOutcome, null);
    }

    /// Copy the authenticated link into the action before the launch job releases it.
    fn loadVerified(self: *Self, link: coordinator.Link) void {
        const payload = Load.fromLink(link) catch return self.setConnection(.failed);
        _ = gtk.Widget.activateActionVariant(self.widget(), "view.load", payload);
    }

    /// Results belong to the original view and never create a tab.
    fn onOutcome(context: ?*anyopaque, outcome: *const job.Outcome) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(context.?));
        defer allocator.destroy(pending);
        const self = pending.current() orelse return;
        switch (outcome.*) {
            .link => |link| self.loadVerified(link),
            .failed => |failure| switch (failure) {
                error.AuthenticationRequired, error.NoCookie => {
                    self.setConnection(.auth);
                    signals.authentication_required.emit(self, null, .{}, null);
                },
                error.NotDshWeb => self.setConnection(.changed),
                error.Offline, error.Refused => self.setConnection(if (pending.recheck) .still_unresponsive else .retry_failed),
                else => self.setConnection(.failed),
            },
        }
    }

    /// Replaces the old binding before dispatching navigation or cookie insertion.
    fn onLoad(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const child = self.childView() orelse return;
        const state = private(self);
        const load = Load.unpack(parameter.?);
        self.unbind();
        if (load.clean[0] == 0) {
            self.setConnection(.online);
            return webkit.webkit_web_view_load_uri(child, load.uri);
        }
        state.target = coordinator.Target.init(@fromBackingInt(@intCast(load.source)), load.generation, std.mem.span(load.clean)) catch return self.setConnection(.failed);
        state.navigated = false;
        state.target.?.listener = load.listener;
        state.target.?.binding = load.binding;
        state.target.?.revoked = load.revoked != 0 or load.listener.replaced();
        self.subscribe();
        if (state.target.?.revoked) return self.setConnection(.replaced);
        if (!currentGeneration(&state.target.?)) return self.setConnection(.replaced);
        if (load.set_cookie[0] != 0) {
            self.setConnection(.authorizing);
            self.installCookie(parameter.?, load) catch self.setConnection(.failed);
        } else self.navigate(std.mem.span(load.uri), std.mem.span(load.scope));
    }

    /// Binds only the permission scope supplied for the newly verified target.
    fn navigate(self: *Self, uri: [:0]const u8, scope: []const u8) void {
        const child = self.childView() orelse return;
        if (private(self).permissions) |controller| {
            var parts = std.mem.splitScalar(u8, scope, '\n');
            const origin = parts.next() orelse "";
            const key = parts.next() orelse "";
            controller.setScope(origin, key, parts.rest());
        }
        private(self).navigated = true;
        self.setConnection(.online);
        webkit.webkit_web_view_load_uri(child, uri);
    }

    /// Retain the original route until WebKit finishes installing the cookie.
    fn installCookie(self: *Self, payload: *glib.Variant, load: Load) !void {
        const cookie = try webkit.Cookie.forOrigin(load.clean, load.set_cookie);
        defer webkit.soup_cookie_free(cookie);
        const pending = try allocator.create(Pending);
        pending.* = .{ .view = self, .serial = private(self).serial, .load = payload.ref() };
        _ = C.as(self, gobject.Object).ref();
        const session = webkit.webkit_web_view_get_network_session(self.childView().?);
        webkit.webkit_cookie_manager_add_cookie(webkit.webkit_network_session_get_cookie_manager(session), cookie, null, &onCookieAdded, pending);
    }

    /// Always finish the WebKit operation, even after a close or a target change.
    fn onCookieAdded(manager: ?*anyopaque, result: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(data.?));
        defer allocator.destroy(pending);
        defer pending.load.?.unref();
        defer C.as(pending.view, gobject.Object).unref();
        const stored = webkit.webkit_cookie_manager_add_cookie_finish(@ptrCast(manager.?), result, null);
        const self = pending.current() orelse return;
        const target = &private(self).target.?;
        if (!currentGeneration(target)) return self.setConnection(.replaced);
        if (stored == 0) return self.setConnection(.failed);
        if (target.listener.replaced()) return self.setConnection(.replaced);
        const load = Load.unpack(pending.load.?);
        self.navigate(std.mem.span(load.uri), std.mem.span(load.scope));
    }

    /// A navigation that commits on another origin no longer represents this dsh.
    fn onLoadChanged(_: *webkit.WebView, event: webkit.LoadEvent, self: *Self) callconv(.c) void {
        const state = private(self);
        const target = state.target orelse return;
        if ((event == .started or event == .committed) and target.listener.replaced()) {
            if (state.permissions) |controller| controller.setScope("", "", "");
        }
        switch (event) {
            .started => {
                state.tls_failure = false;
                if (state.connection.busy()) {
                    state.serial +%= 1;
                    self.setConnection(.failed);
                }
            },
            .committed => {
                if (!sameOrigin(target.uri, self.getCurrentUri() orelse "")) {
                    self.unbind();
                    self.setConnection(.online);
                } else if (state.connection == .remote) self.setConnection(.online);
            },
            .redirected, .finished => {},
        }
    }

    /// Leave certificate errors and WebKit's security page to its default handler.
    fn onTlsFailure(_: *webkit.WebView, _: [*:0]const u8, _: *anyopaque, _: c_uint, self: *Self) callconv(.c) c_int {
        private(self).tls_failure = true;
        return 0;
    }

    /// Returning true suppresses the stock error page and preserves the old document.
    fn onLoadFailed(_: *webkit.WebView, _: webkit.LoadEvent, failing: [*:0]const u8, failure: *glib.Error, self: *Self) callconv(.c) c_int {
        const state = private(self);
        const target = state.target orelse return 0;
        if (state.tls_failure or isLocal(target.uri) or state.connection.busy()) return 0;
        if (!offersRetry(target.uri, std.mem.span(failing), failure)) return 0;
        self.setConnection(.remote);
        return 1;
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

    /// Shows the official client's menu on editable content and on a selection,
    /// and suppresses WebKit's own menu everywhere else.
    fn onContextMenu(
        view: *webkit.WebView,
        context: ?*webkit.ContextMenu,
        hit: ?*webkit.HitTestResult,
        data: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const web_menu = context orelse return 1;
        const result = hit orelse return 1;
        const group = private(self).action_group orelse return 1;
        return context_menu.populate(view, web_menu, result, group);
    }

    /// Prompts or resolves WebKit permission requests through the controller.
    fn onPermissionRequest(
        view: *webkit.WebView,
        request: ?*webkit.PermissionRequest,
        data: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const req = request orelse return 0;
        const controller = private(self).permissions orelse {
            webkit.webkit_permission_request_deny(req);
            return 1;
        };
        return controller.handlePermissionRequest(view, req);
    }

    /// Answers `navigator.permissions.query()` from the saved permission store.
    fn onQueryPermissionState(
        _: *webkit.WebView,
        query: ?*webkit.PermissionStateQuery,
        data: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const q = query orelse return 0;
        const controller = private(self).permissions orelse return 0;
        return controller.handleQueryPermissionState(q);
    }

    /// Forwards web notifications to `GNotification`.
    fn onShowNotification(
        _: *webkit.WebView,
        notification: ?*webkit.Notification,
        data: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const notif = notification orelse return 0;
        const controller = private(self).permissions orelse return 0;
        return controller.handleShowNotification(notif);
    }

    /// Emits title-changed with the current document title.
    fn onTitle(_: *webkit.WebView, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const child = self.childView() orelse return;
        const title = webkit.webkit_web_view_get_title(child) orelse return;
        signals.title_changed.impl.emit(self, null, .{title}, null);
    }

    /// Clears the child widget and chains to the parent dispose.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            const data = private(self);
            self.unbind();
            if (data.permissions) |controller| controller.dispose();
            data.permissions = null;
            if (data.font_store) |*store| store.deinit();
            data.action_group = null;
            adw.Bin.setChild(C.as(self, adw.Bin), null);
        }
        C.chainDispose(self);
    }
};

test "restoring a dsh tab keeps its target and route without replaying the launch token" {
    const target = try coordinator.Target.init(.attached, 17, "https://example.org/dsh/");
    defer target.deinit();
    const saved = snapshot(&target, "https://EXAMPLE.org:443/dsh/page?token=secret&tab=2#id", "old home") orelse return error.MissingTab;
    defer saved.unref();
    const load = Load.unpack(saved);
    try std.testing.expectEqualStrings("https://EXAMPLE.org/dsh/page?tab=2#id", std.mem.span(load.uri));
    try std.testing.expectEqualStrings("https://example.org/dsh/", std.mem.span(load.clean));
    try std.testing.expectEqualStrings("", std.mem.span(load.set_cookie));
    try std.testing.expectEqualStrings("", std.mem.span(load.scope));
    try std.testing.expectEqual(@as(u64, 17), load.generation);
    try std.testing.expectEqual(@backingInt(coordinator.Source.attached), load.source);
}

test "unrelated navigation does not inherit the dsh target or permissions" {
    const target = try coordinator.Target.init(.builtin, 12, "http://127.0.0.1:13080/");
    defer target.deinit();
    const saved = snapshot(&target, "http://127.0.0.1:13081/", "http://127.0.0.1:13080\nhome\nlabel").?;
    defer saved.unref();
    const load = Load.unpack(saved);
    try std.testing.expectEqualStrings("", std.mem.span(load.clean));
    try std.testing.expectEqualStrings("", std.mem.span(load.scope));
}

test "only a matching document network failure merits remote retry" {
    const target = "https://example.org/dsh/";
    const failure = glib.Error.newLiteral(webkit.webkit_network_error_quark(), 300, "transport");
    defer failure.free();
    try std.testing.expect(offersRetry(target, "https://example.org/dsh/?token=abc", failure));
    try std.testing.expect(!offersRetry(target, "https://example.org/other", failure));
    try std.testing.expect(!offersRetry(target, "https://example.org:444/dsh/", failure));
    const cancelled = glib.Error.newLiteral(webkit.webkit_network_error_quark(), 302, "cancelled");
    defer cancelled.free();
    try std.testing.expect(!offersRetry(target, target, cancelled));
    const policy = glib.Error.newLiteral(webkit.webkit_policy_error_quark(), 102, "interrupted");
    defer policy.free();
    try std.testing.expect(!offersRetry(target, target, policy));
    const tls = glib.Error.newLiteral(gio.TlsError.quark(), 2, "bad certificate");
    defer tls.free();
    try std.testing.expect(!offersRetry(target, target, tls));
}

test "a changed service cancels pending work but a reconnect can adopt its replacement" {
    try std.testing.expectEqual(Connection.changed, observedConnection(.authorizing, .changed));
    try std.testing.expectEqual(Connection.changed, observedConnection(.connecting, .changed));
    try std.testing.expectEqual(Connection.changed, observedConnection(.changed, .online));
    try std.testing.expectEqual(Connection.offline, observedConnection(.authorizing, .exited));
    try std.testing.expectEqual(Connection.replaced, observedConnection(.authorizing, .replaced));
    try std.testing.expectEqual(Connection.connecting, observedConnection(.connecting, .replaced));
    try std.testing.expectEqual(Connection.auth, observedConnection(.auth, .online));
    try std.testing.expectEqual(Connection.online, observedConnection(.offline, .online));
    try std.testing.expectEqual(Connection.online, observedConnection(.retry_failed, .online));
    try std.testing.expectEqual(Connection.failed, observedConnection(.failed, .online));
}

test "external offline revokes home even during authorization and recovery cannot reinstate it" {
    var controller: permissions.Controller = .{};
    defer controller.setScope("", "", "");
    controller.setScope("http://localhost:3080", "dsh-home:/old", "old");
    try std.testing.expect(controller.scope_key != null);
    const offline = observedConnection(.authorizing, .offline);
    offline.revokeScope(&controller);
    try std.testing.expect(controller.scope_key == null and controller.serializedScope() == null);
    observedConnection(offline, .online).revokeScope(&controller);
    try std.testing.expect(controller.scope_key == null);
}

test "a revoked binding without a listener stays revoked across a tab transfer and restore" {
    var target = try coordinator.Target.init(.attached, 71, "http://localhost:3080/");
    defer target.deinit();
    target.revoked = true;
    const moved = try target.clone();
    defer moved.deinit();
    const saved = snapshot(&moved, moved.uri, null).?;
    defer saved.unref();
    try std.testing.expect(Load.unpack(saved).revoked != 0);
}

test "manual and retired owned snapshots never carry home permissions" {
    for ([_]coordinator.Source{ .manual, .user, .builtin }) |source| {
        const target = try coordinator.Target.init(source, 71, "http://localhost:3080/");
        defer target.deinit();
        const saved = snapshot(&target, target.uri, "old home").?;
        defer saved.unref();
        try std.testing.expectEqualStrings("", std.mem.span(Load.unpack(saved).scope));
    }
}

test "Cookie.forOrigin retains path and lifetime and enforces HTTPS even without server Secure" {
    const target = "https://example.org/dsh/";
    const cookie = try webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Path=/dsh/; Max-Age=60");
    defer webkit.soup_cookie_free(cookie);
    const remaining = webkit.soup_cookie_get_expires(cookie).?.toUnix() - @divTrunc(glib.getRealTime(), 1_000_000);
    try std.testing.expect(remaining > 0 and remaining <= 60);
    for ([_][*:0]const u8{ "http://example.org/dsh/", "https://example.org/" }) |other| {
        const uri = glib.Uri.parse(other, .{}, null).?;
        defer uri.unref();
        try std.testing.expectEqual(0, webkit.soup_cookie_applies_to_uri(cookie, uri));
    }
    try std.testing.expectEqual(0, webkit.soup_cookie_domain_matches(cookie, "sub.example.org"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Domain=other.org"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Path=/other"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Max-Age=0"));
}

test "sessionPair selects the exact authority and path and keeps a session cookie transient" {
    const name = try auth.cookieName(allocator, "https://example.org");
    defer allocator.free(name);
    const header = try std.fmt.allocPrintSentinel(allocator, "{s}=valid; Path=/dsh/", .{name}, 0);
    defer allocator.free(header);
    const cookie = try webkit.Cookie.forOrigin("https://example.org/dsh/", header);
    defer webkit.soup_cookie_free(cookie);
    try std.testing.expect(webkit.soup_cookie_get_expires(cookie) == null);
    var list: glib.List = .{ .f_data = cookie, .f_next = null, .f_prev = null };
    const pair = (try sessionPair("https://EXAMPLE.org:443/dsh/", &list)).?;
    defer allocator.free(pair);
    try std.testing.expectEqualStrings(header[0 .. name.len + "=valid".len], pair);
    try std.testing.expect(try sessionPair("https://example.org:444/dsh/", &list) == null);
    try std.testing.expect(try sessionPair("https://example.org/other", &list) == null);
}
