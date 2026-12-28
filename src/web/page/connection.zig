//! Pure connection state transitions, snapshot serialization, and session cookie matching.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const auth = @import("../../connect/cookie.zig");
const coordinator = @import("../../session/coordinator.zig");
const probe = @import("../../connect/probe.zig");
const url = @import("../../connect/url.zig");
const watch = @import("../../session/watch.zig");
const permission_store = @import("../../shared/permission_store.zig");
const permissions = @import("../permissions.zig");
const webkit = @import("webkit_abi");
const allocator = std.heap.page_allocator;

const Load = @import("../../session/load.zig").Load;

/// States exposed to the selected tab's connection banner.
pub const Connection = enum(c_uint) {
    /// No banner, also used for ordinary pages.
    online,
    /// Waiting for the connection worker, which may start a new generation.
    connecting,
    /// Waiting for WebKit to store a cookie for one specific generation.
    authorizing,
    /// A local service is unreachable or its process exited.
    offline,
    /// Another service occupies the address.
    changed,
    /// Credentials are required before loading.
    auth,
    /// A manual address challenged the anonymous monitor, not the WebKit session.
    challenge,
    /// A live owned child failed its liveness probes.
    unresponsive,
    /// A manual recheck failed too, so offer the chooser.
    still_unresponsive,
    /// A different generation is available for explicit reload.
    replaced,
    /// A connection or cookie operation failed.
    failed,
    /// A network retry failed. A subsequent healthy probe can dismiss it.
    retry_failed,
    /// WebKit failed to load the bound remote document.
    remote,

    /// A later anonymous success cannot rebind a revoked home.
    pub fn revokeScope(self: Connection, controller: *permissions.Controller) void {
        switch (self) {
            .offline, .changed, .auth, .challenge, .replaced => controller.setScope("", "", ""),
            else => {},
        }
    }

    /// Both phases prevent another click until the attempt ends.
    pub fn busy(self: Connection) bool {
        return self == .connecting or self == .authorizing;
    }
};

/// Adoption publishes a replacement before the requesting job returns its Link.
pub fn observedConnection(previous: Connection, status: watch.State) Connection {
    if (previous.busy() and status != .offline and status != .exited and status != .changed and
        !(status == .replaced and previous == .authorizing)) return previous;
    if (status == .online and (previous == .failed or previous == .auth or previous == .changed)) return previous;
    if (status == .unresponsive and previous == .still_unresponsive) return previous;
    return switch (status) {
        .revoked => previous,
        .online => .online,
        .offline, .exited => .offline,
        .changed => .changed,
        .auth => .auth,
        .unresponsive => .unresponsive,
        .replaced, .updated => .replaced,
        .verify => previous,
    };
}

/// Use the monitor's loopback and service-path rules for remote failure handling.
pub fn isLocal(uri: []const u8) bool {
    const key = probe.normalize(allocator, uri) catch return false;
    allocator.free(key);
    return true;
}

/// Never navigate a restored tab or a pending cookie to a retired process.
pub fn currentGeneration(target: *const coordinator.Target) bool {
    if (target.source == .manual or target.source == .attached or target.listener.inode != 0) return true;
    const live = coordinator.live(target.source) orelse return false;
    return live.generation == target.generation and std.mem.eql(u8, live.uri, target.uri);
}

/// Compares normalized origins, including the scheme and effective port.
pub fn sameOrigin(clean: []const u8, uri: []const u8) bool {
    const origin = (permission_store.normalizeOrigin(allocator, clean) catch null) orelse return false;
    defer allocator.free(origin);
    const actual = (permission_store.normalizeOrigin(allocator, uri) catch null) orelse return false;
    defer allocator.free(actual);
    return std.mem.eql(u8, origin, actual);
}

/// WebKit already limits load-failed to the main frame. Match the service path too.
pub fn offersRetry(clean: []const u8, failing: []const u8, failure: *const glib.Error) bool {
    if (failure.f_domain == webkit.webkit_policy_error_quark() or failure.f_domain == gio.TlsError.quark() or
        failure.matches(webkit.webkit_network_error_quark(), webkit.network_cancelled) != 0 or
        failure.matches(gio.ioErrorQuark(), @backingInt(gio.IOErrorEnum.cancelled)) != 0) return false;
    if (!sameOrigin(clean, failing)) return false;
    const target = std.Uri.parse(clean) catch return false;
    const document = std.Uri.parse(failing) catch return false;
    return std.mem.eql(u8, target.path.percent_encoded, document.path.percent_encoded);
}

/// Never copy a launch URL or a cookie into the closed-tab stack.
pub fn snapshot(binding: ?*const coordinator.Target, uri: [:0]const u8, scope: ?[:0]const u8) ?*glib.Variant {
    const target = binding orelse return (Load{ .uri = uri.ptr }).pack();
    if (!sameOrigin(target.uri, uri)) return (Load{ .uri = uri.ptr }).pack();
    const route = url.route(allocator, uri) catch return null;
    defer allocator.free(route);
    return (Load{
        .uri = route.ptr,
        .source = @backingInt(target.source),
        .generation = target.generation,
        .binding = target.binding,
        .listener = target.listener,
        .revoked = @intFromBool(target.revoked),
        .clean = target.uri.ptr,
        .scope = if (target.revoked) "" else switch (target.source) {
            .manual, .attached => "",
            .user, .builtin => if (currentGeneration(target)) scope orelse "" else "",
        },
    }).pack();
}

/// WebKit filters cookies by URI, but cookie domains do not distinguish ports.
pub fn sessionPair(clean: [:0]const u8, list: ?*glib.List) !?[]u8 {
    var node = list orelse return null;
    const parsed = try url.parse(allocator, clean);
    defer url.deinit(allocator, parsed);
    const name = try auth.cookieName(allocator, parsed.authority);
    defer allocator.free(name);
    const uri = glib.Uri.parse(clean, .{ .encoded_path = true }, null) orelse return error.InvalidUrl;
    defer uri.unref();
    while (true) : (node = node.f_next orelse break) {
        const cookie: *webkit.Cookie = @ptrCast(node.f_data.?);
        if (!std.mem.eql(u8, name, std.mem.span(webkit.soup_cookie_get_name(cookie)))) continue;
        if (!cookie.appliesTo(uri)) continue;
        const value = std.mem.span(webkit.soup_cookie_get_value(cookie));
        if (value.len == 0 or std.mem.indexOfAny(u8, value, ";\r\n") != null) continue;
        return try std.fmt.allocPrint(allocator, "{s}={s}", .{ name, value });
    }
    return null;
}

test "restoring a dsh tab keeps its target and route without replaying the launch token" {
    const target = try coordinator.Target.init(.attached, 17, "https://example.org/dsh/");
    defer target.deinit();
    const saved = snapshot(&target, "https://EXAMPLE.org:443/dsh/page?token=secret&tab=2#id", "old home") orelse return error.MissingTab;
    defer saved.unref();
    const load = Load.unpack(saved);
    try std.testing.expectEqualStrings("https://EXAMPLE.org/dsh/page?tab=2#id", std.mem.span(load.uri));
    try std.testing.expectEqualStrings("https://example.org/dsh/", std.mem.span(load.clean));
    try std.testing.expectEqualStrings("", std.mem.span(load.set_cookie));
    try std.testing.expectEqualStrings("", std.mem.span(load.scope));
    try std.testing.expectEqual(@as(u64, 17), load.generation);
    try std.testing.expectEqual(@backingInt(coordinator.Source.attached), load.source);
}

test "unrelated navigation does not inherit the dsh target or permissions" {
    const target = try coordinator.Target.init(.builtin, 12, "http://127.0.0.1:13080/");
    defer target.deinit();
    const saved = snapshot(&target, "http://127.0.0.1:13081/", "http://127.0.0.1:13080\nhome\nlabel").?;
    defer saved.unref();
    const load = Load.unpack(saved);
    try std.testing.expectEqualStrings("", std.mem.span(load.clean));
    try std.testing.expectEqualStrings("", std.mem.span(load.scope));
}

test "only a matching document network failure merits remote retry" {
    const target = "https://example.org/dsh/";
    const failure = glib.Error.newLiteral(webkit.webkit_network_error_quark(), 300, "transport");
    defer failure.free();
    try std.testing.expect(offersRetry(target, "https://example.org/dsh/?token=abc", failure));
    try std.testing.expect(!offersRetry(target, "https://example.org/other", failure));
    try std.testing.expect(!offersRetry(target, "https://example.org:444/dsh/", failure));
    const cancelled = glib.Error.newLiteral(webkit.webkit_network_error_quark(), 302, "cancelled");
    defer cancelled.free();
    try std.testing.expect(!offersRetry(target, target, cancelled));
    const policy = glib.Error.newLiteral(webkit.webkit_policy_error_quark(), 102, "interrupted");
    defer policy.free();
    try std.testing.expect(!offersRetry(target, target, policy));
    const tls = glib.Error.newLiteral(gio.TlsError.quark(), 2, "bad certificate");
    defer tls.free();
    try std.testing.expect(!offersRetry(target, target, tls));
}

test "a changed service cancels pending work but a reconnect can adopt its replacement" {
    try std.testing.expectEqual(Connection.changed, observedConnection(.authorizing, .changed));
    try std.testing.expectEqual(Connection.changed, observedConnection(.connecting, .changed));
    try std.testing.expectEqual(Connection.changed, observedConnection(.changed, .online));
    try std.testing.expectEqual(Connection.offline, observedConnection(.authorizing, .exited));
    try std.testing.expectEqual(Connection.replaced, observedConnection(.authorizing, .replaced));
    try std.testing.expectEqual(Connection.connecting, observedConnection(.connecting, .replaced));
    try std.testing.expectEqual(Connection.auth, observedConnection(.auth, .online));
    try std.testing.expectEqual(Connection.online, observedConnection(.offline, .online));
    try std.testing.expectEqual(Connection.online, observedConnection(.retry_failed, .online));
    try std.testing.expectEqual(Connection.failed, observedConnection(.failed, .online));
    try std.testing.expectEqual(Connection.offline, observedConnection(.offline, .verify));
    try std.testing.expectEqual(Connection.unresponsive, observedConnection(.unresponsive, .verify));
}

test "a rebound owned target stays valid via its verified kernel listener" {
    var target = try coordinator.Target.init(.builtin, 12, "http://127.0.0.1:13080/");
    defer target.deinit();
    try std.testing.expect(!currentGeneration(&target));
    target.listener = .{ .pid = 1, .fd = 3, .inode = 99 };
    try std.testing.expect(currentGeneration(&target));
}

test "external offline revokes home even during authorization and recovery cannot reinstate it" {
    var controller: permissions.Controller = .{};
    defer controller.setScope("", "", "");
    controller.setScope("http://localhost:3080", "dsh-home:/old", "old");
    try std.testing.expect(controller.scope_key != null);
    const offline = observedConnection(.authorizing, .offline);
    offline.revokeScope(&controller);
    try std.testing.expect(controller.scope_key == null and controller.serializedScope() == null);
    observedConnection(offline, .online).revokeScope(&controller);
    try std.testing.expect(controller.scope_key == null);
}

test "a revoked binding without a listener stays revoked across a tab transfer and restore" {
    var target = try coordinator.Target.init(.attached, 71, "http://localhost:3080/");
    defer target.deinit();
    target.revoked = true;
    const moved = try target.clone();
    defer moved.deinit();
    const saved = snapshot(&moved, moved.uri, null).?;
    defer saved.unref();
    try std.testing.expect(Load.unpack(saved).revoked != 0);
}

test "manual and retired owned snapshots never carry home permissions" {
    for ([_]coordinator.Source{ .manual, .user, .builtin }) |source| {
        const target = try coordinator.Target.init(source, 71, "http://localhost:3080/");
        defer target.deinit();
        const saved = snapshot(&target, target.uri, "old home").?;
        defer saved.unref();
        try std.testing.expectEqualStrings("", std.mem.span(Load.unpack(saved).scope));
    }
}

test "Cookie.forOrigin retains path and lifetime and enforces HTTPS even without server Secure" {
    const target = "https://example.org/dsh/";
    const cookie = try webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Path=/dsh/; Max-Age=60");
    defer webkit.soup_cookie_free(cookie);
    const remaining = webkit.soup_cookie_get_expires(cookie).?.toUnix() - @divTrunc(glib.getRealTime(), 1_000_000);
    try std.testing.expect(remaining > 0 and remaining <= 60);
    for ([_][*:0]const u8{ "http://example.org/dsh/", "https://example.org/" }) |other| {
        const uri = glib.Uri.parse(other, .{}, null).?;
        defer uri.unref();
        try std.testing.expectEqual(0, webkit.soup_cookie_applies_to_uri(cookie, uri));
    }
    try std.testing.expectEqual(0, webkit.soup_cookie_domain_matches(cookie, "sub.example.org"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Domain=other.org"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Path=/other"));
    try std.testing.expectError(error.NoCookie, webkit.Cookie.forOrigin(target, "dsh-auth-x=test; Max-Age=0"));
}

test "sessionPair selects the exact authority and path and keeps a session cookie transient" {
    const name = try auth.cookieName(allocator, "https://example.org");
    defer allocator.free(name);
    const header = try std.fmt.allocPrintSentinel(allocator, "{s}=valid; Path=/dsh/", .{name}, 0);
    defer allocator.free(header);
    const cookie = try webkit.Cookie.forOrigin("https://example.org/dsh/", header);
    defer webkit.soup_cookie_free(cookie);
    try std.testing.expect(webkit.soup_cookie_get_expires(cookie) == null);
    var list: glib.List = .{ .f_data = cookie, .f_next = null, .f_prev = null };
    const pair = (try sessionPair("https://EXAMPLE.org:443/dsh/", &list)).?;
    defer allocator.free(pair);
    try std.testing.expectEqualStrings(header[0 .. name.len + "=valid".len], pair);
    try std.testing.expect(try sessionPair("https://example.org:444/dsh/", &list) == null);
    try std.testing.expect(try sessionPair("https://example.org/other", &list) == null);
}
