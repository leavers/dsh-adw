const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const build_options = @import("build_options");
const coordinator = @import("connect/coordinator.zig");
const background = @import("session/background.zig");
const watch = @import("session/watch.zig");
const updates = @import("update/manager.zig");
const job = @import("connect/job.zig");
const i18n = @import("i18n.zig");
const names = @import("names.zig");
const settings = @import("preferences/settings.zig");
const share = @import("share/relay.zig");
const template = @import("host/template.zig");
const tray = @import("tray.zig");
const url = @import("connect/url.zig");
const permissions = @import("web/permissions.zig");
const permission_store = @import("web/permission_store.zig");
const Window = @import("window.zig").Window;
const resources = @import("native_resources");

const choose_option = "choose";
const new_window_option = "new-window";
const version_option = "version";

const reload_accels = [_]?[*:0]const u8{ "F5", null };
const bypass_cache_accels = [_]?[*:0]const u8{ "<Control>F5", null };
const zoom_in_accels = [_]?[*:0]const u8{ "<Control>equal", "<Control>plus", "<Control><Shift>plus", "<Control>KP_Add", null };
const zoom_out_accels = [_]?[*:0]const u8{ "<Control>minus", "<Control>KP_Subtract", null };
const zoom_reset_accels = [_]?[*:0]const u8{ "<Control>0", "<Control>KP_0", null };
const fullscreen_accels = [_]?[*:0]const u8{ "F11", null };
const close_accels = [_]?[*:0]const u8{ "<Control>w", null };
const new_tab_accels = [_]?[*:0]const u8{ "<Control>t", null };
const restore_tab_accels = [_]?[*:0]const u8{ "<Control><Shift>t", null };
const overview_accels = [_]?[*:0]const u8{ "<Control><Shift>o", null };
const move_tab_left_accels = [_]?[*:0]const u8{ "<Control><Shift>Page_Up", null };
const move_tab_right_accels = [_]?[*:0]const u8{ "<Control><Shift>Page_Down", null };
const about_accels = [_]?[*:0]const u8{ "F1", null };
const new_window_accels = [_]?[*:0]const u8{ "<Control>n", null };
const preferences_accels = [_]?[*:0]const u8{ "<Control>comma", null };
const shortcuts_accels = [_]?[*:0]const u8{ "<Control>question", null };
const quit_accels = [_]?[*:0]const u8{ "<Control>q", null };

/// Top-level `Adw.Application` managing resources, actions, and the main window.
pub const Application = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Application`).
    pub const Parent = adw.Application;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Registered `gio.Resource` bundle owning compiled UI and CSS assets.
        resource: ?*gio.Resource = null,
        /// Settings store backing the tray switch, absent when unavailable.
        store: ?settings.Store = null,
        /// Exported StatusNotifierItem, present while the tray is on.
        tray: ?*tray.Tray = null,
        /// Last activated window, used to restore the session from the tray.
        last_window: ?*gtk.Window = null,
        /// Pending portal request, or live state once allowed.
        background_session: ?*background.Session = null,
        /// Whether `hold` keeps the process alive with all windows hidden.
        background_held: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-application` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-application", &init, &.{});

    /// GObject class struct generated for `Application`.
    pub const Class = C.Class(classInit);

    /// Installs the application virtual methods and dispose hook.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        gio.Application.virtual_methods.startup.implement(class, &startup);
        gio.Application.virtual_methods.activate.implement(class, &activate);
        gio.Application.virtual_methods.command_line.implement(class, &commandLine);
        gio.Application.virtual_methods.handle_local_options.implement(class, &handleLocalOptions);
        gio.Application.virtual_methods.shutdown.implement(class, &shutdown);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Returns the application as its Adw base type.
    pub fn native(self: *Self) *adw.Application {
        return C.as(self, adw.Application);
    }

    /// Initializes the private state for a new application instance.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        private(self).* = .{};
        const app = gobject.ext.as(gio.Application, self);
        gio.Application.addMainOption(
            app,
            choose_option,
            0,
            .{},
            .none,
            "Show the connection page instead of the saved connection",
            null,
        );
        gio.Application.addMainOption(
            app,
            new_window_option,
            0,
            .{},
            .none,
            "Open a new window instead of reusing the active one",
            null,
        );
        gio.Application.addMainOption(
            app,
            version_option,
            'V',
            .{},
            .none,
            "Print the version and exit",
            null,
        );
    }

    /// Creates the application with command-line handling enabled.
    pub fn create() !*Self {
        return gobject.ext.newInstance(Self, .{
            .@"application-id" = names.app_id,
            .flags = gio.ApplicationFlags{ .handles_command_line = true },
        });
    }

    /// Runs the GTK application main loop.
    pub fn run(self: *Self, argc: c_int, argv: [*][*:0]u8) c_int {
        return gio.Application.run(gobject.ext.as(gio.Application, self), argc, argv);
    }

    /// Registers embedded resources before GTK startup, then sets icons, actions, and accels.
    fn startup(self: *Self) callconv(.c) void {
        const loaded = if (self.prepareResources()) |_| true else |err| blk: {
            std.debug.print("Cannot load resources: {s}\n", .{@errorName(err)});
            break :blk false;
        };
        gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));
        if (!loaded) {
            gio.Application.quit(gobject.ext.as(gio.Application, self));
            return;
        }
        coordinator.changed = processChanged;
        watch.init(updates.selected);
        gtk.Window.setDefaultIconName(names.app_id);
        addIconResourcePath();
        if (settings.openSchema(permission_store.schema_id, &permission_store.required_keys)) |schema| {
            permission_store.setSharedSchema(schema);
            gio.SettingsSchema.unref(schema);
        } else |err| {
            std.debug.print("Cannot open permissions schema: {s}\n", .{@errorName(err)});
        }
        self.registerActions();
        self.registerAccels();
        const app = gobject.ext.as(gtk.Application, self);
        _ = gtk.Application.signals.window_added.connect(app, *Self, &onWindowAdded, self, .{});
        _ = gtk.Application.signals.window_removed.connect(app, *Self, &onWindowRemoved, self, .{});
        self.watchTray();
    }

    /// Adds the bundled icon to the icon theme, so the window and About dialog
    /// resolve it without an installed theme directory.
    fn addIconResourcePath() void {
        const display = gdk.Display.getDefault() orelse return;
        gtk.IconTheme.addResourcePath(gtk.IconTheme.getForDisplay(display), names.resource_icons_path);
    }

    /// Answers `--version` before GTK starts, so it works without a display.
    fn handleLocalOptions(self: *Self, options: *glib.VariantDict) callconv(.c) c_int {
        _ = self;
        if (glib.VariantDict.lookupValue(options, version_option, null) == null) {
            // -1 leaves the options for GApplication, which then activates.
            return -1;
        }
        glib.print("dsh-adw %s\n", build_options.version.ptr);
        return 0;
    }

    /// Presents the window for a plain activation.
    fn activate(self: *Self) callconv(.c) void {
        self.showWindow(null, false, false);
    }

    /// Forwards an HTTP(S) URL from a command line to the window.
    fn commandLine(self: *Self, cmdline: *gio.ApplicationCommandLine) callconv(.c) c_int {
        var argc: c_int = 0;
        const argv = gio.ApplicationCommandLine.getArguments(cmdline, &argc);
        defer glib.strfreev(@ptrCast(argv));

        const target: ?[*:0]const u8 = if (argc > 1 and url.isHttp(std.mem.span(argv[1])))
            argv[1]
        else
            null;
        const options = gio.ApplicationCommandLine.getOptionsDict(cmdline);
        // The command line owns the dictionary; it must not be freed here.
        const choose = glib.VariantDict.lookupValue(options, choose_option, null) != null;
        const new_window = glib.VariantDict.lookupValue(options, new_window_option, null) != null;
        self.showWindow(target, choose, new_window);
        return 0;
    }

    /// Presents a window and starts its connection flow, creating a window when
    /// there is no active one or when `fresh` asks for an independent one.
    fn showWindow(self: *Self, target: ?[*:0]const u8, choose: bool, fresh: bool) void {
        if (job.isStopping()) return;
        // Activating from Background Apps or the Dock must restore the hidden
        // session rather than starting a second window and connection flow.
        if (!fresh and target == null and !choose and (background.active or tray.active)) {
            if (private(self).last_window) |window| {
                present(window);
                return;
            }
        }
        const app = gobject.ext.as(gtk.Application, self);
        const active = if (fresh) null else gtk.Application.getActiveWindow(app);
        const window = if (active) |reused|
            gobject.ext.cast(Window, reused) orelse return
        else
            Window.new(self.native());
        const widget = gobject.ext.as(gtk.Widget, window.native());
        gtk.Window.present(window.native());
        if (target) |value| {
            _ = gtk.Widget.activateActionVariant(widget, "win.load-uri", glib.Variant.newString(value));
        } else if (choose) {
            _ = gtk.Widget.activateAction(widget, "win.choose-connection", null);
        } else if (active == null) {
            _ = gtk.Widget.activateAction(widget, "win.start-connection", null);
        }
    }

    /// Registers the embedded GResource bundle and its base path.
    fn prepareResources(self: *Self) !void {
        var err: ?*glib.Error = null;
        const bytes = glib.Bytes.newStatic(resources.data.ptr, resources.data.len);
        defer bytes.unref();
        const resource = gio.Resource.newFromData(bytes, &err) orelse {
            if (err) |detail| {
                defer detail.free();
                std.debug.print("Cannot parse resources: {s}\n", .{detail.f_message orelse "unknown error"});
            }
            return error.InvalidResources;
        };
        gio.resourcesRegister(resource);
        private(self).resource = resource;
        gio.Application.setResourceBasePath(gobject.ext.as(gio.Application, self), names.resource_base_path);
    }

    /// Registers application-wide actions.
    fn registerActions(self: *Self) void {
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "color-scheme",
            .callback = &onColorScheme,
            .parameter_type = "s",
            .state = glib.Variant.newString("auto"),
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "new-window",
            .callback = &onNewWindow,
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "quit",
            .callback = &onQuit,
        });
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "activate-notification",
            .callback = &onActivateNotification,
            .parameter_type = "s",
        });
    }

    /// Presents the most recent window and notifies WebKit of a notification click.
    fn onActivateNotification(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (job.isStopping()) return;
        if (private(self).last_window) |window| present(window);
        if (parameter) |param| {
            permissions.clickNotification(std.mem.span(glib.Variant.getString(param, null)));
        }
    }

    /// Creates an independent window that asks for its connection, so a second
    /// window never inherits the startup choice of the first one.
    fn onNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.showWindow(null, true, true);
    }

    /// Opens the settings store and follows the tray switch.
    fn watchTray(self: *Self) void {
        const data = private(self);
        data.store = settings.Store.open() catch return;
        const store = &data.store.?;
        updates.init(store, restartBuiltin);
        if (store.updatesSupported()) {
            inline for (.{ settings.builtin_auto_update, settings.builtin_allow_rc }) |key| {
                _ = gobject.signalConnectObject(@ptrCast(store.settings), "changed::" ++ key, @ptrCast(&onUpdatesChanged), C.as(self, gobject.Object), .{});
            }
        }
        // Flatpak nests tray under background running; stale tray-only settings must not linger.
        if (store.tray_available and store.backgroundSupported() and !store.readBackground() and store.readTray()) {
            _ = gio.Settings.setBoolean(store.settings, settings.system_tray, 0);
        }
        if (store.tray_available) {
            _ = gobject.signalConnectObject(@ptrCast(store.settings), "changed::" ++ settings.system_tray, @ptrCast(&onTraySettingChanged), C.as(self, gobject.Object), .{});
            if (store.readTray()) self.startTray();
        }
        self.watchBackgroundStore(store);
    }

    /// Follows the background switch when GSettings is available.
    fn watchBackgroundStore(self: *Self, store: *settings.Store) void {
        if (!store.backgroundSupported()) return;
        _ = gobject.signalConnectObject(@ptrCast(store.settings), "changed::" ++ settings.background_portal, @ptrCast(&onBackgroundSettingChanged), C.as(self, gobject.Object), .{});
        if (store.readBackground()) self.requestBackground();
    }

    /// Starts or stops background running as the preference changes.
    fn onBackgroundSettingChanged(store: *gio.Settings, _: [*:0]const u8, self: *Self) callconv(.c) void {
        if (job.isStopping()) return;
        if (gio.Settings.getBoolean(store, settings.background_portal) != 0) {
            self.requestBackground();
        } else {
            self.disableBackground();
            if (gio.Settings.getBoolean(store, settings.system_tray) != 0) {
                _ = gio.Settings.setBoolean(store, settings.system_tray, 0);
            }
        }
    }

    /// Requests background permission from the portal; permission can prompt.
    fn requestBackground(self: *Self) void {
        const data = private(self);
        // Replace the previous request so its reply token stays unique.
        if (data.background_session) |session| {
            data.background_session = null;
            session.stop();
        }
        if (background.active) return;
        data.background_session = background.Session.start(.{ .context = self, .answered = &onBackgroundAnswered }) catch {
            // Portal unreachable: never leave the switch claiming a running state.
            self.setBackgroundSetting(false);
            return;
        };
    }

    /// Holds the application once the background portal grants permission.
    fn onBackgroundAnswered(context: *anyopaque, allowed: bool) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.disableBackground();
        const store = if (private(self).store) |*s| s else return;
        const wanted = !job.isStopping() and store.readBackground();
        if (allowed and wanted) {
            background.active = true;
            gio.Application.hold(gobject.ext.as(gio.Application, self));
            private(self).background_held = true;
        } else if (wanted) {
            const app = gobject.ext.as(gio.Application, self);
            const note = gio.Notification.new(i18n._("Background permission was denied."));
            defer gobject.Object.unref(@ptrCast(@alignCast(note)));
            gio.Notification.setBody(note, i18n._("Allow it in system settings or use the system tray instead."));
            gio.Application.sendNotification(app, "background-denied", note);
            self.setBackgroundSetting(false);
        }
    }

    /// Drops background permission and restores reachability of hidden windows.
    fn disableBackground(self: *Self) void {
        const data = private(self);
        if (data.background_session) |session| {
            data.background_session = null;
            session.stop();
        }
        background.active = false;
        // If tray is also off, a hidden window would be unreachable.
        if (!job.isStopping() and !tray.active and data.background_held) {
            if (data.last_window) |window| present(window);
        }
        if (data.background_held) {
            data.background_held = false;
            gio.Application.release(gobject.ext.as(gio.Application, self));
        }
    }

    /// Writes the background switch without re-entering a request loop.
    fn setBackgroundSetting(self: *Self, enabled: bool) void {
        const store = if (private(self).store) |*store| store else return;
        if (store.background_available) _ = gio.Settings.setBoolean(store.settings, settings.background_portal, if (enabled) 1 else 0);
    }

    /// Reevaluate pending releases after a channel or automatic update change.
    fn onUpdatesChanged(_: *gio.Settings, _: [*:0]const u8, _: *Self) callconv(.c) void {
        updates.changed();
    }

    /// Notify the updater and all subscriptions while still on the GTK thread.
    fn processChanged(source: coordinator.Source, generation: u64, link: ?*const coordinator.Link) void {
        if (source == .builtin and link == null) updates.stopped();
        watch.processChanged(source, generation, link);
    }

    /// The home lease prevents starting the replacement before the old child exits.
    fn restartBuiltin() void {
        const app = gobject.ext.cast(gtk.Application, gio.Application.getDefault().?).?;
        const window = app.getActiveWindow() orelse return;
        watch.switchBuiltin(true);
        coordinator.stop(.builtin);
        job.start(gobject.ext.as(gtk.Widget, window), null, .builtin, &onRestarted, null);
    }

    /// A later ordinary reconnect must leave other tabs alone.
    fn onRestarted(_: ?*anyopaque, _: *const job.Outcome) callconv(.c) void {
        watch.switchBuiltin(false);
    }

    /// Applies a tray switch change, including one made outside the app.
    fn onTraySettingChanged(store: *gio.Settings, _: [*:0]const u8, self: *Self) callconv(.c) void {
        if (job.isStopping()) return;
        if (gio.Settings.getBoolean(store, settings.system_tray) != 0) self.startTray() else self.stopTray();
    }

    /// Exports the tray item; without a session bus the app stays window-only.
    fn startTray(self: *Self) void {
        const data = private(self);
        if (data.tray != null) return;
        data.tray = tray.Tray.start(.{ .context = self, .show = &onTrayShow, .quit = &onTrayQuit }) catch return;
        tray.active = true;
    }

    /// Presents a window a hidden session left behind, then drops the tray.
    fn stopTray(self: *Self) void {
        const data = private(self);
        // Without tray and background both off the hidden window would be unreachable.
        if (!background.active) if (data.last_window) |window| present(window);
        tray.active = false;
        const running = data.tray orelse return;
        data.tray = null;
        running.stop();
    }

    /// Presents the hidden window when the tray item is activated.
    fn onTrayShow(context: *anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context));
        if (job.isStopping()) return;
        if (private(self).last_window) |window| {
            present(window);
            return;
        }
        self.showWindow(null, false, false);
    }

    /// Shows and raises a window the tray kept alive.
    fn present(window: *gtk.Window) void {
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, window), 1);
        gtk.Window.present(window);
    }

    /// Quits the application when the tray asks for it.
    fn onTrayQuit(context: *anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context));
        self.quit();
    }

    /// Quits the application from the menu, the accelerator, or the tray.
    fn onQuit(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.quit();
    }

    /// Stop accepting work before shutdown notifications can reenter the application.
    fn beginShutdown(self: *Self) void {
        if (job.isStopping()) return;
        job.shutdown();
        tray.active = false;
        // Quitting while the portal dialog is still pending must not leave the switch stuck on.
        if (private(self).background_session != null) self.setBackgroundSetting(false);
        self.disableBackground();
        updates.shutdown();
        watch.shutdown();
        coordinator.releaseAll();
    }

    /// Destroy windows but keep dispatching the holds for child waits and pending jobs.
    fn quit(self: *Self) void {
        beginShutdown(self);
        const app = gobject.ext.as(gtk.Application, self);
        var node: ?*glib.List = gtk.Application.getWindows(app);
        while (node) |item| {
            node = item.f_next;
            if (item.f_data) |data| gtk.Window.destroy(@ptrCast(@alignCast(data)));
        }
    }

    /// Remembers a new window as the one the tray restores.
    fn onWindowAdded(_: *gtk.Application, window: *gtk.Window, self: *Self) callconv(.c) void {
        private(self).last_window = window;
        _ = gobject.signalConnectObject(@ptrCast(window), "notify::is-active", @ptrCast(&onWindowActive), C.as(self, gobject.Object), .{});
    }

    /// Keeps the most recently focused window as the restore target.
    fn onWindowActive(window: *gtk.Window, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        if (gtk.Window.isActive(window) != 0) private(self).last_window = window;
    }

    /// Forgets a window that no longer exists.
    fn onWindowRemoved(app: *gtk.Application, window: *gtk.Window, self: *Self) callconv(.c) void {
        if (private(self).last_window == window) {
            const node: ?*glib.List = gtk.Application.getWindows(app);
            private(self).last_window = if (node) |head|
                if (head.f_data) |data| @ptrCast(@alignCast(data)) else null
            else
                null;
        }
        if (app.getActiveWindow() == null and !background.active and !tray.active) self.beginShutdown();
    }

    /// Installs application-wide keyboard accelerators for window actions.
    fn registerAccels(self: *Self) void {
        const app = gobject.ext.as(gtk.Application, self);
        gtk.Application.setAccelsForAction(app, "win.reload", @ptrCast(&reload_accels));
        gtk.Application.setAccelsForAction(app, "win.reload-bypass-cache", @ptrCast(&bypass_cache_accels));
        gtk.Application.setAccelsForAction(app, "win.zoom-in", @ptrCast(&zoom_in_accels));
        gtk.Application.setAccelsForAction(app, "win.zoom-out", @ptrCast(&zoom_out_accels));
        gtk.Application.setAccelsForAction(app, "win.zoom-reset", @ptrCast(&zoom_reset_accels));
        gtk.Application.setAccelsForAction(app, "win.fullscreen", @ptrCast(&fullscreen_accels));
        gtk.Application.setAccelsForAction(app, "win.close-current-view", @ptrCast(&close_accels));
        gtk.Application.setAccelsForAction(app, "win.new-tab", @ptrCast(&new_tab_accels));
        gtk.Application.setAccelsForAction(app, "win.restore-tab", @ptrCast(&restore_tab_accels));
        gtk.Application.setAccelsForAction(app, "win.open-tab-overview", @ptrCast(&overview_accels));
        gtk.Application.setAccelsForAction(app, "win.tab-move-left", @ptrCast(&move_tab_left_accels));
        gtk.Application.setAccelsForAction(app, "win.tab-move-right", @ptrCast(&move_tab_right_accels));
        gtk.Application.setAccelsForAction(app, "win.about", @ptrCast(&about_accels));
        gtk.Application.setAccelsForAction(app, "win.new-window", @ptrCast(&new_window_accels));
        gtk.Application.setAccelsForAction(app, "win.preferences", @ptrCast(&preferences_accels));
        gtk.Application.setAccelsForAction(app, "win.shortcuts", @ptrCast(&shortcuts_accels));
        gtk.Application.setAccelsForAction(app, "app.quit", @ptrCast(&quit_accels));
    }

    /// Applies the requested color scheme and updates the action state.
    fn onColorScheme(action: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        _ = data;
        const variant = parameter orelse return;
        const value = std.mem.span(glib.Variant.getString(variant, null));
        const scheme: adw.ColorScheme, const state_name: [:0]const u8 = if (std.mem.eql(u8, value, "light"))
            .{ .force_light, "light" }
        else if (std.mem.eql(u8, value, "dark"))
            .{ .force_dark, "dark" }
        else
            .{ .default, "auto" };
        adw.StyleManager.setColorScheme(adw.StyleManager.getDefault(), scheme);
        gio.SimpleAction.setState(action, glib.Variant.newString(state_name));
    }

    /// Stops the servers this session started and frees their records.
    fn shutdown(self: *Self) callconv(.c) void {
        self.beginShutdown();
        const data = private(self);
        if (data.tray) |running| {
            data.tray = null;
            running.stop();
        }
        permissions.withdrawAll();
        share.release();
        gio.Application.virtual_methods.shutdown.call(Class.parent, self.native());
    }

    /// Unregisters resources and chains to the parent dispose.
    fn dispose(self: *Self) callconv(.c) void {
        const data = private(self);
        if (data.resource) |resource| {
            gio.resourcesUnregister(resource);
            resource.unref();
            data.resource = null;
        }
        if (data.store) |*store| store.deinit();
        data.store = null;
        C.chainDispose(self);
    }
};
