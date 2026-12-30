const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const coordinator = @import("../../session/coordinator.zig");
const job = @import("../../session/job.zig");
const watch = @import("../../session/watch.zig");
const actions = @import("../../shared/actions.zig");
const template = @import("../../host/template.zig");
const webkit = @import("webkit_abi");
const ManualCompat = @import("matrix_compat.zig").ManualCompat;
const recovery = @import("recovery.zig");
const compat_probe = @import("compat_probe.zig");
const connection = @import("connection.zig");
const context_menu = @import("../context_menu.zig");
const menu = @import("../menu.zig");
const zoom = @import("../zoom.zig");
const settings = @import("../../shared/settings.zig");
const web_fonts = @import("../web_fonts.zig");
const permissions = @import("../permissions.zig");
const shortcut_bridge = @import("../shortcut_bridge.zig");
const allocator = std.heap.page_allocator;

const Load = @import("../../session/load.zig").Load;
const BoundScope = @import("../../shared/permission_store.zig").BoundScope;
const Connection = connection.Connection;
const observedConnection = connection.observedConnection;
const isLocal = connection.isLocal;
const currentGeneration = connection.currentGeneration;
const sameOrigin = connection.sameOrigin;
const offersRetry = connection.offersRetry;
const snapshot = connection.snapshot;
const sessionPair = connection.sessionPair;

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
        /// Bridge connecting the page's desktop shortcuts to GSettings.
        shortcuts: ?*shortcut_bridge.Bridge = null,
        /// Owned identity of the service, independent of the current route.
        target: ?coordinator.Target = null,
        /// Manual compatibility warnings follow this page between windows.
        compat: ManualCompat = .{},
        /// Process health is independent of the service connection.
        recovery: recovery.State = .{},
        /// A probe cannot complete a navigation aborted before WebKit loaded the URI.
        navigated: bool = false,
        /// Status mirrored by the selected tab’s banner.
        connection: Connection = .online,
        /// Whether the user hid the banner for the current connection state.
        banner_dismissed: bool = false,
        /// True while a silent recovery check is in flight for this tab.
        reverifying: bool = false,
        /// Previously verified `DSH_HOME` path kept only to validate rebinding.
        bound_home: ?[:0]u8 = null,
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
    /// Page-scoped compatibility callbacks.
    const Compat = compat_probe.Probe(Self, private);

    /// Page-scoped WebKit process recovery.
    const Recovery = recovery.Recovery(Self, private, childView);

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
        /// Binding snapshot captured before a background recovery check started.
        binding_limit: u64 = 0,
        /// Revocation state captured before a background recovery check started.
        was_revoked: bool = false,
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
        /// Emitted when the bound target appears, changes, or is cleared.
        pub const source_changed = gobject.ext.defineSignal("source-changed", Self, &.{}, void);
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
        /// Manual compatibility warning for the current navigation.
        pub const @"compat-title" = Compat.title;
        /// Web process failure for the selected page's recovery banner.
        pub const recovery = Recovery.property;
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
        /// Whether the banner is hidden for the current non-online state.
        pub const @"banner-dismissed" = gobject.ext.defineProperty("banner-dismissed", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .getter = &getBannerDismissed }),
        });
        /// How the current target was established; 0 before a target is loaded.
        pub const source = gobject.ext.defineProperty("source", Self, c_uint, .{
            .minimum = 0,
            .maximum = @backingInt(coordinator.Source.builtin),
            .default = 0,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .getter = &getSource }),
        });
        /// Token-free service URI of the current target, if any.
        pub const @"target-uri" = gobject.ext.defineProperty("target-uri", Self, ?[:0]const u8, .{
            .default = null,
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getTargetUri }),
        });
    };

    /// Registers the title signal and dispose hook.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        signals.title_changed.impl.register(.{});
        signals.source_changed.register(.{});
        signals.snapshot_ready.register(.{});
        signals.authentication_required.register(.{});
        gobject.ext.registerProperties(class, &.{
            properties.@"compat-title",
            properties.recovery,
            properties.@"zoom-percent",
            properties.connection,
            properties.@"banner-dismissed",
            properties.source,
            properties.@"target-uri",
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
        if (allocator.create(shortcut_bridge.Bridge)) |bridge| {
            bridge.init(web_view, self, &isTrustedTarget);
            data.shortcuts = bridge;
        } else |_| {}

        Recovery.connect(self, object);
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

    /// Allows the shortcut bridge only on documents on the bound dsh origin.
    fn isTrustedTarget(context: *anyopaque) bool {
        const self: *Self = @ptrCast(@alignCast(context));
        const target = private(self).target orelse return false;
        return sameOrigin(target.uri, self.getCurrentUri() orelse "");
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
        const map = gobject.ext.as(gio.ActionMap, group);
        actions.add(Self, self, map, .{ .name = "reload", .callback = &onReload(webkit.webkit_web_view_reload) });
        actions.add(Self, self, map, .{ .name = "reload-bypass-cache", .callback = &onReload(webkit.webkit_web_view_reload_bypass_cache) });
        inline for (.{ .{ "zoom-in", .in }, .{ "zoom-out", .out }, .{ "zoom-reset", .reset } }) |entry| {
            actions.add(Self, self, map, .{ .name = entry[0], .callback = &onZoom(entry[1]) });
        }
        actions.add(Self, self, map, .{ .name = "load", .callback = &onLoad, .parameter_type = Load.format });
        actions.add(Self, self, map, .{ .name = "snapshot", .callback = &onSnapshot, .parameter_type = "b" });
        actions.add(Self, self, map, .{ .name = "reconnect", .callback = &onReconnect });
        actions.add(Self, self, map, Compat.dismiss);
        actions.add(Self, self, map, Recovery.dismiss);
        actions.add(Self, self, map, .{ .name = "dismiss-banner", .callback = &onDismissBanner });
        actions.add(Self, self, map, .{ .name = "select", .callback = &onSelect });
        actions.add(Self, self, map, .{ .name = "attach", .callback = &onAttach });
        actions.add(Self, self, map, .{ .name = "detach", .callback = &onDetach });
        inline for (@typeInfo(menu.Action).@"enum".field_names) |name| {
            const entry = @field(menu.Action, name);
            actions.add(Self, self, map, .{ .name = entry.name(), .callback = &onEditing(entry) });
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
    /// app owns it for its lifetime, like the tray flag in `src/session/tray.zig`.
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
                Recovery.reset(self);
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

    /// Returns the encoded `dsh-home` binding for a tab snapshot, if any.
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

    /// Reports whether the user dismissed the banner for the current state.
    fn getBannerDismissed(self: *Self) bool {
        return private(self).banner_dismissed;
    }

    /// Hides the banner UI without changing connection state, permissions, or sharing.
    fn onDismissBanner(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const state = private(self);
        if (state.connection == .online or state.banner_dismissed) return;
        state.banner_dismissed = true;
        C.as(self, gobject.Object).notify("banner-dismissed");
    }

    /// Clears the banner dismissal flag and notifies listeners when it was set.
    fn clearDismissed(self: *Self) void {
        const data = private(self);
        if (!data.banner_dismissed) return;
        data.banner_dismissed = false;
        C.as(self, gobject.Object).notify("banner-dismissed");
    }

    /// A new binding must update the share target even if the banner stays hidden.
    fn setConnection(self: *Self, state: Connection) void {
        const data = private(self);
        const state_changed = data.connection != state;
        if (data.permissions) |controller| state.revokeScope(controller);
        data.connection = state;
        if (state_changed) self.clearDismissed();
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

    /// Returns the current target's connection provenance as a GObject value.
    fn getSource(self: *Self) c_uint {
        return if (private(self).target) |target| @backingInt(target.source) else 0;
    }

    /// Returns the token-free service URI of the current target, if any.
    fn getTargetUri(self: *Self) ?[:0]const u8 {
        return if (private(self).target) |target| target.uri else null;
    }

    /// Ends work for the old page even when a job holds a reference over a drag.
    fn detach(self: *Self) void {
        const state = private(self);
        state.serial +%= 1;
        state.reverifying = false;
        if (state.subscription) |sub| watch.unsubscribe(sub);
        state.subscription = null;
        if (state.connection.busy()) {
            state.connection = .failed;
            state.banner_dismissed = false;
        }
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
            if (state.connection == .offline or state.connection == .retry_failed or state.connection == .challenge) {
                watch.seedOffline(sub);
            }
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
        if (state.target) |target| {
            watch.releaseOrigin(target.uri);
            target.deinit();
        }
        state.target = null;
        Compat.reset(self);
        Recovery.reset(self);
        signals.source_changed.emit(self, null, .{}, null);
        if (state.bound_home) |home| allocator.free(home);
        state.bound_home = null;
        if (state.permissions) |controller| controller.setScope("", "", "");
    }

    /// Only an explicit built-in runtime switch can refresh other windows.
    fn onState(context: *anyopaque, status: watch.State, replacement: ?*const coordinator.Link) void {
        const self: *Self = @ptrCast(@alignCast(context));
        const state = private(self);
        const target = state.target orelse return;
        if (status == .updated and target.source == .builtin) return self.loadVerified(replacement.?.*);
        if (status == .verify) {
            if (!state.navigated or state.connection.busy() or state.reverifying) return;
            return self.startReverify();
        }
        if (status == .online and !state.navigated) return;
        if (status == .revoked) {
            state.target.?.revoked = true;
            if (state.reverifying) {
                state.serial +%= 1;
                state.reverifying = false;
            }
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
        if (state.connection.busy() or state.reverifying) {
            state.serial +%= 1;
            state.reverifying = false;
        }
        self.setConnection(next);
    }

    /// Starts one silent recovery check using this tab's WebKit session cookie.
    fn startReverify(self: *Self) void {
        const state = private(self);
        const target = state.target orelse return;
        const child = self.childView() orelse return;
        const pending = allocator.create(Pending) catch return;
        pending.* = .{
            .view = self,
            .serial = state.serial,
            .binding_limit = watch.bindingLimit(),
            .was_revoked = target.revoked,
        };
        state.reverifying = true;
        const session = webkit.webkit_web_view_get_network_session(child);
        _ = C.as(self, gobject.Object).ref();
        webkit.webkit_cookie_manager_get_cookies(webkit.webkit_network_session_get_cookie_manager(session), target.uri, null, &onReverifyCookies, pending);
    }

    /// Finishes an async WebKit cookie query and frees any returned error.
    fn finishCookies(manager: ?*anyopaque, result: *anyopaque) !?*glib.List {
        var failure: ?*glib.Error = null;
        const list = webkit.webkit_cookie_manager_get_cookies_finish(@ptrCast(manager.?), result, &failure);
        if (failure) |err| {
            err.free();
            if (list) |items| glib.List.freeFull(items, @ptrCast(&webkit.soup_cookie_free));
            return error.CookieFetchFailed;
        }
        return list;
    }

    /// Hands the target's WebKit cookie pair to the background recovery worker.
    fn onReverifyCookies(manager: ?*anyopaque, result: *anyopaque, data: ?*anyopaque) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(data.?));
        const view = pending.view;
        defer C.as(view, gobject.Object).unref();
        const list = finishCookies(manager, result) catch {
            if (pending.current()) |self| private(self).reverifying = false;
            return allocator.destroy(pending);
        };
        defer if (list) |items| glib.List.freeFull(items, @ptrCast(&webkit.soup_cookie_free));
        const self = pending.current() orelse return allocator.destroy(pending);
        const state = private(self);
        const target = state.target.?;
        const request = target.clone() catch {
            state.reverifying = false;
            return allocator.destroy(pending);
        };
        const expected_home: ?[:0]u8 = if (state.bound_home) |home|
            allocator.dupeSentinel(u8, home, 0) catch {
                request.deinit();
                state.reverifying = false;
                return allocator.destroy(pending);
            }
        else
            null;
        const session = sessionPair(target.uri, list) catch {
            request.deinit();
            if (expected_home) |h| allocator.free(h);
            state.reverifying = false;
            return allocator.destroy(pending);
        };
        job.reverify(self.widget(), pending, request, expected_home, session, &onReverifyOutcome);
    }

    /// Silently rebinds on verified recovery without reloading the live document.
    fn onReverifyOutcome(context: ?*anyopaque, outcome: *const job.ReverifyOutcome) callconv(.c) void {
        const pending: *Pending = @ptrCast(@alignCast(context.?));
        defer allocator.destroy(pending);
        const self = pending.current() orelse return;
        const state = private(self);
        state.reverifying = false;
        const target = &(state.target orelse return);
        if (state.connection != .offline and state.connection != .unresponsive and state.connection != .retry_failed) return;
        const sub = state.subscription orelse return;
        if (!watch.acceptsVerifyResult(sub)) return;
        if (target.source == .builtin and watch.isSwitching()) return;
        switch (outcome.*) {
            .verified => |info| {
                if (target.revoked != pending.was_revoked) return;
                var allocate_binding = false;
                if (info.identity_ok) {
                    if (info.listener.inode != 0) {
                        if (info.listener.replaced()) return;
                        allocate_binding = target.source == .attached or target.listener.inode != 0 or coordinator.live(target.source) == null;
                        target.listener = info.listener;
                        target.revoked = false;
                    } else if (target.source != .manual) {
                        target.revoked = true;
                    }
                    if (info.scope) |scope| {
                        if (state.permissions) |controller| controller.setScope(scope.origin, scope.key, scope.label);
                    }
                } else {
                    target.revoked = true;
                    if (state.permissions) |controller| controller.setScope("", "", "");
                }
                watch.rebind(sub, target, .online, allocate_binding);
                self.setConnection(.online);
            },
            .failed => |failure| switch (failure) {
                error.NotDshWeb => {
                    watch.markState(sub, .changed);
                    watch.revoke(target.*, pending.binding_limit);
                    self.setConnection(.changed);
                },
                error.AuthenticationRequired, error.NoCookie => {
                    watch.markState(sub, .auth);
                    self.setConnection(if (target.source == .manual) .challenge else .auth);
                },
                else => {},
            },
        }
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
        state.reverifying = false;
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
        const list = finishCookies(manager, result) catch {
            if (pending.current()) |self| self.setConnection(.failed);
            return allocator.destroy(pending);
        };
        defer if (list) |items| glib.List.freeFull(items, @ptrCast(&webkit.soup_cookie_free));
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
        job.start(.{ .widget = self.widget(), .context = pending, .request = .{ .reconnect = .{ .target = request, .session = session } }, .callback = &onOutcome });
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
        if (outcome.* == .link) return self.loadVerified(outcome.link);
        const next = retryState(outcome, pending.recheck) orelse return;
        self.setConnection(next);
        if (next == .auth) signals.authentication_required.emit(self, null, .{}, null);
    }

    /// Only a second network failure should offer a different connection.
    fn retryState(outcome: *const job.Outcome, recheck: bool) ?Connection {
        return switch (outcome.*) {
            .failed => |failure| switch (failure) {
                error.AuthenticationRequired, error.NoCookie => .auth,
                error.NotDshWeb => .changed,
                error.Offline, error.Refused => if (recheck) .still_unresponsive else .retry_failed,
                else => .failed,
            },
            .canceled => .retry_failed,
            .link, .user_incompatible => null,
        };
    }

    /// Replaces the old binding before dispatching navigation or cookie insertion.
    fn onLoad(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const child = self.childView() orelse return;
        const state = private(self);
        const load = Load.unpack(parameter.?);
        self.clearDismissed();
        if (load.clean[0] == 0) {
            self.unbind();
            self.setConnection(.online);
            return webkit.webkit_web_view_load_uri(child, load.uri);
        }
        const next = coordinator.Target.init(@fromBackingInt(@intCast(load.source)), load.generation, std.mem.span(load.clean)) catch {
            self.unbind();
            return self.setConnection(.failed);
        };
        watch.retainOrigin(next.uri);
        self.unbind();
        state.target = next;
        state.navigated = false;
        state.target.?.listener = load.listener;
        state.target.?.binding = load.binding;
        state.target.?.revoked = load.revoked != 0 or load.listener.replaced();
        signals.source_changed.emit(self, null, .{}, null);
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
        const state = private(self);
        if (state.bound_home) |home| allocator.free(home);
        state.bound_home = null;
        if (state.permissions) |controller| {
            const binding = BoundScope.decode(scope);
            const prefix = "dsh-home:";
            if (std.mem.startsWith(u8, binding.key, prefix) and binding.key.len > prefix.len) {
                state.bound_home = allocator.dupeSentinel(u8, binding.key[prefix.len..], 0) catch null;
            }
            controller.setScope(binding.origin, binding.key, binding.label);
        }
        state.navigated = true;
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
    fn onLoadChanged(engine: *webkit.WebView, event: webkit.LoadEvent, self: *Self) callconv(.c) void {
        if (event == .started or event == .committed) Recovery.reset(self);
        const state = private(self);
        const target = state.target orelse return;
        if ((event == .started or event == .committed) and target.listener.replaced()) {
            if (state.permissions) |controller| controller.setScope("", "", "");
        }
        switch (event) {
            .started => {
                Compat.reset(self);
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
            .redirected => {},
            .finished => Compat.start(self, engine),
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
            if (data.shortcuts) |bridge| {
                bridge.deinit();
                allocator.destroy(bridge);
                data.shortcuts = null;
            }
            if (data.font_store) |*store| store.deinit();
            data.action_group = null;
            adw.Bin.setChild(C.as(self, adw.Bin), null);
        }
        C.chainDispose(self);
    }
};

test "a canceled shared launch leaves the current web retry available even on recheck" {
    const canceled = job.Outcome{ .canceled = {} };
    try std.testing.expect(WebView.retryState(&canceled, false) == .retry_failed);
    try std.testing.expect(WebView.retryState(&canceled, true) == .retry_failed);
}
