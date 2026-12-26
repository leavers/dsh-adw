const std = @import("std");
const history = @import("session/load.zig");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const build_options = @import("build_options");
const actions = @import("actions.zig");
const coordinator = @import("connect/coordinator.zig");
const url = @import("connect/url.zig");
const ConnectContent = @import("connect/connect_content.zig").ConnectContent;
const user_dsh = @import("connect/user_dsh.zig");
const job = @import("connect/job.zig");
const webkit = @import("webkit_abi");
const matrix_compat = @import("update/matrix_compat.zig");
const names = @import("names.zig");
const settings = @import("preferences/settings.zig");
const tray = @import("tray.zig");
const background = @import("session/background.zig");
const i18n = @import("i18n.zig");
const InitPage = @import("connect/init_page.zig").InitPage;
const PreferencesDialog = @import("preferences/dialog.zig").PreferencesDialog;
const ShareDialog = @import("share/dialog.zig").ShareDialog;
const relay = @import("share/relay.zig");
const shortcuts_dialog = @import("web/shortcuts_dialog.zig");
const Chrome = @import("web/chrome.zig").Chrome;
const web = @import("web/web_view.zig");
const WebView = web.WebView;
const watch = @import("session/watch.zig");
const template = @import("host/template.zig");

const developers = [_]?[*:0]const u8{ "Leavers", null };
const allocator = std.heap.page_allocator;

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
        /// Tab view holding one WebView per tab.
        tab_view: ?*adw.TabView = null,
        /// Overview grid toggled by the header bar's button.
        tab_overview: ?*adw.TabOverview = null,
        /// Browser chrome wrapping the tab view.
        chrome: ?*Chrome = null,
        /// Page the tab context menu was opened on, if any.
        menu_page: ?*adw.TabPage = null,
        /// Relay notification slot synchronizing the share menu checkmark.
        share_notify: ?usize = null,
        /// Manual URL compatibility probe results and dismissal flags per tab.
        compat: matrix_compat.ManualCompat = .{},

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
        class.bindTemplateChildPrivate("chrome", .{});
        class.bindTemplateChildPrivate("tab_view", .{});
        class.bindTemplateChildPrivate("tab_overview", .{});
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

    /// Returns the tab view declared in the window template.
    fn tabs(self: *Self) *adw.TabView {
        return private(self).tab_view.?;
    }

    /// Returns the WebView of the selected tab, if the window has any tab.
    fn webView(self: *Self) ?*WebView {
        const page = adw.TabView.getSelectedPage(self.tabs()) orelse return null;
        return gobject.ext.cast(WebView, adw.TabPage.getChild(page));
    }

    /// Returns the page the tab context menu targets: the page it was opened on
    /// while the menu is up, the selected one otherwise.
    fn menuTarget(self: *Self) ?*adw.TabPage {
        return private(self).menu_page orelse adw.TabView.getSelectedPage(self.tabs());
    }

    /// Initializes the template, registers actions, and watches for close.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        coordinator.retain();
        private(self).retained = true;
        self.registerActions();
        self.watchTabs();
        private(self).share_notify = relay.subscribe(&onShareChanged, self);
        _ = gobject.signalConnectData(C.as(self, gobject.Object), "notify::is-active", @ptrCast(&onConnection), self, null, .{});
        _ = gtk.Window.signals.close_request.connect(self.native(), *Self, &onCloseRequest, self, .{});
    }

    /// Connects the tab view signals this window acts on.
    fn watchTabs(self: *Self) void {
        const view = self.tabs();
        _ = adw.TabView.signals.close_page.connect(view, *Self, &onClosePage, self, .{});
        _ = adw.TabView.signals.setup_menu.connect(view, *Self, &onSetupMenu, self, .{});
        _ = adw.TabView.signals.page_attached.connect(view, *Self, &onPageAttached, self, .{});
        _ = adw.TabView.signals.page_detached.connect(view, *Self, &onPageDetached, self, .{});
        _ = adw.TabView.signals.create_window.connect(view, *Self, &onCreateWindow, self, .{});
        const object = gobject.ext.as(gobject.Object, view);
        _ = gobject.signalConnectData(object, "notify::n-pages", @ptrCast(&onPageCount), self, null, .{});
        _ = gobject.signalConnectData(object, "notify::selected-page", @ptrCast(&onSelectedPage), self, null, .{});
        _ = adw.TabOverview.signals.create_tab.connect(self.overview(), *Self, &onCreateTab, self, .{});
    }

    /// Returns the tab overview declared in the window template.
    fn overview(self: *Self) *adw.TabOverview {
        return private(self).tab_overview.?;
    }

    /// Returns the browser chrome declared in the window template.
    fn chrome(self: *Self) *Chrome {
        return private(self).chrome.?;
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
        actions.add(Self, self, map, .{ .name = "dismiss-compat", .callback = &onDismissCompat });
        actions.add(Self, self, map, .{ .name = "reload", .callback = &onBrowserAction("reload") });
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
        actions.add(Self, self, map, .{ .name = "shortcuts", .callback = &onShortcuts });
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
        actions.add(Self, self, map, .{ .name = "new-tab", .callback = &onNewTab });
        actions.add(Self, self, map, .{ .name = "open-default", .callback = &onOpenDefault });
        actions.add(Self, self, map, .{ .name = "open-builtin", .callback = &onOpenBuiltin });
        actions.add(Self, self, map, .{
            .name = "open-url",
            .callback = &onOpenUrl,
            .parameter_type = "s",
        });
        actions.add(Self, self, map, .{ .name = "open-other", .callback = &onOpenOther });
        actions.add(Self, self, map, .{ .name = "restore-tab", .callback = &onRestoreTab });
        actions.add(Self, self, map, .{ .name = "close-current-view", .callback = &onCloseCurrentView });
        actions.add(Self, self, map, .{ .name = "close-other-tabs", .callback = &onCloseOtherTabs });
        actions.add(Self, self, map, .{ .name = "tab-move-left", .callback = &onMoveTabLeft });
        actions.add(Self, self, map, .{ .name = "tab-move-right", .callback = &onMoveTabRight });
        actions.add(Self, self, map, .{ .name = "tab-move-new-window", .callback = &onMoveTabToNewWindow });
        actions.add(Self, self, map, .{ .name = "open-tab-overview", .callback = &onOpenTabOverview });
    }

    /// Opens the saved connection, or the connection page when there is none.
    fn onStart(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.startConnection();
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
        const view_stack = self.stack();
        if (adw.ViewStack.getChildByName(view_stack, "init") == null) {
            const created = InitPage.new();
            _ = gobject.signalConnectObject(@ptrCast(created), "linked", @ptrCast(&onLinked), C.as(self, gobject.Object), .{});
            _ = adw.ViewStack.addNamed(view_stack, created.widget(), "init");
        }
        adw.ViewStack.setVisibleChildName(view_stack, "init");
        self.syncConnection();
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
            .link => |link| self.enterWebView(web.Load.fromLink(link) catch return self.showInitPage()),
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

    /// Opens a new tab for a connection, snapshot or ordinary command-line URI.
    fn enterWebView(self: *Self, payload: *glib.Variant) void {
        const view = self.openTab();
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load", payload);
        // The crossfade keeps the outgoing connection page alive.
        adw.ViewStack.setVisibleChildName(self.stack(), "webview");
        self.syncConnection();
    }

    /// Appends a tab with a fresh WebView and selects it. `page-attached`
    /// connects the view's signals, here and for tabs moved in from elsewhere.
    fn openTab(self: *Self) *WebView {
        const view = WebView.new();
        const page = adw.TabView.append(self.tabs(), view.widget());
        adw.TabView.setSelectedPage(self.tabs(), page);
        self.syncZoom();
        return view;
    }

    /// Reads one of a WebView's GObject properties.
    fn viewProperty(view: *WebView, comptime name: [:0]const u8, comptime T: type) T {
        var value = gobject.ext.Value.new(T);
        defer value.unset();
        gobject.Object.getProperty(gobject.ext.as(gobject.Object, view), name, &value);
        return gobject.ext.Value.get(&value, T);
    }

    /// Mirrors the selected tab's banner and selects the active window's share target.
    fn syncConnection(self: *Self) void {
        if (private(self).disposed) return;
        const stack_view = self.stack();
        const visible = adw.ViewStack.getVisibleChild(stack_view) == adw.ViewStack.getChildByName(stack_view, "webview");
        const view = if (visible) self.webView() else null;
        const state: c_uint = if (view) |tab| viewProperty(tab, "connection", c_uint) else 0;
        const dismissed: bool = if (view) |tab| viewProperty(tab, "banner-dismissed", bool) else false;
        const chrome_obj = gobject.ext.as(gobject.Object, self.chrome());
        var value = gobject.ext.Value.newFrom(state);
        defer value.unset();
        gobject.Object.setProperty(chrome_obj, "connection", &value);
        var dismissed_value = gobject.ext.Value.newFrom(dismissed);
        defer dismissed_value.unset();
        gobject.Object.setProperty(chrome_obj, "banner-dismissed", &dismissed_value);
        if (gtk.Window.isActive(self.native()) == 0) return;
        if (view) |tab| {
            _ = gtk.Widget.activateAction(tab.widget(), "view.select", null);
        } else watch.select(null, false);
        self.syncShare();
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

    /// Follows tab connection changes and window activation.
    fn onConnection(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncConnection();
    }

    /// Only the selected tab can take the window back to the chooser.
    fn onAuthentication(view: *WebView, self: *Self) callconv(.c) void {
        if (self.webView() == view) self.showInitPage();
    }

    /// Shows the selected tab's zoom percentage in the main menu.
    fn syncZoom(self: *Self) void {
        const view = self.webView() orelse return;
        var percent = gobject.ext.Value.newFrom(viewProperty(view, "zoom-percent", c_uint));
        defer percent.unset();
        gobject.Object.setProperty(gobject.ext.as(gobject.Object, self.chrome()), "zoom-percent", &percent);
    }

    /// Republishes the zoom percentage when the selected view's changes.
    fn onZoomPercent(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncZoom();
    }

    /// Routes browser commands only to the selected tab's WebView.
    fn onBrowserAction(comptime name: [:0]const u8) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Forwards the command to the visible `WebView`.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, context: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(context.?));
                const view_stack = self.stack();
                const view = self.webView() orelse return;
                const page = adw.ViewStack.getChildByName(view_stack, "webview");
                if (adw.ViewStack.getVisibleChild(view_stack) != page) return;
                if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
                _ = gtk.Widget.activateAction(view.widget(), "view." ++ name, null);
            }
        }.activate;
    }

    /// Duplicates the current tab, or opens the connection page when there is no source.
    fn onNewTab(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.webView() orelse {
            _ = self.openConnectTab();
            return;
        };
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.snapshot", glib.Variant.newBoolean(0));
    }

    /// Opens a tab connected to the default dsh web.
    fn onOpenDefault(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const content = self.openConnectTab();
        _ = gtk.Widget.activateAction(content.widget(), "page.connect-default", null);
    }

    /// Opens a tab connected to the built-in dsh web.
    fn onOpenBuiltin(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const content = self.openConnectTab();
        _ = gtk.Widget.activateAction(content.widget(), "page.connect-builtin", null);
    }

    /// Opens a tab connected to a recent URL.
    fn onOpenUrl(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = parameter orelse return;
        const content = self.openConnectTab();
        _ = gtk.Widget.activateActionVariant(
            content.widget(),
            "page.open-url",
            glib.Variant.newString(std.mem.span(glib.Variant.getString(value, null))),
        );
    }

    /// Opens a new tab showing the full connection page.
    fn onOpenOther(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        _ = self.openConnectTab();
    }

    /// Appends and selects a tab showing the connect-to-dsh content.
    fn openConnectTab(self: *Self) *ConnectContent {
        const content = ConnectContent.new();
        _ = gobject.Object.bindProperty(
            gobject.ext.as(gobject.Object, self.chrome()),
            "header-hidden",
            gobject.ext.as(gobject.Object, content),
            "host-header-hidden",
            .{ .sync_create = true },
        );
        _ = ConnectContent.signals.linked.connect(content, *Self, &onConnectContentLinked, self, .{});
        const page = adw.TabView.append(self.tabs(), content.widget());
        adw.TabPage.setTitle(page, i18n._("Connect to Dsh"));
        adw.TabView.setSelectedPage(self.tabs(), page);
        self.syncConnection();
        return content;
    }

    /// Replaces the connection page with a WebView at the same position.
    fn onConnectContentLinked(content: *ConnectContent, payload: *glib.Variant, self: *Self) callconv(.c) void {
        const tab_view = self.tabs();
        const page = adw.TabView.getPage(tab_view, content.widget());
        const index = adw.TabView.getPagePosition(tab_view, page);
        const selected = adw.TabView.getSelectedPage(tab_view) == page;
        const view = WebView.new();
        const new_page = adw.TabView.insert(tab_view, view.widget(), index);
        adw.TabPage.setTitle(new_page, i18n._("New Tab"));
        adw.TabView.closePage(tab_view, page);
        if (selected) adw.TabView.setSelectedPage(tab_view, new_page);
        adw.ViewStack.setVisibleChildName(self.stack(), "webview");
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load", payload);
        self.syncConnection();
    }

    /// Copies a sanitized tab snapshot into a new tab or the closed-tab stack.
    fn onSnapshot(_: *WebView, payload: *glib.Variant, closing: c_int, self: *Self) callconv(.c) void {
        if (closing == 0) return self.enterWebView(payload);
        history.remember(payload);
    }

    /// Reopens the most recently closed tab.
    fn onRestoreTab(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const closed = history.restore() orelse return;
        defer closed.unref();
        self.enterWebView(closed);
    }

    /// Closes the menu's tab, or the window when it is the last one.
    fn onCloseCurrentView(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (adw.TabView.getNPages(self.tabs()) <= 1) {
            gtk.Window.close(self.native());
            return;
        }
        if (self.menuTarget()) |page| adw.TabView.closePage(self.tabs(), page);
    }

    /// Closes every tab but the menu's.
    fn onCloseOtherTabs(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const page = self.menuTarget() orelse return;
        adw.TabView.closeOtherPages(self.tabs(), page);
    }

    /// Moves the menu's tab one position left.
    fn onMoveTabLeft(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const page = self.menuTarget() orelse return;
        _ = adw.TabView.reorderBackward(self.tabs(), page);
    }

    /// Moves the menu's tab one position right.
    fn onMoveTabRight(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const page = self.menuTarget() orelse return;
        _ = adw.TabView.reorderForward(self.tabs(), page);
    }

    /// Moves the menu's tab into a new window that opens straight into the
    /// browser, without reconnecting.
    fn onMoveTabToNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const page = self.menuTarget() orelse return;
        const app = gtk.Window.getApplication(self.native()) orelse return;
        if (job.isStopping()) return;
        const created = Window.new(@ptrCast(app));
        adw.ViewStack.setVisibleChildName(created.stack(), "webview");
        adw.TabView.transferPage(self.tabs(), page, created.tabs(), 0);
        gtk.Window.present(created.native());
    }

    /// Hands a tab dragged out of this window a window of its own. libadwaita
    /// moves the page into the returned view itself, so no transfer is needed
    /// here.
    fn onCreateWindow(_: *adw.TabView, data: *Self) callconv(.c) ?*adw.TabView {
        if (job.isStopping()) return null;
        const app = gtk.Window.getApplication(data.native()) orelse return null;
        const created = Window.new(@ptrCast(app));
        adw.ViewStack.setVisibleChildName(created.stack(), "webview");
        gtk.Window.present(created.native());
        return created.tabs();
    }

    /// Shows the grid of open tabs.
    fn onOpenTabOverview(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        adw.TabOverview.setOpen(self.overview(), 1);
    }

    /// Opens a new tab for the overview's own button and returns it.
    fn onCreateTab(_: *adw.TabOverview, data: *Self) callconv(.c) *adw.TabPage {
        const before = adw.TabView.getNPages(data.tabs());
        _ = gtk.Widget.activateAction(data.widget(), "win.new-tab", null);
        // Nothing to duplicate when the selected tab has no URI yet, and the
        // handler must hand back a page: append a blank one instead.
        if (adw.TabView.getNPages(data.tabs()) == before) _ = data.openTab();
        return adw.TabView.getSelectedPage(data.tabs()).?;
    }

    /// Remembers the page's URI and permission scope, then lets the tab close.
    fn onClosePage(view: *adw.TabView, page: *adw.TabPage, _: *Self) callconv(.c) c_int {
        if (gobject.ext.cast(WebView, adw.TabPage.getChild(page))) |web_view| {
            _ = gtk.Widget.activateActionVariant(web_view.widget(), "view.snapshot", glib.Variant.newBoolean(1));
        }
        adw.TabView.closePageFinish(view, page, 1);
        return 1;
    }

    /// Follows a tab that arrived from another window: its title and zoom
    /// readout belong to this window now.
    fn onPageAttached(_: *adw.TabView, page: *adw.TabPage, _: c_int, data: *Self) callconv(.c) void {
        const web_view = gobject.ext.cast(WebView, adw.TabPage.getChild(page)) orelse return;
        _ = WebView.signals.title_changed.connect(web_view, *Self, &onTitleChanged, data, .{});
        _ = WebView.signals.load_changed.connect(web_view, *Self, &onTabLoadCompat, data, .{});
        _ = WebView.signals.source_changed.connect(web_view, *Self, &onSourceChanged, data, .{});
        const object = gobject.ext.as(gobject.Object, web_view);
        _ = WebView.signals.snapshot_ready.connect(web_view, *Self, &onSnapshot, data, .{});
        _ = WebView.signals.authentication_required.connect(web_view, *Self, &onAuthentication, data, .{});
        _ = gobject.signalConnectData(object, "notify::connection", @ptrCast(&onConnection), data, null, .{});
        _ = gobject.signalConnectData(object, "notify::banner-dismissed", @ptrCast(&onConnection), data, null, .{});
        _ = gtk.Widget.activateAction(web_view.widget(), "view.attach", null);
        data.syncConnection();
        data.syncCompatBanner();
        _ = gobject.signalConnectData(object, "notify::zoom-percent", @ptrCast(&onZoomPercent), data, null, .{});
        data.syncZoom();
        updateTooltip(page, web_view);
    }

    /// Stops listening to a tab that left this window. Its WebView outlives the
    /// move, so a handler still pointing here would write into a freed window.
    fn onPageDetached(_: *adw.TabView, page: *adw.TabPage, _: c_int, data: *Self) callconv(.c) void {
        const web_view = gobject.ext.cast(WebView, adw.TabPage.getChild(page)) orelse return;
        _ = gobject.signalHandlersDisconnectMatched(
            gobject.ext.as(gobject.Object, web_view),
            gobject.SignalMatchType{ .data = true },
            0,
            0,
            null,
            null,
            data,
        );
        _ = gtk.Widget.activateAction(web_view.widget(), "view.detach", null);
        data.syncConnection();
    }

    /// Closes the window once its last tab is gone.
    fn onPageCount(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (adw.TabView.getNPages(self.tabs()) == 0) gtk.Window.close(self.native());
    }

    /// Follows the selected tab: the menu's zoom readout and the window title.
    fn onSelectedPage(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncZoom();
        self.syncConnection();
        self.syncCompatBanner();
        const page = adw.TabView.getSelectedPage(self.tabs()) orelse return;
        // A new tab has no title until its page reports one, so keep the last.
        const title = adw.TabPage.getTitle(page);
        if (title[0] != 0) gtk.Window.setTitle(self.native(), title);
    }

    /// Enables the tab menu's entries the way Nautilus does for the page the
    /// menu was opened on.
    fn onSetupMenu(view: *adw.TabView, page: ?*adw.TabPage, data: *Self) callconv(.c) void {
        private(data).menu_page = page;
        const closed = page == null;
        const count = adw.TabView.getNPages(view);
        const position = if (page) |target| adw.TabView.getPagePosition(view, target) else 0;
        setEnabled(data, "tab-move-left", closed or position > 0);
        setEnabled(data, "tab-move-right", closed or position < count - 1);
        setEnabled(data, "restore-tab", history.canRestore());
        setEnabled(data, "close-other-tabs", closed or count > 1);
        setEnabled(data, "tab-move-new-window", closed or count > 1);
    }

    /// Enables or disables one of this window's actions.
    fn setEnabled(self: *Self, name: [*:0]const u8, enabled: bool) void {
        const map = gobject.ext.as(gio.ActionMap, self);
        const action = gio.ActionMap.lookupAction(map, name) orelse return;
        const simple = gobject.ext.cast(gio.SimpleAction, action) orelse return;
        gio.SimpleAction.setEnabled(simple, @intFromBool(enabled));
    }

    /// Loads a URI that came from the command line.
    /// Pushes the selected manual tab's compatibility banner to Chrome.
    fn syncCompatBanner(self: *Self) void {
        const data = private(self);
        const obj = gobject.ext.as(gobject.Object, self.chrome());
        const view = self.webView();
        const title: ?[:0]const u8 = if (view) |v| if (isManualView(v)) data.compat.title(@intFromPtr(v)) else null else null;
        var revealed = gobject.ext.Value.newFrom(title != null);
        defer revealed.unset();
        gobject.Object.setProperty(obj, "compat-revealed", &revealed);
        var title_value = gobject.ext.Value.newFrom(title orelse "");
        defer title_value.unset();
        gobject.Object.setProperty(obj, "compat-title", &title_value);
    }

    /// Dismisses the manual compatibility banner on the selected tab.
    fn onDismissCompat(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const view = self.webView() orelse return;
        private(self).compat.dismiss(@intFromPtr(view));
        self.syncCompatBanner();
    }

    /// Clears warnings on navigation start and probes `__DSH_BOOT__` on finish.
    fn onTabLoadCompat(view: *WebView, finished: bool, data: *Self) callconv(.c) void {
        if (!finished) private(data).compat.reset(@intFromPtr(view));
        data.syncCompatBanner();
        if (!finished or !isManualView(view)) return;
        const child = adw.Bin.getChild(gobject.ext.as(adw.Bin, view)) orelse return;
        const wk: *webkit.WebView = @ptrCast(@alignCast(child));
        const ctx = allocator.create(CompatEvalCtx) catch return;
        ctx.* = .{
            .window = gobject.ext.as(gobject.Object, data).ref(),
            .view = view,
        };
        webkit.evalBootVersion(wk, ctx, &onCompatBootVersion);
    }

    /// Heap context retaining the window until JS evaluation finishes.
    const CompatEvalCtx = struct {
        /// Window GObject reference retained until callback completion.
        window: *gobject.Object,
        /// Borrowed tab pointer checked against the tab view before use.
        view: *WebView,
    };

    /// Records a probed boot version for the originating tab if still alive.
    fn onCompatBootVersion(ctx: ?*anyopaque, version: ?[*:0]const u8) callconv(.c) void {
        const box: *CompatEvalCtx = @ptrCast(@alignCast(ctx.?));
        const self: *Self = @ptrCast(@alignCast(box.window));
        const view = box.view;
        defer {
            gobject.ext.as(gobject.Object, self).unref();
            allocator.destroy(box);
        }
        if (private(self).disposed) return;
        const raw = version orelse return;
        if (viewInWindow(self, view) and isManualView(view)) {
            private(self).compat.storeVersion(
                @intFromPtr(view),
                std.mem.span(raw),
                i18n._("This dsh version is not verified with this app version and may be incompatible"),
            );
        }
        self.syncCompatBanner();
    }

    /// Reports whether `view` is still hosted in this window's tab view.
    fn viewInWindow(self: *Self, view: *WebView) bool {
        const count = adw.TabView.getNPages(self.tabs());
        for (0..@as(usize, @intCast(count))) |i| {
            const page = adw.TabView.getNthPage(self.tabs(), @intCast(i));
            if (gobject.ext.cast(WebView, adw.TabPage.getChild(page))) |candidate| {
                if (candidate == view) return true;
            }
        }
        return false;
    }

    /// Reports whether a tab's connection source is `.manual`.
    fn isManualView(view: *WebView) bool {
        return viewProperty(view, "source", c_uint) == @backingInt(coordinator.Source.manual);
    }

    /// Loads a `win.load-uri` string into the selected or a new tab.
    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = parameter orelse return;
        self.enterWebView((web.Load{ .uri = value.getString(null) }).pack());
    }

    /// Presents Preferences modally within the current window.
    fn onPreferences(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.presentDialog(PreferencesDialog);
    }

    /// Presents the keyboard shortcuts reference modally within the current window.
    fn onShortcuts(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        shortcuts_dialog.present(C.as(self, adw.ApplicationWindow));
    }

    /// Presents the share dialog modally within the current window.
    fn onShare(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.syncConnection();
        self.presentDialog(ShareDialog);
    }

    /// Presents a templated dialog, unless one is already open.
    fn presentDialog(self: *Self, comptime T: type) void {
        if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
        const dialog = gobject.ext.newInstance(T, .{});
        const object = gobject.ext.as(gobject.Object, dialog);
        _ = gobject.Object.refSink(object);
        defer gobject.Object.unref(object);
        adw.Dialog.present(gobject.ext.as(adw.Dialog, dialog), self.widget());
    }

    /// Presents the About dialog modally within the current window.
    fn onAbout(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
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
        adw.Dialog.present(gobject.ext.as(adw.Dialog, dialog), self.widget());
    }

    /// Replaces the current page with the connection page.
    fn onChooseConnection(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.showInitPage();
    }

    /// Closes the window.
    fn onClose(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.close(self.native());
    }

    /// Asks the application for another window, so the window count stays in one
    /// place.
    fn onNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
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
        releaseClaim(data);
        return 0;
    }

    /// Returns whether background running or the tray keeps the last window alive.
    fn keepsAlive(window: *gtk.Window) bool {
        if (!tray.active and !background.active) return false;
        const app = gtk.Window.getApplication(window) orelse return false;
        return gtk.Application.getWindows(app).f_next == null;
    }

    /// Drops this window's claim on the shared servers, once.
    fn releaseClaim(self: *Self) void {
        const data = private(self);
        if (!data.retained) return;
        data.retained = false;
        coordinator.release();
    }

    /// Writes the page title to its tab and to the window when it is selected.
    fn onTitleChanged(view: *WebView, title: [*:0]const u8, data: *Self) callconv(.c) void {
        const page = adw.TabView.getPage(data.tabs(), view.widget());
        adw.TabPage.setTitle(page, title);
        updateTooltip(page, view);
        if (adw.TabView.getSelectedPage(data.tabs()) == page) gtk.Window.setTitle(data.native(), title);
    }

    /// Refreshes a tab's tooltip when its connection source changes.
    fn onSourceChanged(view: *WebView, data: *Self) callconv(.c) void {
        const page = adw.TabView.getPage(data.tabs(), view.widget());
        updateTooltip(page, view);
    }

    /// Shows the full title above the tab's connection source.
    fn updateTooltip(page: *adw.TabPage, view: *WebView) void {
        const title = adw.TabPage.getTitle(page);
        const escaped = glib.markupEscapeText(title, -1);
        defer glib.free(escaped);
        const source: coordinator.Source = @fromBackingInt(@intCast(viewProperty(view, "source", c_uint)));
        var uri_value = gobject.ext.Value.new(?[:0]const u8);
        defer uri_value.unset();
        gobject.Object.getProperty(gobject.ext.as(gobject.Object, view), "target-uri", &uri_value);
        const target_uri = gobject.ext.Value.get(&uri_value, ?[:0]const u8);
        var origin: ?[:0]u8 = null;
        defer if (origin) |value| allocator.free(value);
        const detail: [:0]const u8 = switch (source) {
            .manual => blk: {
                origin = url.origin(allocator, target_uri orelse "") catch null;
                break :blk origin orelse {
                    adw.TabPage.setTooltip(page, escaped);
                    return;
                };
            },
            .attached, .user => i18n._("Default User dsh web"),
            .builtin => i18n._("Built-in dsh web"),
        };
        const escaped_title: [:0]const u8 = std.mem.span(escaped);
        const markup = if (title[0] == 0)
            std.fmt.allocPrintSentinel(allocator, "{s}", .{detail}, 0) catch return
        else
            std.fmt.allocPrintSentinel(allocator, "{s}\n{s}", .{ escaped_title, detail }, 0) catch return;
        defer allocator.free(markup);
        adw.TabPage.setTooltip(page, markup.ptr);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (private(self).share_notify) |slot| relay.unsubscribe(slot);
        private(self).share_notify = null;
        private(self).compat.deinit();
        C.dispose(self);
    }
};
