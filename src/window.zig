const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const build_options = @import("build_options");
const actions = @import("actions.zig");
const coordinator = @import("connect/coordinator.zig");
const user_dsh = @import("connect/user_dsh.zig");
const job = @import("connect/job.zig");
const names = @import("names.zig");
const settings = @import("preferences/settings.zig");
const tray = @import("tray.zig");
const i18n = @import("i18n.zig");
const InitPage = @import("connect/init_page.zig").InitPage;
const PreferencesDialog = @import("preferences/dialog.zig").PreferencesDialog;
const ShareDialog = @import("share/dialog.zig").ShareDialog;
const Chrome = @import("web/chrome.zig").Chrome;
const WebView = @import("web/web_view.zig").WebView;
const template = @import("host/template.zig");

const allocator = std.heap.page_allocator;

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
        /// Set once the user confirms closing the window with the dialog.
        close_confirmed: bool = false,
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,
        /// Whether this window counted itself as a user of the shared servers.
        retained: bool = false,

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
        class.bindTemplateChild("stack");
        class.bindTemplateChild("web_view");
        class.bindTemplateCallback("on_title_changed", &onTitleChanged);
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
        return C.templateChild(self, "stack", adw.ViewStack);
    }

    /// Returns the embedded WebView widget declared in the window template.
    fn webView(self: *Self) *gtk.Widget {
        return C.templateChild(self, "web_view", gtk.Widget);
    }

    /// Initializes the template, registers actions, and watches for close.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        coordinator.retain();
        private(self).retained = true;
        self.registerActions();
        _ = gtk.Window.signals.close_request.connect(self.native(), *Self, &onCloseRequest, self, .{});
    }

    /// Creates a window bound to the given application.
    pub fn new(app: *adw.Application) *Self {
        return gobject.ext.newInstance(Self, .{ .application = app });
    }

    /// Registers window-scoped actions.
    fn registerActions(self: *Self) void {
        const map = gobject.ext.as(gio.ActionMap, self);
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
        actions.add(Self, self, map, .{ .name = "share", .callback = &onShare });
        actions.add(Self, self, map, .{ .name = "about", .callback = &onAbout });
        const fullscreen = gio.PropertyAction.new("fullscreen", @ptrCast(@alignCast(self)), "fullscreened");
        map.addAction(gobject.ext.as(gio.Action, fullscreen));
        fullscreen.unref();
        actions.add(Self, self, map, .{ .name = "close", .callback = &onClose });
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
        job.start(self.widget(), self, request, &onStartupOutcome, null);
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
    }

    /// Hands the connection page back to the window when it opens a link.
    fn onLinked(page: *InitPage, pair: [*:0]const u8, uri: [*:0]const u8, data: *Self) callconv(.c) void {
        _ = page;
        data.enterWebView(std.mem.span(pair), std.mem.span(uri));
    }

    /// Reports a failed startup connection on the connection page.
    fn onStartupOutcome(data: ?*anyopaque, outcome: *const job.Outcome) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        switch (outcome.*) {
            .link => |link| {
                defer link.deinit();
                const pair = link.cookiePair();
                defer if (pair) |value| allocator.free(value);
                self.enterWebView(pair, link.uri);
            },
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
        }
    }

    /// Loads the URI with an optional cookie and drops the connection page.
    fn enterWebView(self: *Self, pair: ?[:0]const u8, uri: [:0]const u8) void {
        const view_stack = self.stack();
        const view = self.webView();
        // g_variant_new_tuple takes ownership of the children.
        const children = [_]*glib.Variant{ glib.Variant.newString(pair orelse ""), glib.Variant.newString(uri) };
        _ = gtk.Widget.activateActionVariant(
            view,
            "view.load",
            glib.Variant.newTuple(@ptrCast(&children), children.len),
        );
        // The connection page stays in the stack: the stack dereferences the
        // outgoing page while the crossfade runs, so removing it here would
        // leave a dangling pointer in `last_visible_child`.
        adw.ViewStack.setVisibleChildName(view_stack, "webview");
    }

    /// Routes browser commands only to the visible WebView.
    fn onBrowserAction(comptime name: [:0]const u8) fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void {
        return struct {
            /// Forwards the command to the visible `WebView`.
            fn activate(_: *gio.SimpleAction, _: ?*glib.Variant, context: ?*anyopaque) callconv(.c) void {
                const self: *Self = @ptrCast(@alignCast(context.?));
                const view_stack = self.stack();
                const view = self.webView();
                const page = adw.ViewStack.getChildByName(view_stack, "webview");
                if (adw.ViewStack.getVisibleChild(view_stack) != page) return;
                if (adw.ApplicationWindow.getVisibleDialog(C.as(self, adw.ApplicationWindow)) != null) return;
                _ = gtk.Widget.activateAction(view, "view." ++ name, null);
            }
        }.activate;
    }

    /// Loads a URI that came from the command line.
    fn onLoadUri(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = parameter orelse return;
        self.enterWebView(null, std.mem.span(glib.Variant.getString(value, null)));
    }

    /// Presents Preferences modally within the current window.
    fn onPreferences(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.presentDialog(PreferencesDialog);
    }

    /// Presents the share dialog modally within the current window.
    fn onShare(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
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

    /// Asks whether to stop the dsh web this session started before closing.
    fn onCloseRequest(window: *gtk.Window, data: *Self) callconv(.c) c_int {
        if (private(data).close_confirmed) return 0;
        // The tray keeps the session alive: hide the window it would restore
        // instead of dropping the connection it still needs.
        if (trayHides(window)) {
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, window), 0);
            return 1;
        }
        // Another window still uses the servers: only drop this window's claim.
        if (coordinator.holderCount() > 1) {
            releaseClaim(data);
            return 0;
        }
        if (coordinator.daemonPid() == null) {
            releaseClaim(data);
            return 0;
        }
        // Inside the sandbox the daemon exists only for this window: the port is
        // one we picked and only this process knows the token, so nothing else
        // can be using it and there is nothing to confirm.
        if (user_dsh.flatpak) {
            coordinator.stopDaemon();
            releaseClaim(data);
            return 0;
        }
        const dialog = adw.AlertDialog.new(
            i18n._("Stop the dsh web you started?"),
            i18n._("This session started a dsh web server. Closing it also stops the server."),
        );
        adw.AlertDialog.addResponse(dialog, "keep", i18n._("_Keep Running"));
        adw.AlertDialog.addResponse(dialog, "stop", i18n._("_Stop Server"));
        adw.AlertDialog.setResponseAppearance(dialog, "stop", .destructive);
        adw.AlertDialog.setDefaultResponse(dialog, "stop");
        adw.AlertDialog.setCloseResponse(dialog, "keep");
        // Not `defer dialog.unref()`: `choose` sinks the floating reference that
        // `new` returns into the dialog host, which then owns it. Dropping it
        // here disposed the dialog while it was still presented and left the
        // response callback with a freed one ("has a parent GtkWindow during
        // dispose"), which aborted on the next type check.
        // defer dialog.unref();
        adw.AlertDialog.choose(dialog, gobject.ext.as(gtk.Widget, window), null, &onCloseResponse, data);
        return 1;
    }

    /// Stops the daemon when requested, then closes the window.
    fn onCloseResponse(dialog: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const response = std.mem.span(adw.AlertDialog.chooseFinish(
            gobject.ext.cast(adw.AlertDialog, dialog.?) orelse return,
            result,
        ));
        if (std.mem.eql(u8, response, "stop")) coordinator.stopDaemon();
        releaseClaim(self);
        private(self).close_confirmed = true;
        gtk.Window.close(self.native());
    }

    /// Returns whether the tray is on and this is the only window left.
    fn trayHides(window: *gtk.Window) bool {
        if (!tray.active) return false;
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

    /// Synchronizes the window title with the web view title.
    fn onTitleChanged(_: *WebView, title: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        gtk.Window.setTitle(self.native(), title);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        C.dispose(self);
    }
};
