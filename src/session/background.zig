//! Background portal client (`org.freedesktop.portal.Background`). Only the
//! Flatpak build is listed by GNOME's `org.freedesktop.background.Monitor`.
const std = @import("std");
const build_options = @import("build_options");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const i18n = @import("../i18n.zig");

const allocator = std.heap.page_allocator;

/// The monitor only tracks Flatpak instances; non-sandbox builds never show up.
pub const supported = build_options.flatpak;

/// Set while the portal allows background running and the switch is on.
pub var active = false;

const portal_name = "org.freedesktop.portal.Desktop";
const portal_path = "/org/freedesktop/portal/desktop";
const background_interface = "org.freedesktop.portal.Background";
const request_interface = "org.freedesktop.portal.Request";
const handle_token = "dsh_adw_background";

/// Outcome of the portal's `Response` signal, pure for unit testing.
const Outcome = enum {
    /// The portal granted background running.
    allowed,
    /// The portal refused or cancelled the request.
    denied,
    /// The payload did not describe a background permission outcome.
    other,
};

/// Reads `(ua{sv})` from a portal `Response` signal.
fn parseResponse(parameters: *glib.Variant) Outcome {
    if (parameters.nChildren() < 2) return .other;
    const code = parameters.getChildValue(0);
    defer code.unref();
    if (code.getUint32() != 0) return .denied;
    const results = parameters.getChildValue(1);
    defer results.unref();
    const flag = results.lookupValue("background", glib.VariantType.checked("b"));
    if (@intFromPtr(flag) == 0) return .other;
    defer flag.unref();
    return if (flag.getBoolean() != 0) .allowed else .denied;
}

/// Builds the request object path for our bus name and fixed handle token.
fn requestPath(allocator_: std.mem.Allocator, unique_name: []const u8) ![:0]u8 {
    const sender = if (unique_name.len > 0 and unique_name[0] == ':') unique_name[1..] else unique_name;
    const clean = try allocator_.dupeSentinel(u8, sender, 0);
    defer allocator_.free(clean);
    for (clean) |*ch| {
        if (ch.* == '.') ch.* = '_';
    }
    return std.fmt.allocPrintSentinel(allocator_, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ clean, handle_token }, 0);
}

/// Callbacks invoked on the main loop when `RequestBackground` finishes.
pub const Handlers = struct {
    /// Caller state passed to `answered`.
    context: *anyopaque,
    /// Called on the main loop with whether background permission was granted.
    answered: *const fn (*anyopaque, bool) void,
};

/// One in-flight `RequestBackground` call on its own session-bus connection.
pub const Session = struct {
    /// Private session-bus connection used for this portal exchange.
    connection: *gio.DBusConnection,
    /// Cancels the in-flight `RequestBackground` call on `stop`.
    cancellable: *gio.Cancellable,
    /// Signal subscription id for the pending `Response` signal.
    subscription: c_uint = 0,
    /// Object path whose `Response` signal resolves this request.
    expected_path: [:0]u8,
    /// Callback and context notified when `Response` arrives.
    handlers: Handlers,
    /// True until `callFinish` has run on the main loop.
    call_pending: bool = true,
    /// Set once `Response` has been delivered so late signals are ignored.
    answered: bool = false,
    /// Set by `stop` so in-flight callbacks do nothing further for the caller.
    stop_requested: bool = false,
    /// True while `onSignal` is executing, so teardown waits for it to return.
    in_signal: bool = false,

    /// Subscribes to `Response` first, then calls `RequestBackground` async.
    pub fn start(handlers: Handlers) !*Session {
        var err: ?*glib.Error = null;
        const address = gio.dbusAddressGetForBusSync(.session, null, &err) orelse {
            reportBackgroundError(err);
            return error.NoSessionBus;
        };
        defer glib.free(address);
        const connection = gio.DBusConnection.newForAddressSync(address, .{ .authentication_client = true, .message_bus_connection = true }, null, null, &err) orelse {
            reportBackgroundError(err);
            return error.NoSessionBus;
        };
        errdefer gobject.Object.unref(@ptrCast(@alignCast(connection)));

        const unique = gio.DBusConnection.getUniqueName(connection) orelse return error.NoBusName;
        const expected = try requestPath(allocator, std.mem.span(unique));
        errdefer allocator.free(expected);

        const self = allocator.create(Session) catch return error.OutOfMemory;
        self.* = .{
            .connection = connection,
            .cancellable = gio.Cancellable.new(),
            .expected_path = expected,
            .handlers = handlers,
        };
        self.subscribeResponse(expected.ptr);

        var builder: glib.VariantBuilder = undefined;
        glib.VariantBuilder.init(&builder, glib.VariantType.checked("a{sv}"));
        glib.VariantBuilder.add(&builder, "{sv}", "handle_token", glib.Variant.newString(handle_token));
        // Pass autostart=false explicitly: the portal touches autostart files even when unset.
        glib.VariantBuilder.add(&builder, "{sv}", "autostart", glib.Variant.newBoolean(0));
        const reason: [:0]const u8 = i18n._("Keep dsh-adw running in the background to keep the session open.");
        glib.VariantBuilder.add(&builder, "{sv}", "reason", glib.Variant.newString(reason.ptr));
        const options = glib.VariantBuilder.end(&builder);

        gio.DBusConnection.call(
            self.connection,
            portal_name,
            portal_path,
            background_interface,
            "RequestBackground",
            glib.Variant.new("(s@a{sv})", @as([*:0]const u8, ""), options),
            null,
            .{},
            30_000,
            self.cancellable,
            &onCallDone,
            self,
        );
        return self;
    }

    /// Subscribes to the portal `Response` signal for the request handle path.
    fn subscribeResponse(self: *Session, path: [*:0]const u8) void {
        self.subscription = gio.DBusConnection.signalSubscribe(
            self.connection,
            portal_name,
            request_interface,
            "Response",
            path,
            null,
            .{},
            &onSignal,
            self,
            null,
        );
    }

    /// Cancels a pending request and releases bus resources; safe inside callbacks.
    pub fn stop(self: *Session) void {
        if (self.stop_requested) return;
        self.stop_requested = true;
        if (self.subscription != 0) gio.DBusConnection.signalUnsubscribe(self.connection, self.subscription);
        self.subscription = 0;
        self.cancellable.cancel();
        if (self.in_signal or self.call_pending) {
            _ = glib.idleAddOnce(&teardownIdle, self);
        } else {
            self.teardown();
        }
    }

    /// Frees the session once neither its signal nor call callback is active.
    fn teardownIdle(context: ?*anyopaque) callconv(.c) void {
        const self: *Session = @ptrCast(@alignCast(context orelse return));
        if (self.in_signal or self.call_pending) {
            _ = glib.idleAddOnce(&teardownIdle, self);
            return;
        }
        self.teardown();
    }

    /// Unsubscribes and closes the private connection, which also cancels a
    /// still-unanswered portal request through the portal's peer-disconnect watch.
    fn teardown(self: *Session) void {
        if (self.subscription != 0) gio.DBusConnection.signalUnsubscribe(self.connection, self.subscription);
        if (gio.DBusConnection.isClosed(self.connection) == 0) _ = gio.DBusConnection.closeSync(self.connection, null, null);
        gobject.Object.unref(@ptrCast(@alignCast(self.cancellable)));
        gobject.Object.unref(@ptrCast(@alignCast(self.connection)));
        allocator.free(self.expected_path);
        allocator.destroy(self);
    }
};

/// Handles the async `RequestBackground` reply on the main loop.
fn onCallDone(_: ?*gobject.Object, res: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const self: *Session = @ptrCast(@alignCast(data orelse return));
    self.call_pending = false;
    var err: ?*glib.Error = null;
    const result = gio.DBusConnection.callFinish(self.connection, res, &err);
    if (self.stop_requested or self.answered) {
        if (err) |detail| detail.free();
        if (result) |reply| reply.unref();
        return;
    }
    const reply = result orelse {
        reportBackgroundError(err);
        self.answered = true;
        // Keep teardown deferred until this callback returns to the main loop.
        self.call_pending = true;
        defer self.call_pending = false;
        self.handlers.answered(self.handlers.context, false);
        return;
    };
    defer reply.unref();
    const handle = reply.getChildValue(0);
    defer handle.unref();
    const actual = handle.getString(null);
    if (!std.mem.eql(u8, std.mem.span(actual), self.expected_path)) {
        gio.DBusConnection.signalUnsubscribe(self.connection, self.subscription);
        self.subscription = 0;
        self.subscribeResponse(actual);
    }
}

/// Dispatches the portal's `Response` signal once.
fn onSignal(_: *gio.DBusConnection, _: ?[*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, _: [*:0]const u8, parameters: *glib.Variant, data: ?*anyopaque) callconv(.c) void {
    const self: *Session = @ptrCast(@alignCast(data orelse return));
    if (self.answered or self.stop_requested) return;
    self.answered = true;
    const outcome = parseResponse(parameters);
    self.in_signal = true;
    defer self.in_signal = false;
    self.handlers.answered(self.handlers.context, outcome == .allowed);
}

/// Logs a failed portal call before the request is abandoned.
fn reportBackgroundError(err: ?*glib.Error) void {
    if (err) |detail| {
        defer detail.free();
        std.debug.print("Background portal request failed: {s}\n", .{detail.f_message orelse "unknown error"});
    }
}

test "requestPath builds a sanitized request object path" {
    const path = try requestPath(std.testing.allocator, ":1.234");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("/org/freedesktop/portal/desktop/request/1_234/dsh_adw_background", path);
}

test "parseResponse treats missing background flag on success as other" {
    var builder: glib.VariantBuilder = undefined;
    glib.VariantBuilder.init(&builder, glib.VariantType.checked("(ua{sv})"));
    glib.VariantBuilder.add(&builder, "u", @as(u32, 0));
    glib.VariantBuilder.open(&builder, glib.VariantType.checked("a{sv}"));
    glib.VariantBuilder.close(&builder);
    const payload = glib.VariantBuilder.end(&builder);
    defer payload.unref();
    try std.testing.expectEqual(Outcome.other, parseResponse(payload));
}

test "parseResponse reads the background flag only on success" {
    try std.testing.expectEqual(Outcome.allowed, responsePayload(0, true));
    try std.testing.expectEqual(Outcome.denied, responsePayload(0, false));
    try std.testing.expectEqual(Outcome.denied, responsePayload(2, true));
}

/// Builds a `(ua{sv})` response payload and parses it.
fn responsePayload(code: u32, allowed: bool) Outcome {
    var builder: glib.VariantBuilder = undefined;
    glib.VariantBuilder.init(&builder, glib.VariantType.checked("(ua{sv})"));
    glib.VariantBuilder.add(&builder, "u", code);
    glib.VariantBuilder.open(&builder, glib.VariantType.checked("a{sv}"));
    glib.VariantBuilder.add(&builder, "{sv}", "background", glib.Variant.newBoolean(if (allowed) 1 else 0));
    glib.VariantBuilder.close(&builder);
    const payload = glib.VariantBuilder.end(&builder);
    defer payload.unref();
    return parseResponse(payload);
}
