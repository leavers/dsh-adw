const std = @import("std");
const history = @import("../../session/load.zig");
const adw = @import("adw");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const coordinator = @import("../../session/coordinator.zig");
const url = @import("../../connect/url.zig");
const ConnectContent = @import("connect_content/connect_content.zig").ConnectContent;
const i18n = @import("../../shared/i18n.zig");
const WebView = @import("../../web/page/web_view.zig").WebView;
const watch = @import("../../session/watch.zig");
const allocator = std.heap.page_allocator;

/// Subscriptions for the tab view borrowed from a single window template.
pub const Tabs = struct {
    /// Template tab view that owns this window's pages.
    view: *adw.TabView,
    /// Overview that requests new pages from this view.
    overview: *adw.TabOverview,
    /// Chrome receiving properties from the selected page.
    chrome: *gtk.Widget,
    /// Whether callbacks can still use the borrowed template children.
    running: bool = false,
    /// Only the active window publishes a share target.
    active: bool = false,
    /// Whether the startup stack is showing the browser.
    visible: bool = false,
    /// The popover can outlive its page until setup-menu(null) arrives.
    menu_open: bool = false,
    /// Borrowed until the menu closes or this page leaves the view.
    menu_page: ?*adw.TabPage = null,
    /// Previous page count was nonzero, excluding empty startup windows.
    had_pages: bool = false,
    /// Pending close after the last page leaves.
    close_source: c_uint = 0,

    /// Subscribes once the window has installed its actions and template.
    pub fn start(self: *Tabs) void {
        self.running = true;
        const view = self.view;
        _ = adw.TabView.signals.close_page.connect(view, *Tabs, &onClosePage, self, .{});
        _ = adw.TabView.signals.setup_menu.connect(view, *Tabs, &onSetupMenu, self, .{});
        _ = adw.TabView.signals.page_attached.connect(view, *Tabs, &onPageAttached, self, .{});
        _ = adw.TabView.signals.page_detached.connect(view, *Tabs, &onPageDetached, self, .{});
        const object = gobject.ext.as(gobject.Object, view);
        _ = gobject.signalConnectData(object, "notify::n-pages", @ptrCast(&onPageCount), self, null, .{});
        _ = gobject.signalConnectData(object, "notify::selected-page", @ptrCast(&onSelectedPage), self, null, .{});
        _ = adw.TabOverview.signals.create_tab.connect(self.overview, *Tabs, &onCreateTab, self, .{});
    }

    /// Disconnects only pages this host still owns, before template disposal.
    pub fn stop(self: *Tabs) void {
        if (!self.running) return;
        self.running = false;
        self.menu_open = false;
        self.menu_page = null;
        if (self.close_source != 0) {
            _ = glib.Source.remove(self.close_source);
            self.close_source = 0;
        }
        self.disconnect(gobject.ext.as(gobject.Object, self.view));
        self.disconnect(gobject.ext.as(gobject.Object, self.overview));
        const count = adw.TabView.getNPages(self.view);
        for (0..@as(usize, @intCast(count))) |i| {
            const page = adw.TabView.getNthPage(self.view, @intCast(i));
            closeConnection(page);
            self.detach(page);
        }
        if (self.active) watch.select(null, false);
    }

    /// Drops only callbacks installed with this host as their context.
    fn disconnect(self: *Tabs, object: *gobject.Object) void {
        _ = gobject.signalHandlersDisconnectMatched(object, .{ .data = true }, 0, 0, null, null, self);
    }

    /// Sends values through the tab view's window actions.
    fn notifyWindow(self: *Tabs, name: [*:0]const u8, value: ?*glib.Variant) void {
        _ = gtk.Widget.activateActionVariant(gobject.ext.as(gtk.Widget, self.view), name, value);
    }

    /// Returns the WebView of the selected tab, if the window has any tab.
    fn webView(self: *Tabs) ?*WebView {
        const page = adw.TabView.getSelectedPage(self.view) orelse return null;
        return gobject.ext.cast(WebView, adw.TabPage.getChild(page));
    }

    /// Returns the selected tab's connection source, if the window has one.
    pub fn connectionSource(self: *Tabs) ?coordinator.Source {
        if (!self.running) return null;
        const view = self.webView() orelse return null;
        if (viewProperty(view, "target-uri", ?[:0]const u8) == null) return null;
        const raw = viewProperty(view, "source", c_uint);
        if (raw > @backingInt(coordinator.Source.builtin)) return null;
        const source: coordinator.Source = @fromBackingInt(@intCast(raw));
        return source;
    }

    /// Resolves the context menu's page again after possible reordering.
    pub fn targetIndex(self: *Tabs) ?c_int {
        if (!self.running) return null;
        const page = (if (self.menu_open) self.menu_page else adw.TabView.getSelectedPage(self.view)) orelse return null;
        const count = adw.TabView.getNPages(self.view);
        for (0..@as(usize, @intCast(count))) |i| {
            if (adw.TabView.getNthPage(self.view, @intCast(i)) == page) return @intCast(i);
        }
        return null;
    }

    /// Follows window activation and changes to the startup stack.
    pub fn sync(self: *Tabs, active: bool, visible: bool) void {
        if (!self.running) return;
        const visibility_changed = self.visible != visible;
        self.active = active;
        self.visible = visible;
        self.syncConnection();
        self.syncCompatBanner();
        if (visibility_changed) self.syncRecoveryBanner();
    }

    /// Commands whose target and effects are local to this tab view.
    pub const Command = union(enum) {
        /// Forward a view action after the window checks modal state.
        browser: [*:0]const u8,
        /// Open a packed connection or URI in a new page.
        load,
        /// Duplicate the selection or open the connection chooser.
        new_tab,
        /// Connect to the default user service.
        open_default,
        /// Start the built-in service.
        open_builtin,
        /// Connect to the address in the string parameter.
        open_url,
        /// Open a blank connection chooser.
        open_other,
        /// Reopen the most recently closed tab from any window.
        restore_tab,
        /// Close the target page or its window if it is the last page.
        close_current_view,
        /// Keep only the target page and pinned pages.
        close_other_tabs,
        /// Toggle pinning on the target page.
        pin_tab,
        /// Move the menu target one place toward the start.
        move_left,
        /// Move the menu target one place toward the end.
        move_right,
        /// Show the overview for this window.
        open_tab_overview,
    };

    /// Executes a window command against the current tab or menu target.
    pub fn dispatch(self: *Tabs, command: Command, parameter: ?*glib.Variant) void {
        if (!self.running) return;
        switch (command) {
            .browser => |name| {
                const view = self.webView() orelse return;
                _ = gtk.Widget.activateAction(view.widget(), name, null);
            },
            .load => self.enterWebView(parameter orelse return),
            .new_tab => self.onNewTab(),
            .open_default => _ = gtk.Widget.activateAction(self.openConnectTab().widget(), "page.connect-default", null),
            .open_builtin => _ = gtk.Widget.activateAction(self.openConnectTab().widget(), "page.connect-builtin", null),
            .open_url => {
                const value = parameter orelse return;
                _ = gtk.Widget.activateActionVariant(self.openConnectTab().widget(), "page.open-url", value);
            },
            .open_other => _ = self.openConnectTab(),
            .restore_tab => {
                const closed = history.restore() orelse return;
                defer closed.unref();
                self.enterWebView(closed);
            },
            .open_tab_overview => adw.TabOverview.setOpen(self.overview, 1),
            .close_current_view, .close_other_tabs, .pin_tab, .move_left, .move_right => {
                const index = self.targetIndex();
                if (self.menu_open and index == null) return;
                if (command == .close_current_view and adw.TabView.getNPages(self.view) <= 1)
                    return self.notifyWindow("win.close", null);
                const page = adw.TabView.getNthPage(self.view, index orelse return);
                switch (command) {
                    .close_current_view => adw.TabView.closePage(self.view, page),
                    .close_other_tabs => {
                        // libadwaita's closeOtherPages closes pinned pages,
                        // and our close-page handler confirms every close.
                        var remaining: usize = @intCast(adw.TabView.getNPages(self.view));
                        while (remaining > 0) {
                            remaining -= 1;
                            const candidate = adw.TabView.getNthPage(self.view, @intCast(remaining));
                            if (candidate == page or adw.TabPage.getPinned(candidate) != 0) continue;
                            adw.TabView.closePage(self.view, candidate);
                        }
                    },
                    .pin_tab => {
                        adw.TabView.setPagePinned(self.view, page, @intFromBool(adw.TabPage.getPinned(page) == 0));
                        self.syncMenu();
                    },
                    .move_left => _ = adw.TabView.reorderBackward(self.view, page),
                    .move_right => _ = adw.TabView.reorderForward(self.view, page),
                    else => unreachable,
                }
            },
        }
    }

    /// Reloads the selected tab only while it still reports a recovery cause.
    pub fn reloadRecovery(self: *Tabs) void {
        if (!self.running) return;
        const view = self.webView() orelse return;
        if (viewProperty(view, "recovery", c_uint) == 0) return;
        _ = gtk.Widget.activateAction(view.widget(), "view.reload", null);
    }

    /// Opens a new tab for a connection, snapshot or ordinary command-line URI.
    fn enterWebView(self: *Tabs, payload: *glib.Variant) void {
        const view = self.openTab();
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load", payload);
        self.notifyWindow("win.tabs-webview", null);
        self.syncConnection();
    }

    /// Appends a tab with a fresh WebView and selects it. `page-attached`
    /// connects the view's signals, here and for tabs moved in from elsewhere.
    fn openTab(self: *Tabs) *WebView {
        const view = WebView.new();
        const page = adw.TabView.append(self.view, view.widget());
        adw.TabView.setSelectedPage(self.view, page);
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
    fn syncConnection(self: *Tabs) void {
        if (!self.running) return;
        const view = if (self.visible) self.webView() else null;
        const state: c_uint = if (view) |tab| viewProperty(tab, "connection", c_uint) else 0;
        const dismissed: bool = if (view) |tab| viewProperty(tab, "banner-dismissed", bool) else false;
        const chrome_obj = gobject.ext.as(gobject.Object, self.chrome);
        var value = gobject.ext.Value.newFrom(state);
        defer value.unset();
        gobject.Object.setProperty(chrome_obj, "connection", &value);
        var dismissed_value = gobject.ext.Value.newFrom(dismissed);
        defer dismissed_value.unset();
        gobject.Object.setProperty(chrome_obj, "banner-dismissed", &dismissed_value);
        if (!self.active) return;
        if (view) |tab| {
            _ = gtk.Widget.activateAction(tab.widget(), "view.select", null);
        } else watch.select(null, false);
        self.notifyWindow("win.tabs-share", null);
    }

    /// Follows tab connection changes.
    fn onConnection(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Tabs = @ptrCast(@alignCast(data.?));
        self.syncConnection();
    }

    /// Only the selected tab can take the window back to the chooser.
    fn onAuthentication(view: *WebView, self: *Tabs) callconv(.c) void {
        if (self.running and self.webView() == view) self.notifyWindow("win.choose-connection", null);
    }

    /// Shows the selected tab's zoom percentage in the main menu.
    fn syncZoom(self: *Tabs) void {
        const view = self.webView() orelse return;
        var percent = gobject.ext.Value.newFrom(viewProperty(view, "zoom-percent", c_uint));
        defer percent.unset();
        gobject.Object.setProperty(gobject.ext.as(gobject.Object, self.chrome), "zoom-percent", &percent);
    }

    /// Republishes the zoom percentage when the selected view's changes.
    fn onZoomPercent(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Tabs = @ptrCast(@alignCast(data.?));
        self.syncZoom();
    }

    /// Duplicates the current tab, or opens the connection page when there is no source.
    fn onNewTab(self: *Tabs) void {
        const view = self.webView() orelse {
            _ = self.openConnectTab();
            return;
        };
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.snapshot", glib.Variant.newBoolean(0));
    }

    /// Appends and selects a tab showing the connect-to-dsh content.
    fn openConnectTab(self: *Tabs) *ConnectContent {
        const content = ConnectContent.new();
        const page = adw.TabView.append(self.view, content.widget());
        adw.TabPage.setTitle(page, i18n._("Connect to Dsh"));
        adw.TabView.setSelectedPage(self.view, page);
        self.syncConnection();
        return content;
    }

    /// Replaces the connection page with a WebView at the same position.
    fn onConnectContentLinked(content: *ConnectContent, payload: *glib.Variant, self: *Tabs) callconv(.c) void {
        if (!self.running) return;
        const tab_view = self.view;
        const count = adw.TabView.getNPages(tab_view);
        const index: c_int = for (0..@as(usize, @intCast(count))) |i| {
            const candidate = adw.TabView.getNthPage(tab_view, @intCast(i));
            if (adw.TabPage.getChild(candidate) == content.widget()) break @intCast(i);
        } else return;
        const page = adw.TabView.getNthPage(tab_view, index);
        const selected = adw.TabView.getSelectedPage(tab_view) == page;
        const view = WebView.new();
        const new_page = if (adw.TabPage.getPinned(page) != 0)
            adw.TabView.insertPinned(tab_view, view.widget(), index)
        else
            adw.TabView.insert(tab_view, view.widget(), index);
        adw.TabPage.setTitle(new_page, i18n._("New Tab"));
        adw.TabView.closePage(tab_view, page);
        if (selected) {
            adw.TabView.setSelectedPage(tab_view, new_page);
            self.notifyWindow("win.tabs-webview", null);
        }
        _ = gtk.Widget.activateActionVariant(view.widget(), "view.load", payload);
        self.syncConnection();
    }

    /// Copies a sanitized tab snapshot into a new tab or the closed-tab stack.
    fn onSnapshot(_: *WebView, payload: *glib.Variant, closing: c_int, self: *Tabs) callconv(.c) void {
        if (closing == 0) return self.enterWebView(payload);
        history.remember(payload);
    }

    /// Opens a new tab for the overview's own button and returns it.
    fn onCreateTab(_: *adw.TabOverview, data: *Tabs) callconv(.c) *adw.TabPage {
        const before = adw.TabView.getNPages(data.view);
        data.notifyWindow("win.new-tab", null);
        // Nothing to duplicate when the selected tab has no URI yet, and the
        // handler must hand back a page: append a blank one instead.
        if (adw.TabView.getNPages(data.view) == before) _ = data.openTab();
        return adw.TabView.getSelectedPage(data.view).?;
    }

    /// Stop a connection before its last host disconnects, even if a job holds it.
    fn closeConnection(page: *adw.TabPage) void {
        const child = adw.TabPage.getChild(page);
        if (gobject.ext.cast(ConnectContent, child) != null) _ = gtk.Widget.activateAction(child, "page.close", null);
    }

    /// Remembers the page's URI and permission scope, then lets the tab close.
    fn onClosePage(view: *adw.TabView, page: *adw.TabPage, _: *Tabs) callconv(.c) c_int {
        const object = gobject.ext.as(gobject.Object, page);
        if (object.getData("dsh-closing") != null) return 1;
        object.setData("dsh-closing", page);
        if (gobject.ext.cast(WebView, adw.TabPage.getChild(page))) |web_view| {
            _ = gtk.Widget.activateActionVariant(web_view.widget(), "view.snapshot", glib.Variant.newBoolean(1));
        }
        closeConnection(page);
        adw.TabView.closePageFinish(view, page, 1);
        return 1;
    }

    /// New and transferred pages take exactly the same subscriptions.
    fn onPageAttached(_: *adw.TabView, page: *adw.TabPage, _: c_int, data: *Tabs) callconv(.c) void {
        if (gobject.ext.cast(ConnectContent, adw.TabPage.getChild(page))) |content| {
            _ = ConnectContent.signals.linked.connect(content, *Tabs, &onConnectContentLinked, data, .{});
            const binding = gobject.Object.bindProperty(
                gobject.ext.as(gobject.Object, data.chrome),
                "header-hidden",
                gobject.ext.as(gobject.Object, content),
                "host-header-hidden",
                .{ .sync_create = true },
            );
            gobject.ext.as(gobject.Object, page).setData("dsh-header-binding", binding);
            _ = gtk.Widget.activateAction(content.widget(), "page.attach", null);
            return;
        }
        const web_view = gobject.ext.cast(WebView, adw.TabPage.getChild(page)) orelse return;
        _ = WebView.signals.title_changed.connect(web_view, *Tabs, &onTitleChanged, data, .{});
        _ = WebView.signals.source_changed.connect(web_view, *Tabs, &onSourceChanged, data, .{});
        const object = gobject.ext.as(gobject.Object, web_view);
        _ = WebView.signals.snapshot_ready.connect(web_view, *Tabs, &onSnapshot, data, .{});
        _ = WebView.signals.authentication_required.connect(web_view, *Tabs, &onAuthentication, data, .{});
        _ = gobject.signalConnectData(object, "notify::connection", @ptrCast(&onConnection), data, null, .{});
        _ = gobject.signalConnectData(object, "notify::banner-dismissed", @ptrCast(&onConnection), data, null, .{});
        _ = gobject.signalConnectData(object, "notify::compat-title", @ptrCast(&onCompatTitle), data, null, .{});
        _ = gobject.signalConnectData(object, "notify::recovery", @ptrCast(&onRecovery), data, null, .{});
        _ = gtk.Widget.activateAction(web_view.widget(), "view.attach", null);
        data.syncConnection();
        data.syncCompatBanner();
        data.syncRecoveryBanner();
        _ = gobject.signalConnectData(object, "notify::zoom-percent", @ptrCast(&onZoomPercent), data, null, .{});
        data.syncZoom();
        updateTooltip(page, web_view);
    }

    /// Stops listening to a tab that left this window. Its WebView outlives the
    /// move, so a handler still pointing here would write into a freed window.
    fn onPageDetached(_: *adw.TabView, page: *adw.TabPage, _: c_int, data: *Tabs) callconv(.c) void {
        if (data.menu_page == page) {
            data.menu_page = null;
            data.syncMenu();
        }
        data.detach(page);
        data.syncConnection();
        data.syncCompatBanner();
        data.syncRecoveryBanner();
    }

    /// Both binding endpoints are live until this handler or stop() unbinds them.
    fn detach(self: *Tabs, page: *adw.TabPage) void {
        const child = adw.TabPage.getChild(page);
        self.disconnect(gobject.ext.as(gobject.Object, child));
        if (gobject.ext.as(gobject.Object, page).stealData("dsh-header-binding")) |binding| {
            gobject.Binding.unbind(@ptrCast(@alignCast(binding)));
            _ = gtk.Widget.activateAction(child, "page.detach", null);
        } else if (gobject.ext.cast(WebView, child) != null) {
            _ = gtk.Widget.activateAction(child, "view.detach", null);
        }
    }

    /// Let page-detached finish before a last-page close can dispose the host.
    fn onPageCount(_: *gobject.Object, _: *gobject.ParamSpec, self: *Tabs) callconv(.c) void {
        const has_pages = adw.TabView.getNPages(self.view) > 0;
        if (self.had_pages and !has_pages and self.close_source == 0)
            self.close_source = glib.idleAddOnce(&closeEmpty, self);
        self.had_pages = has_pages;
    }

    /// A replacement tab may have arrived before the next main loop turn.
    fn closeEmpty(data: ?*anyopaque) callconv(.c) void {
        const self: *Tabs = @ptrCast(@alignCast(data.?));
        self.close_source = 0;
        if (adw.TabView.getNPages(self.view) == 0) self.notifyWindow("win.close", null);
    }

    /// Follows the selected tab: the menu's zoom readout and the window title.
    fn onSelectedPage(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Tabs = @ptrCast(@alignCast(data.?));
        self.syncZoom();
        self.syncConnection();
        self.syncCompatBanner();
        self.syncRecoveryBanner();
        const page = adw.TabView.getSelectedPage(self.view) orelse return;
        // A new tab has no title until its page reports one, so keep the last.
        const title = adw.TabPage.getTitle(page);
        if (title[0] != 0) self.notifyWindow("win.tabs-title", glib.Variant.newString(title));
    }

    /// Only the real menu dismissal restores commands on the selection.
    fn onSetupMenu(_: *adw.TabView, page: ?*adw.TabPage, data: *Tabs) callconv(.c) void {
        data.menu_open = page != null;
        data.menu_page = page;
        data.syncMenu();
    }

    /// Disable commands that need a page while the menu has lost its target.
    fn syncMenu(self: *Tabs) void {
        const closed = !self.menu_open;
        const valid = closed or self.menu_page != null;
        const count = adw.TabView.getNPages(self.view);
        const position = if (self.menu_page) |target| adw.TabView.getPagePosition(self.view, target) else 0;
        const target = if (!valid) null else self.menu_page orelse adw.TabView.getSelectedPage(self.view);
        const pinned = if (target) |page| adw.TabPage.getPinned(page) != 0 else false;
        self.notifyWindow("win.tabs-menu", glib.Variant.new(
            "(bbbbbb)",
            @as(c_int, @intFromBool(closed or position > 0)),
            @as(c_int, @intFromBool(closed or (valid and position < count - 1))),
            @as(c_int, @intFromBool(history.canRestore())),
            @as(c_int, @intFromBool(closed or (valid and count > 1))),
            @as(c_int, @intFromBool(valid)),
            @as(c_int, @intFromBool(pinned)),
        ));
    }

    /// Mirrors a changed warning only when its page is selected.
    fn onCompatTitle(view: *WebView, _: *gobject.ParamSpec, self: *Tabs) callconv(.c) void {
        if (self.running and self.webView() == view) self.syncCompatBanner();
    }

    /// Copies the selected page's warning, clearing both properties for other tabs.
    fn syncCompatBanner(self: *Tabs) void {
        if (!self.running) return;
        var title = gobject.ext.Value.new(?[:0]const u8);
        defer title.unset();
        if (self.webView()) |view| {
            gobject.Object.getProperty(gobject.ext.as(gobject.Object, view), "compat-title", &title);
        }
        const obj = gobject.ext.as(gobject.Object, self.chrome);
        gobject.Object.setProperty(obj, "compat-title", &title);
        var revealed = gobject.ext.Value.newFrom(gobject.ext.Value.get(&title, ?[:0]const u8) != null);
        defer revealed.unset();
        gobject.Object.setProperty(obj, "compat-revealed", &revealed);
    }

    /// Mirrors recovery state only when its page is selected.
    fn onRecovery(view: *WebView, _: *gobject.ParamSpec, self: *Tabs) callconv(.c) void {
        if (self.running and self.webView() == view) self.syncRecoveryBanner();
    }

    /// Copies the selected page's Web process recovery cause to Chrome.
    fn syncRecoveryBanner(self: *Tabs) void {
        if (!self.running) return;
        const state: c_uint = if (self.visible) (if (self.webView()) |view| viewProperty(view, "recovery", c_uint) else 0) else 0;
        var value = gobject.ext.Value.newFrom(state);
        defer value.unset();
        gobject.Object.setProperty(gobject.ext.as(gobject.Object, self.chrome), "recovery-state", &value);
    }

    /// Writes the page title to its tab and to the window when it is selected.
    fn onTitleChanged(view: *WebView, title: [*:0]const u8, data: *Tabs) callconv(.c) void {
        const page = adw.TabView.getPage(data.view, view.widget());
        adw.TabPage.setTitle(page, title);
        updateTooltip(page, view);
        if (adw.TabView.getSelectedPage(data.view) == page) data.notifyWindow("win.tabs-title", glib.Variant.newString(title));
    }

    /// Refreshes a tab's tooltip when its connection source changes.
    fn onSourceChanged(view: *WebView, data: *Tabs) callconv(.c) void {
        const page = adw.TabView.getPage(data.view, view.widget());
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
};
