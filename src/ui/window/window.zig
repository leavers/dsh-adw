const std = @import("std");
const Load = @import("../../session/load.zig").Load;
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const build_options = @import("build_options");
const actions = @import("../../shared/actions.zig");
const builtin_dsh = @import("../../connect/builtin_dsh.zig");
const coordinator = @import("../../session/coordinator.zig");
const diagnostics = @import("../../shared/diagnostics.zig");
const dsh_path = @import("../../connect/dsh_path.zig");
const probe = @import("../../connect/probe.zig");
const slots = @import("../../update/slots.zig");
const user_dsh = @import("../../connect/user_dsh.zig");
const job = @import("../../session/job.zig");
const names = @import("../../shared/names.zig");
const settings = @import("../../shared/settings.zig");
const tray = @import("../../session/tray.zig");
const background = @import("../../session/background.zig");
const i18n = @import("../../shared/i18n.zig");
const InitPage = @import("init_page/init_page.zig").InitPage;
const PreferencesDialog = @import("../dialogs/preferences/preferences_dialog.zig").PreferencesDialog;
const ShareDialog = @import("../dialogs/share/share_dialog.zig").ShareDialog;
const relay = @import("../../share/relay.zig");
const Chrome = @import("chrome/chrome.zig").Chrome;
const WebView = @import("../../web/page/web_view.zig").WebView;
const watch = @import("../../session/watch.zig");
const template = @import("../../host/template.zig");
const webkit = @import("webkit_abi");
const Tabs = @import("tabs.zig").Tabs;

const developers = [_]?[*:0]const u8{ "Leavers", null };

/// Main application window hosting the connection init page and WebView stack.
pub const Window = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.ApplicationWindow`).
    pub const Parent = adw.ApplicationWindow;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,
        /// Whether this window counted itself as a user of the shared servers.
        retained: bool = false,
        /// Stack switching between loading, connection, and browser views.
        stack: ?*adw.ViewStack = null,
        /// Its address stays stable until the window releases the template.
        tabs: ?Tabs = null,
        /// Relay notification slot synchronizing the share menu checkmark.
        share_notify: ?usize = null,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-window` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-window", &init, &.{});

    /// GObject class struct generated for `Window`.
    pub const Class = C.Class(classInit);

    /// Loads the template, binds children, and installs template callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = Chrome.getGObjectType();
        _ = WebView.getGObjectType();
        _ = InitPage.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/window.ui");
        class.bindTemplateChildPrivate("stack", .{});
        class.bindTemplateChild("chrome");
        class.bindTemplateChild("tab_view");
        class.bindTemplateChild("tab_overview");
        const widget_class = class.as(gtk.Widget.Class);
        gtk.Widget.Class.installAction(widget_class, "win.tabs-title", "s", &onTabsTitle);
        gtk.Widget.Class.installAction(widget_class, "win.tabs-menu", "(bbbbbb)", &onTabsMenu);
        gtk.Widget.Class.installAction(widget_class, "win.tabs-webview", null, &onTabsWebView);
        gtk.Widget.Class.installAction(widget_class, "win.tabs-share", null, &onTabsShare);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Returns the window as its GtkWindow base type.
    pub fn native(self: *Self) *gtk.Window {
        return C.as(self, gtk.Window);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Returns the stack declared in the window template.
    fn stack(self: *Self) *adw.ViewStack {
        return private(self).stack.?;
    }

    /// Borrows the controller stored at a stable address in this window.
    fn tabs(self: *Self) *Tabs {
        return &private(self).tabs.?;
    }

    /// Initializes the template, registers actions, and watches for close.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        coordinator.retain();
        private(self).retained = true;
        private(self).tabs = .{
            .view = C.templateChild(self, "tab_view", adw.TabView),
            .overview = C.templateChild(self, "tab_overview", adw.TabOverview),
            .chrome = C.templateChild(self, "chrome", gtk.Widget),
        };
        self.registerActions();
        self.tabs().start();
        _ = adw.TabView.signals.create_window.connect(self.tabs().view, *Self, &onCreateWindow, self, .{});
        _ = gobject.signalConnectData(gobject.ext.as(gobject.Object, self.stack()), "notify::visible-child", @ptrCast(&onConnection), self, null, .{});
        private(self).share_notify = relay.subscribe(&onShareChanged, self);
        _ = gobject.signalConnectData(C.as(self, gobject.Object), "notify::is-active", @ptrCast(&onConnection), self, null, .{});
        _ = gtk.Window.signals.close_request.connect(self.native(), *Self, &onCloseRequest, self, .{});
        self.syncConnection();
    }

    /// Creates a window bound to the given application.
    pub fn new(app: *adw.Application) *Self {
        return gobject.ext.newInstance(Self, .{ .application = app });
    }

    /// Registers window-scoped actions.
    fn registerActions(self: *Self) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        actions.add(Self, self, map, .{ .name = "reconnect", .callback = &onBrowserAction("reconnect") });
        actions.add(Self, self, map, .{ .name = "dismiss-banner", .callback = &onBrowserAction("dismiss-banner") });
        actions.add(Self, self, map, .{ .name = "dismiss-compat", .callback = &onBrowserAction("dismiss-compat") });
        actions.add(Self, self, map, .{ .name = "dismiss-recovery", .callback = &onBrowserAction("dismiss-recovery") });
        actions.add(Self, self, map, .{ .name = "reload", .callback = &onBrowserAction("reload") });
        actions.add(Self, self, map, .{ .name = "reload-recovery", .callback = &onReloadRecovery });
        actions.add(Self, self, map, .{ .name = "reload-bypass-cache", .callback = &onBrowserAction("reload-bypass-cache") });
        actions.add(Self, self, map, .{ .name = "zoom-in", .callback = &onBrowserAction("zoom-in") });
        actions.add(Self, self, map, .{ .name = "zoom-out", .callback = &onBrowserAction("zoom-out") });
        actions.add(Self, self, map, .{ .name = "zoom-reset", .callback = &onBrowserAction("zoom-reset") });
        actions.add(Self, self, map, .{
            .name = "load-uri",
            .callback = &onLoadUri,
            .parameter_type = "s",
        });
        actions.add(Self, self, map, .{
            .name = "choose-connection",
            .callback = &onChooseConnection,
        });
        actions.add(Self, self, map, .{ .name = "start-connection", .callback = &onStart });
        actions.add(Self, self, map, .{ .name = "new-window", .callback = &onNewWindow });
        actions.add(Self, self, map, .{ .name = "preferences", .callback = &onPreferences });
        actions.add(Self, self, map, .{
            .name = "share",
            .callback = &onShare,
            .state = glib.Variant.newBoolean(0),
        });
        actions.add(Self, self, map, .{ .name = "about", .callback = &onAbout });
        const fullscreen = gio.PropertyAction.new("fullscreen", @ptrCast(@alignCast(self)), "fullscreened");
        map.addAction(gobject.ext.as(gio.Action, fullscreen));
        fullscreen.unref();
        actions.add(Self, self, map, .{ .name = "close", .callback = &onClose });
        actions.add(Self, self, map, .{ .name = "new-tab", .callback = &onTabAction(.new_tab) });
        actions.add(Self, self, map, .{ .name = "open-default", .callback = &onTabAction(.open_default) });
        actions.add(Self, self, map, .{ .name = "open-builtin", .callback = &onTabAction(.open_builtin) });
        actions.add(Self, self, map, .{
            .name = "open-url",
            .callback = &onTabAction(.open_url),
            .parameter_type = "s",
        });
        actions.add(Self, self, map, .{ .name = "open-other", .callback = &onTabAction(.open_other) });
        actions.add(Self, self, map, .{ .name = "restore-tab", .callback = &onTabAction(.restore_tab) });
        actions.add(Self, self, map, .{ .name = "close-current-view", .callback = &onTabAction(.close_current_view) });
        actions.add(Self, self, map, .{ .name = "close-other-tabs", .callback = &onTabAction(.close_other_tabs) });
        actions.add(Self, self, map, .{
            .name = "pin-tab",
            .callback = &onTabAction(.pin_tab),
            .state = glib.Variant.newBoolean(0),
        });
        actions.add(Self, self, map, .{ .name = "tab-move-left", .callback = &onTabAction(.move_left) });
        actions.add(Self, self, map, .{ .name = "tab-move-right", .callback = &onTabAction(.move_right) });
        actions.add(Self, self, map, .{ .name = "tab-move-new-window", .callback = &onMoveTabToNewWindow });
        actions.add(Self, self, map, .{ .name = "open-tab-overview", .callback = &onTabAction(.open_tab_overview) });
    }

    /// Opens the saved connection, or the connection page when there is none.
    fn onStart(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (private(self).retained) self.startConnection();
    }

    /// Resolves the stored mode into a link before showing any page.
    fn startConnection(self: *Self) void {
        var store = settings.Store.open() catch return self.showInitPage();
        defer store.deinit();
        const request: job.Request = switch (store.readMode()) {
            .none => return self.showInitPage(),
            .manual => .{ .manual = store.readManualUrl() },
            // The sandbox reaches the host data only while `~/.dsh` is granted.
            .user_dsh => if (user_dsh.flatpak and !user_dsh.hostAvailable()) return self.showInitPage() else .user,
            .builtin_dsh => .builtin,
        };
        job.start(.{ .widget = self.widget(), .context = self, .request = request, .callback = &onStartupOutcome });
    }

    /// Shows the connection page, creating it on first use.
    fn showInitPage(self: *Self) void {
        if (!private(self).retained) return;
        const view_stack = self.stack();
        if (adw.ViewStack.getChildByName(view_stack, "init") == null) {
            const created = InitPage.new();
            _ = gobject.signalConnectObject(@ptrCast(created), "linked", @ptrCast(&onLinked), C.as(self, gobject.Object), .{});
            _ = adw.ViewStack.addNamed(view_stack, created.widget(), "init");
        }
        adw.ViewStack.setVisibleChildName(view_stack, "init");
    }

    /// Opens the resolved connection selected on the connection page.
    fn onLinked(_: *InitPage, payload: *glib.Variant, self: *Self) callconv(.c) void {
        self.enterWebView(payload);
    }

    /// Reports a failed startup connection on the connection page.
    fn onStartupOutcome(data: ?*anyopaque, outcome: *const job.Outcome) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (!private(self).retained or private(self).disposed) return;
        switch (outcome.*) {
            .link => |link| self.enterWebView(Load.fromLink(link) catch return self.showInitPage()),
            .failed => |failure| {
                self.showInitPage();
                const view_stack = self.stack();
                if (adw.ViewStack.getChildByName(view_stack, "init")) |page| {
                    _ = gtk.Widget.activateActionVariant(
                        page,
                        "page.show-error",
                        glib.Variant.newString(coordinator.failureText(failure)),
                    );
                }
            },
            .canceled, .user_incompatible => {},
        }
    }

    /// Hands a startup connection or a command-line URI to the tab view.
    fn enterWebView(self: *Self, payload: *glib.Variant) void {
        self.tabs().dispatch(.load, payload);
    }

    /// The browser stack can remain populated behind the connection chooser.
    fn webVisible(self: *Self) bool {
        const stack_view = self.stack();
        return adw.ViewStack.getVisibleChild(stack_view) == adw.ViewStack.getChildByName(stack_view, "webview");
    }

    /// Updates the selected tab's presentation and share eligibility.
    fn syncConnection(self: *Self) void {
        if (!private(self).retained or private(self).disposed) return;
        self.tabs().sync(gtk.Window.isActive(self.native()) != 0, self.webVisible());
    }

    /// Sets the selected page's title without exposing this bridge on D-Bus.
    fn onTabsTitle(widget_: *gtk.Widget, _: [*:0]const u8, value: ?*glib.Variant) callconv(.c) void {
        const self = gobject.ext.cast(Self, widget_).?;
        gtk.Window.setTitle(self.native(), value.?.getString(null));
    }

    /// Applies the available commands calculated for the menu's target.
    fn onTabsMenu(widget_: *gtk.Widget, _: [*:0]const u8, value: ?*glib.Variant) callconv(.c) void {
        const self = gobject.ext.cast(Self, widget_).?;
        var left: c_int = 0;
        var right: c_int = 0;
        var restore: c_int = 0;
        var multiple: c_int = 0;
        var valid: c_int = 0;
        var pinned: c_int = 0;
        value.?.get("(bbbbbb)", &left, &right, &restore, &multiple, &valid, &pinned);
        self.setEnabled("close-current-view", valid != 0);
        self.setEnabled("pin-tab", valid != 0);
        self.setState("pin-tab", pinned != 0);
        self.setEnabled("tab-move-left", left != 0);
        self.setEnabled("tab-move-right", right != 0);
        self.setEnabled("restore-tab", restore != 0);
        self.setEnabled("close-other-tabs", multiple != 0);
        self.setEnabled("tab-move-new-window", multiple != 0);
    }

    /// The crossfade keeps the outgoing connection page alive.
    fn onTabsWebView(widget_: *gtk.Widget, _: [*:0]const u8, _: ?*glib.Variant) callconv(.c) void {
        const self = gobject.ext.cast(Self, widget_).?;
        adw.ViewStack.setVisibleChildName(self.stack(), "webview");
    }

    /// Refreshes the action after the active tab has updated the share target.
    fn onTabsShare(widget_: *gtk.Widget, _: [*:0]const u8, _: ?*glib.Variant) callconv(.c) void {
        gobject.ext.cast(Self, widget_).?.syncShare();
    }

    /// Keeps the Main Menu checkmark in step with the selected tab's relay.
    fn syncShare(self: *Self) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        const action = gio.ActionMap.lookupAction(map, "share") orelse return;
        const simple = gobject.ext.cast(gio.SimpleAction, action) orelse return;
        const origin = watch.activeOrigin();
        defer if (origin) |value| std.heap.page_allocator.free(value);
        const running = if (origin) |value| relay.isRunning(value) else false;
        gio.SimpleAction.setState(simple, glib.Variant.newBoolean(@intFromBool(running)));
    }

    /// Refreshes every window's share checkmark when a relay changes.
    fn onShareChanged(context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (!private(self).retained or private(self).disposed) return;
        self.syncShare();
    }

    /// Follows stack visibility and window activation.
    fn onConnection(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncConnection();
    }

    /// Reloads only a tab still in recovery, ignoring a delayed banner click.
    fn onReloadRecovery(_: *gio.SimpleAction, _: ?*glib.Variant, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (!private(self).retained or !self.webVisible()) return;
        if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
        self.tabs().reloadRecovery();
    }

    /// Routes browser commands only to the selected tab's WebView.
    fn onBrowserAction(comptime name: [:0]const u8) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Forwards the command to the visible `WebView`.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, context: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(context.?));
                if (!private(self).retained or !self.webVisible()) return;
                if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
                self.tabs().dispatch(.{ .browser = "view." ++ name }, null);
            }
        }.activate;
    }

    /// Routes window commands without passing a widget or Window into Tabs.
    fn onTabAction(comptime command: Tabs.Command) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Forwards the action parameter while the window owns its tabs.
            fn activate(_: *gio.SimpleAction, parameter: ?*glib.Variant, context: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(context.?));
                if (private(self).retained) self.tabs().dispatch(command, parameter);
            }
        }.activate;
    }

    /// A closed window may still be alive during creation of a new one.
    fn transferApp(self: *Self) ?*gtk.Application {
        if (!private(self).retained or private(self).disposed or job.isStopping()) return null;
        return gtk.Window.getApplication(self.native());
    }

    /// Selection and position may both change while constructing a window.
    fn ownsPage(self: *Self, page: *adw.TabPage) bool {
        const view = self.tabs().view;
        const count = adw.TabView.getNPages(view);
        for (0..@as(usize, @intCast(count))) |i| {
            if (adw.TabView.getNthPage(view, @intCast(i)) == page) return true;
        }
        return false;
    }

    /// Moves the menu's tab into a new window that opens straight into the
    /// browser, without reconnecting.
    fn onMoveTabToNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const app = self.transferApp() orelse return;
        const page = adw.TabView.getNthPage(self.tabs().view, self.tabs().targetIndex() orelse return);
        const held = gobject.ext.as(gobject.Object, page).ref();
        defer held.unref();
        const source = C.as(self, gobject.Object).ref();
        defer source.unref();
        const created = Window.new(@ptrCast(app));
        const target = C.as(created, gobject.Object).ref();
        defer target.unref();
        adw.ViewStack.setVisibleChildName(created.stack(), "webview");
        if (self.transferApp() != app or created.transferApp() != app or !self.ownsPage(page)) {
            if (!private(created).disposed) gtk.Window.destroy(created.native());
            return;
        }
        adw.TabView.transferPage(self.tabs().view, page, created.tabs().view, 0);
        if (created.transferApp() != null) gtk.Window.present(created.native());
    }

    /// Hands a tab dragged out of this window a window of its own. libadwaita
    /// moves the page into the returned view itself, so no transfer is needed
    /// here.
    fn onCreateWindow(_: *adw.TabView, data: *Self) callconv(.c) ?*adw.TabView {
        const app = data.transferApp() orelse return null;
        const source = C.as(data, gobject.Object).ref();
        defer source.unref();
        const created = Window.new(@ptrCast(app));
        const target = C.as(created, gobject.Object).ref();
        defer target.unref();
        adw.ViewStack.setVisibleChildName(created.stack(), "webview");
        gtk.Window.present(created.native());
        if (data.transferApp() != app or created.transferApp() != app) {
            if (!private(created).disposed) gtk.Window.destroy(created.native());
            return null;
        }
        return created.tabs().view;
    }

    /// Enables or disables one of this window's actions.
    fn setEnabled(self: *Self, name: [*:0]const u8, enabled: bool) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        const action = gio.ActionMap.lookupAction(map, name) orelse return;
        const simple = gobject.ext.cast(gio.SimpleAction, action) orelse return;
        gio.SimpleAction.setEnabled(simple, @intFromBool(enabled));
    }

    /// Sets the boolean state of one of this window's stateful actions.
    fn setState(self: *Self, name: [*:0]const u8, value: bool) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        const action = gio.ActionMap.lookupAction(map, name) orelse return;
        const simple = gobject.ext.cast(gio.SimpleAction, action) orelse return;
        gio.SimpleAction.setState(simple, glib.Variant.newBoolean(@intFromBool(value)));
    }

    /// Loads a `win.load-uri` string into the selected or a new tab.
    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = parameter orelse return;
        if (!private(self).retained) return;
        self.enterWebView((Load{ .uri = value.getString(null) }).pack());
    }

    /// Presents Preferences modally within the current window.
    fn onPreferences(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.presentDialog(PreferencesDialog);
    }

    /// Presents the share dialog modally within the current window.
    fn onShare(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncConnection();
        self.presentDialog(ShareDialog);
    }

    /// Presents a templated dialog, unless one is already open.
    fn presentDialog(self: *Self, comptime T: type) void {
        if (!private(self).retained or adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
        const dialog = gobject.ext.newInstance(T, .{});
        const object = gobject.ext.as(gobject.Object, dialog);
        _ = gobject.Object.refSink(object);
        defer gobject.Object.unref(object);
        adw.Dialog.present(gobject.ext.as(adw.Dialog, dialog), self.widget());
    }

    /// Presents the About dialog modally within the current window.
    fn onAbout(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (!private(self).retained or adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
        const dialog = adw.AboutDialog.new();
        const object = gobject.ext.as(gobject.Object, dialog);
        _ = gobject.Object.refSink(object);
        defer gobject.Object.unref(object);
        adw.AboutDialog.setApplicationName(dialog, "dsh-adw");
        adw.AboutDialog.setApplicationIcon(dialog, names.app_id);
        adw.AboutDialog.setVersion(dialog, build_options.version);
        adw.AboutDialog.setComments(dialog, i18n._("DeepSeek Harness wrapped with libadwaita."));
        adw.AboutDialog.setDeveloperName(dialog, "Leavers");
        adw.AboutDialog.setDevelopers(dialog, @ptrCast(@constCast(&developers)));
        adw.AboutDialog.setWebsite(dialog, "https://github.com/leavers/dsh-adw");
        adw.AboutDialog.setIssueUrl(dialog, "https://github.com/leavers/dsh-adw/issues");
        adw.AboutDialog.setCopyright(dialog, "© 2026 Leavers");
        adw.AboutDialog.setLicenseType(dialog, gtk.License.mit_x11);
        adw.AboutDialog.addLegalSection(dialog, i18n._("Zig GObject bindings"), "© 2025 Jeffrey C. Ollie", gtk.License.mit_x11, null);
        if (self.aboutDebugInfo(std.heap.page_allocator) catch null) |debug_info| {
            defer std.heap.page_allocator.free(debug_info);
            adw.AboutDialog.setDebugInfoFilename(dialog, "dsh-adw-diagnostics.txt");
            adw.AboutDialog.setDebugInfo(dialog, debug_info);
        }
        adw.Dialog.present(gobject.ext.as(adw.Dialog, dialog), self.widget());
    }

    /// Local dsh version and path shown on the About diagnostics page.
    const DshDiagnostics = struct {
        /// Reported dsh version, or a localized unavailable marker.
        version: []const u8,
        /// Reported dsh entry path, or a localized unavailable marker.
        path: []const u8,
        /// Connection mode label explaining which dsh was resolved.
        connection: ?[]const u8,
    };

    /// Builds the sanitized diagnostics text offered by the About dialog.
    fn aboutDebugInfo(self: *Self, gpa: std.mem.Allocator) ![:0]u8 {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const alloc = arena.allocator();
        const source = if (private(self).tabs) |*selected| selected.connectionSource() else null;
        const dsh = try dshDiagnostics(alloc, source);
        const data_dir = try std.fmt.allocPrint(alloc, "{s}/dsh-adw/data", .{std.mem.span(glib.getUserDataDir())});
        const cache_dir = try std.fmt.allocPrint(alloc, "{s}/dsh-adw", .{std.mem.span(glib.getUserCacheDir())});
        const gtk_version = try versionString(alloc, gtk.getMajorVersion(), gtk.getMinorVersion(), gtk.getMicroVersion());
        const adwaita_version = try versionString(alloc, adw.getMajorVersion(), adw.getMinorVersion(), adw.getMicroVersion());
        const webkit_version = try versionString(alloc, webkit.webkit_get_major_version(), webkit.webkit_get_minor_version(), webkit.webkit_get_micro_version());
        return diagnostics.render(gpa, .{
            .app_version = build_options.version,
            .flatpak = build_options.flatpak,
            .gtk_version = gtk_version,
            .adwaita_version = adwaita_version,
            .webkit_version = webkit_version,
            .dsh_version = dsh.version,
            .dsh_path = dsh.path,
            .connection = dsh.connection,
            .data_dir = data_dir,
            .cache_dir = cache_dir,
        });
    }

    /// Formats a major.minor.micro runtime library version.
    fn versionString(alloc: std.mem.Allocator, major: c_uint, minor: c_uint, micro: c_uint) ![]u8 {
        return std.fmt.allocPrint(alloc, "{d}.{d}.{d}", .{ major, minor, micro });
    }

    /// Resolves the local dsh matching the selected connection mode.
    fn dshDiagnostics(alloc: std.mem.Allocator, source: ?coordinator.Source) !DshDiagnostics {
        const effective = source orelse savedConnectionSource() orelse if (builtin_dsh.isInstalled(alloc)) coordinator.Source.builtin else coordinator.Source.user;
        return switch (effective) {
            .builtin => builtinDiagnostics(alloc),
            .user => hostDiagnostics(alloc),
            .attached => .{
                .version = i18n._("Not available"),
                .path = i18n._("Not available"),
                .connection = i18n._("Attached dsh"),
            },
            .manual => .{
                .version = i18n._("Not available"),
                .path = i18n._("Not available"),
                .connection = i18n._("Manual URL"),
            },
        };
    }

    /// Reads the saved startup mode when no tab currently exposes a source.
    fn savedConnectionSource() ?coordinator.Source {
        var store = settings.Store.open() catch return null;
        defer store.deinit();
        return switch (store.readMode()) {
            .manual => .manual,
            .user_dsh => .user,
            .builtin_dsh => .builtin,
            .none => null,
        };
    }

    /// Reports the active built-in slot, falling back to the bundled runtime.
    fn builtinDiagnostics(alloc: std.mem.Allocator) !DshDiagnostics {
        const runtime = try builtin_dsh.runtime(alloc);
        var version: ?[:0]u8 = probe.packageDshVersion(alloc, std.fs.path.dirname(runtime.dsh) orelse runtime.dsh);
        var dsh_bin: []const u8 = runtime.dsh;
        if (!build_options.flatpak) {
            const base = try std.fmt.allocPrint(alloc, "{s}/dsh-adw/runtime-updates", .{std.mem.span(glib.getUserDataDir())});
            if (try currentSlotPath(alloc, base)) |slot| {
                const entry = try std.fmt.allocPrintSentinel(alloc, "{s}/node_modules/@deepseek-ai/dsh/lib/bin.js", .{slot}, 0);
                if (glib.fileTest(entry, .{ .is_regular = true }) != 0) {
                    if (probe.packageDshVersion(alloc, std.fs.path.dirname(entry) orelse entry)) |found| {
                        version = found;
                        dsh_bin = entry;
                    }
                }
            }
        }
        return .{
            .version = if (version) |found| found else i18n._("Not installed"),
            .path = dsh_bin,
            .connection = i18n._("Built-in"),
        };
    }

    /// Reads the last published slot directory without creating the store.
    fn currentSlotPath(alloc: std.mem.Allocator, base: []const u8) !?[:0]u8 {
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const path = try std.fmt.allocPrint(alloc, "{s}/state.json", .{base});
        const data = std.Io.Dir.cwd().readFileAlloc(threaded.io(), path, alloc, .limited(4096)) catch return null;
        var parsed = std.json.parseFromSlice(slots.State, alloc, data, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value.format != 1) return null;
        const id = parsed.value.current orelse return null;
        if (id.serial == 0) return null;
        return try std.fmt.allocPrintSentinel(alloc, "{s}/{s}", .{ base, id.name() }, 0);
    }

    /// Reports the user's host dsh found through the configured search path.
    fn hostDiagnostics(alloc: std.mem.Allocator) !DshDiagnostics {
        var holder = coordinator.DshPathStore{};
        defer holder.deinit();
        const cmd = dsh_path.findCommand(alloc, holder.pathStore()) catch null orelse return .{
            .version = i18n._("Not found"),
            .path = i18n._("Not found"),
            .connection = i18n._("Default dsh"),
        };
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const real = std.Io.Dir.cwd().realPathFileAlloc(threaded.io(), cmd, alloc) catch null;
        const resolved = real orelse cmd;
        const version = probe.packageDshVersion(alloc, std.fs.path.dirname(resolved) orelse resolved) orelse i18n._("Unknown");
        return .{
            .version = version,
            .path = cmd,
            .connection = i18n._("Default dsh"),
        };
    }

    /// Replaces the current page with the connection page.
    fn onChooseConnection(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.showInitPage();
    }

    /// Closes the window.
    fn onClose(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (private(self).retained) gtk.Window.close(self.native());
    }

    /// Asks the application for another window, so the window count stays in one
    /// place.
    fn onNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (!private(self).retained or job.isStopping()) return;
        // The in-process action group on GApplication uses unprefixed names; only
        // the widget lookup resolves "app.new-window".
        _ = gtk.Widget.activateAction(self.widget(), "app.new-window", null);
    }

    /// Releases this window's server claim on close, or hides to the tray.
    fn onCloseRequest(window: *gtk.Window, data: *Self) callconv(.c) c_int {
        // The tray keeps the session alive: hide the window it would restore
        // instead of dropping the connection it still needs.
        if (keepsAlive(window)) {
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, window), 0);
            return 1;
        }
        data.stop();
        return 0;
    }

    /// Returns whether background running or the tray keeps the last window alive.
    fn keepsAlive(window: *gtk.Window) bool {
        if (!tray.active and !background.active) return false;
        const app = gtk.Window.getApplication(window) orelse return false;
        return gtk.Application.getWindows(app).f_next == null;
    }

    /// Stop callbacks before the template or shared services are released.
    fn stop(self: *Self) void {
        const data = private(self);
        if (!data.retained) return;
        data.retained = false;
        if (data.tabs) |*local| {
            _ = gobject.signalHandlersDisconnectMatched(gobject.ext.as(gobject.Object, local.view), .{ .data = true }, 0, 0, null, null, self);
            local.stop();
        }
        if (data.stack) |view_stack| {
            _ = gobject.signalHandlersDisconnectMatched(gobject.ext.as(gobject.Object, view_stack), .{ .data = true }, 0, 0, null, null, self);
        }
        if (data.share_notify) |slot| relay.unsubscribe(slot);
        data.share_notify = null;
        coordinator.release();
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            self.stop();
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
