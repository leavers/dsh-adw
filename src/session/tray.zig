//! Session-bus StatusNotifierItem with a Canonical DBusMenu, so a panel applet
//! such as the GNOME appindicator extension can show the app and restore it.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const i18n = @import("../shared/i18n.zig");
const names = @import("../shared/names.zig");
const user_dsh = @import("../connect/user_dsh.zig");

const allocator = std.heap.page_allocator;

/// Bus name that owns the StatusNotifierItem protocol.
const watcher_name = "org.kde.StatusNotifierWatcher";
const watcher_path = "/StatusNotifierWatcher";
const watcher_interface = "org.kde.StatusNotifierWatcher";
const item_path = "/StatusNotifierItem";
const item_interface = "org.kde.StatusNotifierItem";
const menu_path = "/Menu";
const menu_interface = "com.canonical.dbusmenu";

/// Menu item IDs; the root is 0 and the two actions keep stable IDs.
const menu_root = 0;
const menu_show = 1;
const menu_quit = 2;

const menu_xml =
    \\<node>
    \\  <interface name="com.canonical.dbusmenu">
    \\    <property name="Version" type="u" access="read"/>
    \\    <property name="TextDirection" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="IconThemePath" type="as" access="read"/>
    \\    <method name="GetLayout">
    \\      <arg name="parentId" type="i" direction="in"/>
    \\      <arg name="recursionDepth" type="i" direction="in"/>
    \\      <arg name="propertyNames" type="as" direction="in"/>
    \\      <arg name="revision" type="u" direction="out"/>
    \\      <arg name="layout" type="(ia{sv}av)" direction="out"/>
    \\    </method>
    \\    <method name="GetGroupProperties">
    \\      <arg name="ids" type="ai" direction="in"/>
    \\      <arg name="propertyNames" type="as" direction="in"/>
    \\      <arg name="properties" type="a(ia{sv})" direction="out"/>
    \\    </method>
    \\    <method name="GetProperty">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="name" type="s" direction="in"/>
    \\      <arg name="value" type="v" direction="out"/>
    \\    </method>
    \\    <method name="Event">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="eventId" type="s" direction="in"/>
    \\      <arg name="data" type="v" direction="in"/>
    \\      <arg name="timestamp" type="u" direction="in"/>
    \\    </method>
    \\    <method name="EventGroup">
    \\      <arg name="events" type="a(isvu)" direction="in"/>
    \\      <arg name="idErrors" type="ai" direction="out"/>
    \\    </method>
    \\    <method name="AboutToShow">
    \\      <arg name="id" type="i" direction="in"/>
    \\      <arg name="needUpdate" type="b" direction="out"/>
    \\    </method>
    \\    <method name="AboutToShowGroup">
    \\      <arg name="ids" type="ai" direction="in"/>
    \\      <arg name="updatesNeeded" type="ai" direction="out"/>
    \\      <arg name="idErrors" type="ai" direction="out"/>
    \\    </method>
    \\    <signal name="ItemsPropertiesUpdated">
    \\      <arg name="updatedProps" type="a(ia{sv})"/>
    \\      <arg name="removedProps" type="a(ias)"/>
    \\    </signal>
    \\    <signal name="LayoutUpdated">
    \\      <arg name="revision" type="u"/>
    \\      <arg name="parent" type="i"/>
    \\    </signal>
    \\    <signal name="ItemActivationRequested">
    \\      <arg name="id" type="i"/>
    \\      <arg name="timestamp" type="u"/>
    \\    </signal>
    \\  </interface>
    \\</node>
;

const item_xml =
    \\<node>
    \\  <interface name="org.kde.StatusNotifierItem">
    \\    <property name="Category" type="s" access="read"/>
    \\    <property name="Id" type="s" access="read"/>
    \\    <property name="Title" type="s" access="read"/>
    \\    <property name="Status" type="s" access="read"/>
    \\    <property name="WindowId" type="i" access="read"/>
    \\    <property name="IconThemePath" type="s" access="read"/>
    \\    <property name="Menu" type="o" access="read"/>
    \\    <property name="ItemIsMenu" type="b" access="read"/>
    \\    <property name="IconName" type="s" access="read"/>
    \\    <property name="IconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="OverlayIconName" type="s" access="read"/>
    \\    <property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="AttentionIconName" type="s" access="read"/>
    \\    <property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
    \\    <property name="AttentionMovieName" type="s" access="read"/>
    \\    <method name="ContextMenu">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="Activate">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="SecondaryActivate">
    \\      <arg name="x" type="i" direction="in"/>
    \\      <arg name="y" type="i" direction="in"/>
    \\    </method>
    \\    <method name="Scroll">
    \\      <arg name="delta" type="i" direction="in"/>
    \\      <arg name="orientation" type="s" direction="in"/>
    \\    </method>
    \\    <signal name="NewTitle"/>
    \\    <signal name="NewIcon"/>
    \\    <signal name="NewAttentionIcon"/>
    \\    <signal name="NewOverlayIcon"/>
    \\    <signal name="NewMenu"/>
    \\    <signal name="NewStatus">
    \\      <arg name="status" type="s"/>
    \\    </signal>
    \\  </interface>
    \\</node>
;

/// Whether the item is currently exported; the application keeps it in step
/// with the setting so the window can tell a tray hide from a real close.
pub var active = false;

/// What the tray asks the application to do.
pub const Handlers = struct {
    /// Object passed back to both callbacks.
    context: *anyopaque,
    /// Presents the window, or creates one when none survives.
    show: *const fn (context: *anyopaque) callconv(.c) void,
    /// Exits the whole application.
    quit: *const fn (context: *anyopaque) callconv(.c) void,
};

/// Owns the bus connection and both exported objects.
pub const Tray = struct {
    /// Connection the two objects are exported on, dropped by `stop`.
    connection: *gio.DBusConnection,
    /// Application callbacks the menu and the item invoke.
    handlers: Handlers,
    /// Registration of the StatusNotifierItem object, 0 until exported.
    item_registration: c_uint = 0,
    /// Registration of the DBusMenu object, 0 until exported.
    menu_registration: c_uint = 0,
    /// Watch on `org.kde.StatusNotifierWatcher`, 0 until started.
    watcher_watch: c_uint = 0,

    /// Registers the item and its menu on the session bus.
    pub fn start(handlers: Handlers) !*Tray {
        const self = allocator.create(Tray) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);

        // A private connection is what lets `stop` release the bus address, so
        // the host drops the icon at once instead of waiting for the process.
        var err: ?*glib.Error = null;
        const address = gio.dbusAddressGetForBusSync(.session, null, &err) orelse {
            report("Cannot reach the session bus", err);
            return error.NoSessionBus;
        };
        defer glib.free(address);
        const connection = gio.DBusConnection.newForAddressSync(address, .{ .authentication_client = true, .message_bus_connection = true }, null, null, &err) orelse {
            report("Cannot connect to the session bus", err);
            return error.NoSessionBus;
        };
        self.* = .{ .connection = connection, .handlers = handlers };
        errdefer self.stop();

        self.item_registration = try self.register(item_path, item_xml);
        self.menu_registration = try self.register(menu_path, menu_xml);
        // The host may start after the app; announce quietly now and again when
        // it shows up, so the icon appears either way.
        self.announce() catch {};
        self.watcher_watch = gio.busWatchNameOnConnection(self.connection, watcher_name, .{}, &onWatcherAppeared, null, self, null);
        return self;
    }

    /// Unregisters both objects and drops the bus connection.
    pub fn stop(self: *Tray) void {
        if (self.watcher_watch != 0) gio.busUnwatchName(self.watcher_watch);
        if (self.item_registration != 0) _ = gio.DBusConnection.unregisterObject(self.connection, self.item_registration);
        if (self.menu_registration != 0) _ = gio.DBusConnection.unregisterObject(self.connection, self.menu_registration);
        // Flush queued replies first, then close: closing releases our bus name,
        // which is what makes the host remove the icon.
        _ = gio.DBusConnection.flushSync(self.connection, null, null);
        if (gio.DBusConnection.isClosed(self.connection) == 0) _ = gio.DBusConnection.closeSync(self.connection, null, null);
        gobject.Object.unref(@ptrCast(@alignCast(self.connection)));
        allocator.destroy(self);
    }

    /// Exports one interface from its XML and returns the registration id.
    fn register(self: *Tray, path: [:0]const u8, xml: [:0]const u8) !c_uint {
        var err: ?*glib.Error = null;
        const tree = gio.DBusNodeInfo.newForXml(xml, &err) orelse {
            report("Cannot parse the tray protocol", err);
            return error.InvalidProtocol;
        };
        defer gio.DBusNodeInfo.unref(tree);
        const interface_name = if (std.mem.eql(u8, path, menu_path)) menu_interface else item_interface;
        const interface = gio.DBusNodeInfo.lookupInterface(tree, interface_name) orelse return error.InvalidProtocol;
        const vtable = if (std.mem.eql(u8, path, menu_path))
            gio.DBusInterfaceVTable{ .f_method_call = &onMenuCall, .f_get_property = &onMenuProperty, .f_set_property = null, .f_padding = undefined }
        else
            gio.DBusInterfaceVTable{ .f_method_call = &onItemCall, .f_get_property = &onItemProperty, .f_set_property = null, .f_padding = undefined };
        const id = gio.DBusConnection.registerObject(self.connection, path, interface, &vtable, self, &noopFree, &err);
        if (id == 0) {
            report("Cannot export the tray object", err);
            return error.ExportFailed;
        }
        return id;
    }

    /// Asks the StatusNotifierWatcher to show the item under its bus address.
    fn announce(self: *Tray) !void {
        const unique = gio.DBusConnection.getUniqueName(self.connection) orelse return error.NoBusName;
        const address = try std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ std.mem.span(unique), item_path }, 0);
        defer allocator.free(address);
        var err: ?*glib.Error = null;
        const reply = gio.DBusConnection.callSync(
            self.connection,
            watcher_name,
            watcher_path,
            watcher_interface,
            "RegisterStatusNotifierItem",
            glib.Variant.new("(s)", @as([*:0]const u8, address.ptr)),
            null,
            .{},
            -1,
            null,
            &err,
        ) orelse {
            report("Tray is not announced", err);
            return error.NotRegistered;
        };
        reply.unref();
    }
};

/// The directory the panel looks the tray icon up in.
fn iconThemePath() ?[:0]u8 {
    // Inside the Flatpak the panel is a different process in a different mount
    // namespace, so our own prefix means nothing to it. `flatpak install`
    // exports the icon to the shared icon tree that is on the panel's default
    // search path, so the name alone resolves there: send no theme path.
    if (user_dsh.flatpak) return null;
    const executable = glib.fileReadLink("/proc/self/exe", null) orelse return null;
    defer glib.free(executable);
    const bin = std.fs.path.dirname(std.mem.span(executable)) orelse return null;
    const prefix = std.fs.path.dirname(bin) orelse return null;
    // The shell's St.IconTheme falls back to a built-in hicolor index that has
    // no `scalable/apps`, so a bare theme root finds nothing. It does use files
    // sitting directly in a search path entry, so point at the icon directory.
    const candidates = [_][]const u8{ "/share/icons/hicolor/scalable/apps", "/share/icons" };
    for (candidates) |suffix| {
        const path = std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ prefix, suffix }, 0) catch return null;
        if (glib.fileTest(path, .{ .is_dir = true }) != 0) return path;
        allocator.free(path);
    }
    return null;
}

/// Keeps the exported user data alive for the lifetime of the registration.
fn noopFree(_: ?*anyopaque) callconv(.c) void {}

/// Reports a failed bus operation without stopping the application.
fn report(message: []const u8, err: ?*glib.Error) void {
    defer if (err) |detail| detail.free();
    std.debug.print("{s}: {s}\n", .{ message, if (err) |detail| detail.f_message orelse "unknown error" else "unknown error" });
}

/// Registers with the watcher once it appears, or again after a restart.
fn onWatcherAppeared(_: *gio.DBusConnection, _: [*:0]const u8, _: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
    const self: *Tray = @ptrCast(@alignCast(data.?));
    self.announce() catch {};
}

/// Answers the StatusNotifierItem methods.
fn onItemCall(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: ?[*:0]const u8, method: [*:0]const u8, _: *glib.Variant, invocation: *gio.DBusMethodInvocation, data: ?*anyopaque) callconv(.c) void {
    const self: *Tray = @ptrCast(@alignCast(data.?));
    const name = std.mem.span(method);
    if (std.mem.eql(u8, name, "Activate")) {
        // Reply first, so the caller never sees a dropped connection.
        gio.DBusMethodInvocation.returnValue(invocation, null);
        self.handlers.show(self.handlers.context);
        return;
    } else if (std.mem.eql(u8, name, "ContextMenu") or std.mem.eql(u8, name, "SecondaryActivate") or std.mem.eql(u8, name, "Scroll")) {
        // The menu is already exported; these only need a reply.
    } else {
        gio.DBusMethodInvocation.returnDbusError(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
        return;
    }
    gio.DBusMethodInvocation.returnValue(invocation, null);
}

/// Answers the StatusNotifierItem properties.
fn onItemProperty(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, property: [*:0]const u8, error_out: **glib.Error, _: ?*anyopaque) callconv(.c) ?*glib.Variant {
    const name = std.mem.span(property);
    if (std.mem.eql(u8, name, "Id")) return glib.Variant.newString(names.app_id);
    if (std.mem.eql(u8, name, "Title")) return glib.Variant.newString("dsh-adw");
    if (std.mem.eql(u8, name, "Category")) return glib.Variant.newString("ApplicationStatus");
    if (std.mem.eql(u8, name, "Status")) return glib.Variant.newString("Active");
    if (std.mem.eql(u8, name, "Menu")) return glib.Variant.newObjectPath(menu_path);
    if (std.mem.eql(u8, name, "IconName") or std.mem.eql(u8, name, "AttentionIconName")) return glib.Variant.newString(names.tray_icon);
    if (std.mem.eql(u8, name, "IconThemePath")) {
        // The panel is another process: it cannot see our GResource, so point
        // it at the installed icon tree, which `install.sh` fills in.
        const path = iconThemePath() orelse return glib.Variant.newString("");
        defer allocator.free(path);
        return glib.Variant.newString(path);
    }
    if (std.mem.eql(u8, name, "OverlayIconName") or std.mem.eql(u8, name, "AttentionMovieName")) return glib.Variant.newString("");
    if (std.mem.eql(u8, name, "WindowId")) return glib.Variant.newInt32(0);
    if (std.mem.eql(u8, name, "ItemIsMenu")) return glib.Variant.newBoolean(0);
    if (std.mem.eql(u8, name, "IconPixmap") or std.mem.eql(u8, name, "OverlayIconPixmap") or std.mem.eql(u8, name, "AttentionIconPixmap")) {
        // Empty arrays still need a concrete element type.
        return glib.Variant.newArray(glib.VariantType.checked("(iiay)"), null, 0);
    }
    return unknownProperty(error_out, name);
}

/// Answers the DBusMenu methods.
fn onMenuCall(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: ?[*:0]const u8, method: [*:0]const u8, parameters: *glib.Variant, invocation: *gio.DBusMethodInvocation, data: ?*anyopaque) callconv(.c) void {
    const self: *Tray = @ptrCast(@alignCast(data.?));
    const name = std.mem.span(method);
    if (std.mem.eql(u8, name, "GetLayout")) return gio.DBusMethodInvocation.returnValue(invocation, layout(childInt(parameters, 0)));
    if (std.mem.eql(u8, name, "GetGroupProperties")) return gio.DBusMethodInvocation.returnValue(invocation, tuple(&.{groupLayout(parameters)}));
    if (std.mem.eql(u8, name, "Event")) {
        // Reply first: Quit tears the connection down mid-call otherwise.
        gio.DBusMethodInvocation.returnValue(invocation, null);
        handle(self, parameters, false);
        return;
    }
    if (std.mem.eql(u8, name, "EventGroup")) {
        gio.DBusMethodInvocation.returnValue(invocation, glib.Variant.new("(ai)", @as(usize, 0)));
        handle(self, parameters, true);
        return;
    }
    if (std.mem.eql(u8, name, "GetProperty")) return gio.DBusMethodInvocation.returnValue(invocation, tuple(&.{propertyReply(parameters)}));
    if (std.mem.eql(u8, name, "AboutToShow")) return gio.DBusMethodInvocation.returnValue(invocation, glib.Variant.new("(b)", @as(c_int, 0)));
    if (std.mem.eql(u8, name, "AboutToShowGroup")) return gio.DBusMethodInvocation.returnValue(invocation, glib.Variant.new("(aiai)", @as(usize, 0), @as(usize, 0)));
    gio.DBusMethodInvocation.returnDbusError(invocation, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method");
}

/// Wraps a single-value reply, which GDBus only accepts as a tuple.
fn tuple(children: []const *glib.Variant) *glib.Variant {
    return glib.Variant.newTuple(@ptrCast(children.ptr), children.len);
}

/// Builds the `a(ia{sv})` reply listing the properties of the requested IDs.
fn groupLayout(parameters: *glib.Variant) *glib.Variant {
    const ids = parameters.getChildValue(0);
    defer ids.unref();
    var items: [3]*glib.Variant = undefined;
    var count: usize = 0;
    for (0..@min(ids.nChildren(), items.len)) |index| {
        const value = ids.getChildValue(index);
        defer value.unref();
        const id = @max(value.getInt32(), 0);
        items[count] = glib.Variant.new("(i@a{sv})", @as(i32, @intCast(id)), itemProps(@intCast(id)));
        count += 1;
    }
    return glib.Variant.newArray(null, items[0..count].ptr, count);
}

/// Builds the `v` reply of `GetProperty`.
fn propertyReply(parameters: *glib.Variant) *glib.Variant {
    const requested = parameters.getChildValue(1);
    defer requested.unref();
    const value = menuProperty(std.mem.span(glib.Variant.getString(requested, null))) orelse glib.Variant.newString("");
    return glib.Variant.newVariant(value);
}

/// Answers the DBusMenu properties.
fn onMenuProperty(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, property: [*:0]const u8, error_out: **glib.Error, _: ?*anyopaque) callconv(.c) ?*glib.Variant {
    const name = std.mem.span(property);
    if (menuProperty(name)) |value| return value;
    return unknownProperty(error_out, name);
}

/// Reports an unknown property the way GDBus expects.
fn unknownProperty(error_out: **glib.Error, name: []const u8) ?*glib.Variant {
    error_out.* = glib.Error.newLiteral(gio.DBusError.quark(), @backingInt(gio.DBusError.unknown_property), "Unknown property");
    std.debug.print("Unknown tray property: {s}\n", .{name});
    return null;
}

/// Returns a static DBusMenu property value.
fn menuProperty(name: []const u8) ?*glib.Variant {
    if (std.mem.eql(u8, name, "Version")) return glib.Variant.newUint32(3);
    if (std.mem.eql(u8, name, "TextDirection")) return glib.Variant.newString("ltr");
    if (std.mem.eql(u8, name, "Status")) return glib.Variant.newString("normal");
    if (std.mem.eql(u8, name, "IconThemePath")) return glib.Variant.newArray(glib.VariantType.checked("s"), null, 0);
    return null;
}

/// Reads a nested integer parameter defensively.
fn childInt(parameters: *glib.Variant, index: usize) i32 {
    if (parameters.nChildren() <= index) return 0;
    const value = parameters.getChildValue(index);
    defer value.unref();
    return value.getInt32();
}

/// Builds the `(revision, root item)` reply of `GetLayout`.
fn layout(id: i32) *glib.Variant {
    const root: u32 = if (id == menu_show or id == menu_quit) @intCast(id) else menu_root;
    var builder: glib.VariantBuilder = undefined;
    glib.VariantBuilder.init(&builder, glib.VariantType.checked("(u(ia{sv}av))"));
    glib.VariantBuilder.add(&builder, "u", @as(u32, 0));
    glib.VariantBuilder.addValue(&builder, node(root));
    return glib.VariantBuilder.end(&builder);
}

/// Builds one layout node, recursing into children.
fn node(id: u32) *glib.Variant {
    var builder: glib.VariantBuilder = undefined;
    glib.VariantBuilder.init(&builder, glib.VariantType.checked("(ia{sv}av)"));
    glib.VariantBuilder.add(&builder, "i", @as(i32, @intCast(id)));
    glib.VariantBuilder.addValue(&builder, itemProps(id));
    glib.VariantBuilder.open(&builder, glib.VariantType.checked("av"));
    if (id == menu_root) {
        glib.VariantBuilder.addValue(&builder, glib.Variant.newVariant(node(menu_show)));
        glib.VariantBuilder.addValue(&builder, glib.Variant.newVariant(node(menu_quit)));
    }
    glib.VariantBuilder.close(&builder);
    return glib.VariantBuilder.end(&builder);
}

/// Returns the DBusMenu properties of one node.
fn itemProps(id: u32) *glib.Variant {
    var builder: glib.VariantBuilder = undefined;
    glib.VariantBuilder.init(&builder, glib.VariantType.checked("a{sv}"));
    if (id == menu_root) {
        glib.VariantBuilder.add(&builder, "{sv}", "children-display", glib.Variant.newString("submenu"));
    } else {
        glib.VariantBuilder.add(&builder, "{sv}", "label", glib.Variant.newString(label(id)));
    }
    return glib.VariantBuilder.end(&builder);
}

/// Returns the translated label of one node.
fn label(id: u32) [:0]const u8 {
    return if (id == menu_quit) i18n._("Quit") else i18n._("Show Window");
}

/// Runs the `clicked` events carried by `Event` or `EventGroup`.
fn handle(self: *Tray, parameters: *glib.Variant, group: bool) void {
    if (!group) {
        const event = parameters.getChildValue(1);
        defer event.unref();
        click(self, childInt(parameters, 0), glib.Variant.getString(event, null));
        return;
    }
    const events = parameters.getChildValue(0);
    defer events.unref();
    for (0..events.nChildren()) |index| {
        const event = events.getChildValue(index);
        defer event.unref();
        const id = event.getChildValue(0);
        defer id.unref();
        const name = event.getChildValue(1);
        defer name.unref();
        click(self, id.getInt32(), glib.Variant.getString(name, null));
    }
}

/// Runs one menu action when the event is a click.
fn click(self: *Tray, id: i32, event: [*:0]const u8) void {
    if (!std.mem.eql(u8, std.mem.span(event), "clicked")) return;
    if (id == menu_quit) {
        self.handlers.quit(self.handlers.context);
    } else if (id == menu_show) {
        self.handlers.show(self.handlers.context);
    }
}
