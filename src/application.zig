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

    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        gio.Application.virtual_methods.startup.implement(class, &startup);
        gio.Application.virtual_methods.activate.implement(class, &activate);
        gio.Application.virtual_methods.command_line.implement(class, &commandLine);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    pub fn state(self: *Self) *State {
        return template.state(Self, self);
    }

    pub fn native(self: *Self) *adw.Application {
        return gobject.ext.as(adw.Application, self);
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        self.state().* = .{};
    }

    pub fn create() !*Self {
        return gobject.ext.newInstance(Self, .{
            .@"application-id" = names.app_id,
            .flags = gio.ApplicationFlags{ .handles_command_line = true },
        });
    }

    pub fn run(self: *Self, argc: c_int, argv: [*][*:0]u8) c_int {
        return gio.Application.run(gobject.ext.as(gio.Application, self), argc, argv);
    }

    pub fn release(self: *Self) void {
        self.cleanup();
        gobject.Object.unref(@ptrCast(@alignCast(self)));
    }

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

    fn activate(self: *Self) callconv(.c) void {
        self.showWindow(null);
    }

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

    fn showWindow(self: *Self, target: ?[*:0]const u8) void {
        const data = self.state();
        const had_window = data.window != null;
        const window = data.window orelse blk: {
            const created = Window.create(self) catch |err| {
                std.debug.print("Cannot create window: {s}\n", .{@errorName(err)});
                gio.Application.quit(gobject.ext.as(gio.Application, self));
                return;
            };
            data.window = created;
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

    fn installIcons(self: *Self) void {
        _ = self;
        if (gdk.Display.getDefault()) |display| {
            gtk.IconTheme.addResourcePath(gtk.IconTheme.getForDisplay(display), names.icons_resource_path);
        }
        gtk.Window.setDefaultIconName(names.app_id);
    }

    fn registerActions(self: *Self) void {
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, self), .{
            .name = "color-scheme",
            .callback = &onColorScheme,
            .parameter_type = glib.VariantType.new("s"),
        });
    }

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

    fn cleanup(self: *Self) void {
        const data = self.state();
        if (data.resource) |resource| {
            gio.resourcesUnregister(resource);
            resource.unref();
            data.resource = null;
        }
        data.window = null;
    }

    fn dispose(self: *Self) callconv(.c) void {
        self.cleanup();
        gobject.Object.virtual_methods.dispose.call(Class.parent, gobject.ext.as(Parent, self));
    }
};
