const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const coordinator = @import("connect/coordinator.zig");
const names = @import("names.zig");
const share = @import("share/relay.zig");
const template = @import("host/template.zig");
const url = @import("connect/url.zig");
const Window = @import("window.zig").Window;
const resources = @import("native_resources");

const choose_option = "choose";
const new_window_option = "new-window";

const reload_accels = [_]?[*:0]const u8{ "F5", null };
const bypass_cache_accels = [_]?[*:0]const u8{ "<Control>F5", null };
const zoom_in_accels = [_]?[*:0]const u8{ "<Control>equal", "<Control>plus", "<Control><Shift>plus", "<Control>KP_Add", null };
const zoom_out_accels = [_]?[*:0]const u8{ "<Control>minus", "<Control>KP_Subtract", null };
const zoom_reset_accels = [_]?[*:0]const u8{ "<Control>0", "<Control>KP_0", null };
const fullscreen_accels = [_]?[*:0]const u8{ "F11", null };
const close_accels = [_]?[*:0]const u8{ "<control>w", null };
const about_accels = [_]?[*:0]const u8{ "F1", null };
const new_window_accels = [_]?[*:0]const u8{ "<Control>n", null };
const preferences_accels = [_]?[*:0]const u8{ "<Control>comma", null };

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
        gtk.Window.setDefaultIconName(names.app_id);
        addIconResourcePath();
        self.registerActions();
        self.registerAccels();
    }

    /// Adds the bundled icon to the icon theme, so the window and About dialog
    /// resolve it without an installed theme directory.
    fn addIconResourcePath() void {
        const display = gdk.Display.getDefault() orelse return;
        gtk.IconTheme.addResourcePath(gtk.IconTheme.getForDisplay(display), names.resource_icons_path);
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
    }

    /// Creates an independent window that asks for its connection, so a second
    /// window never inherits the startup choice of the first one.
    fn onNewWindow(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.showWindow(null, true, true);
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
        gtk.Application.setAccelsForAction(app, "win.close", @ptrCast(&close_accels));
        gtk.Application.setAccelsForAction(app, "win.about", @ptrCast(&about_accels));
        gtk.Application.setAccelsForAction(app, "win.new-window", @ptrCast(&new_window_accels));
        gtk.Application.setAccelsForAction(app, "win.preferences", @ptrCast(&preferences_accels));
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
        coordinator.release();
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
        C.chainDispose(self);
    }
};
