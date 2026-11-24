const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const actions = @import("actions.zig");
const names = @import("names.zig");
const template = @import("host/template.zig");
const url = @import("url.zig");
const Window = @import("window.zig").Window;
const resources = @import("native_resources");

pub const Application = extern struct {
    parent_instance: Parent,

    pub const Parent = adw.Application;

    const Self = @This();

    pub const getGObjectType = template.defineClass(Self, "DshAdwApplication", &init);

    pub const Class = template.Class(Self, classInit);

    pub const State = struct {
        resource: ?*gio.Resource = null,
        window: ?*Window = null,
    };

    /// Installs the application virtual methods and dispose hook.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        gio.Application.virtual_methods.startup.implement(class, &startup);
        gio.Application.virtual_methods.activate.implement(class, &activate);
        gio.Application.virtual_methods.command_line.implement(class, &commandLine);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Returns the private application state.
    pub fn state(self: *Self) *State {
        return template.stateOf(Self, self);
    }

    /// Returns the application as its Adw base type.
    pub fn native(self: *Self) *adw.Application {
        return gobject.ext.as(adw.Application, self);
    }

    /// Initializes the private state for a new application instance.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        self.state().* = .{};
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

    /// Drops the application reference and releases registered resources.
    pub fn release(self: *Self) void {
        self.cleanup();
        gobject.Object.unref(@ptrCast(@alignCast(self)));
    }

    /// Loads resources, icons, and actions after GTK startup.
    fn startup(self: *Self) callconv(.c) void {
        gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));
        self.prepareResources() catch |err| {
            std.debug.print("Cannot load resources: {s}\n", .{@errorName(err)});
            gio.Application.quit(gobject.ext.as(gio.Application, self));
            return;
        };
        self.installIcons();
        self.registerActions();
    }

    /// Presents the window for a plain activation.
    fn activate(self: *Self) callconv(.c) void {
        self.showWindow(null);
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
        self.showWindow(target);
        return 0;
    }

    /// Creates or reuses the window and loads the requested URL.
    fn showWindow(self: *Self, target: ?[*:0]const u8) void {
        const data = self.state();
        const had_window = data.window != null;
        const window = data.window orelse blk: {
            const created = Window.create(self.native()) catch |err| {
                std.debug.print("Cannot create window: {s}\n", .{@errorName(err)});
                gio.Application.quit(gobject.ext.as(gio.Application, self));
                return;
            };
            data.window = created;
            _ = Window.signals.closed.connect(created, *Self, onWindowClosed, self, .{});
            break :blk created;
        };

        gtk.Window.present(gobject.ext.as(gtk.Window, window.native()));
        const uri: ?[*:0]const u8 = target orelse (if (had_window) null else names.default_url.ptr);
        if (uri) |value| {
            _ = gtk.Widget.activateActionVariant(
                window.widget(),
                "win.load-uri",
                glib.Variant.newString(value),
            );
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
        self.state().resource = resource;
        gio.Application.setResourceBasePath(gobject.ext.as(gio.Application, self), names.resource_base_path);
    }

    /// Adds the bundled icon path and sets the default icon.
    fn installIcons(self: *Self) void {
        _ = self;
        if (gdk.Display.getDefault()) |display| {
            gtk.IconTheme.addResourcePath(gtk.IconTheme.getForDisplay(display), names.icons_resource_path);
        }
        gtk.Window.setDefaultIconName(names.app_id);
    }

    /// Registers application-wide actions.
    fn registerActions(self: *Self) void {
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "color-scheme",
            .callback = &onColorScheme,
            .parameter_type = glib.VariantType.new("s"),
        });
    }

    /// Clears the window pointer when the window closes.
    fn onWindowClosed(_: *Window, data: *Self) callconv(.c) void {
        data.state().window = null;
    }

    /// Applies the requested color scheme to the style manager.
    fn onColorScheme(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        _ = data;
        const value = glib.Variant.getString(parameter.?, null);
        const scheme: adw.ColorScheme = if (std.mem.eql(u8, std.mem.span(value), "light"))
            .force_light
        else if (std.mem.eql(u8, std.mem.span(value), "dark"))
            .force_dark
        else
            .default;
        adw.StyleManager.setColorScheme(adw.StyleManager.getDefault(), scheme);
    }

    /// Unregisters resources and clears window state.
    fn cleanup(self: *Self) void {
        const data = self.state();
        if (data.resource) |resource| {
            gio.resourcesUnregister(resource);
            resource.unref();
            data.resource = null;
        }
        data.window = null;
    }

    /// Releases resources and chains to the parent dispose.
    fn dispose(self: *Self) callconv(.c) void {
        self.cleanup();
        gobject.Object.virtual_methods.dispose.call(Class.parent, gobject.ext.as(Parent, self));
    }
};
