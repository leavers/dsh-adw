//! Checks that a URL is a `dsh web` server worth opening, and returns the
//! cookie that a launch-token URL hands out.
const std = @import("std");
const glib = @import("glib");
const soup = @import("soup_abi");

/// What a probe request turned out to be.
pub const Verdict = enum {
    /// A `dsh web` server that accepts the request.
    ok,
    /// A `dsh web` server that asks for a token or a cookie.
    auth_required,
    /// Something else answered: another web server, a proxy error page, ...
    not_dsh_web,
    /// Nothing answered.
    offline,
};

/// The outcome of a probe, with the cookie a launch token produced.
pub const Result = struct {
    /// Classification of the probed endpoint.
    verdict: Verdict,
    /// Raw `Set-Cookie` header value, owned by the caller.
    set_cookie: ?[:0]u8 = null,

    /// Frees the captured cookie header.
    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        if (self.set_cookie) |value| allocator.free(value);
    }
};

/// Body marker of the `dsh web` frontend.
const title_marker = "DeepSeek Harness";
/// Body marker of the `dsh web` authentication rejection.
const auth_marker = "dsh web authentication required";

/// Probes `target`, optionally with a `Cookie` header. Blocking: run it on a
/// worker thread.
pub fn run(allocator: std.mem.Allocator, target: [:0]const u8, cookie: ?[]const u8) Result {
    const session = soup.soup_session_new();
    defer soup.g_object_unref(@ptrCast(session));
    // The probe talks to a local or user-named server; a slow one must not hang the app.
    soup.soup_session_set_timeout(session, 10);

    const message = soup.soup_message_new("GET", target) orelse return .{ .verdict = .offline };
    defer soup.g_object_unref(@ptrCast(message));
    soup.soup_message_set_flags(message, soup.no_redirect);
    if (cookie) |value| attachCookie(allocator, message, value);

    const body = soup.soup_session_send_and_read(session, message, null, null) orelse
        return .{ .verdict = .offline };
    defer soup.g_bytes_unref(body);

    const status = soup.soup_message_get_status(message);
    const headers = soup.soup_message_get_response_headers(message);
    const set_cookie = captureCookie(allocator, headers);
    errdefer if (set_cookie) |value| allocator.free(value);

    var length: usize = 0;
    const data = soup.g_bytes_get_data(body, &length);
    const text = if (data) |bytes| bytes[0..length] else "";

    const verdict: Verdict = if (status == 401 and std.mem.indexOf(u8, text, auth_marker) != null)
        .auth_required
    else if ((status == 200 and std.mem.indexOf(u8, text, title_marker) != null) or
        (status == 303 and set_cookie != null))
        .ok
    else
        .not_dsh_web;
    return .{ .verdict = verdict, .set_cookie = set_cookie };
}

/// Adds a `Cookie` request header.
fn attachCookie(allocator: std.mem.Allocator, message: *soup.Message, value: []const u8) void {
    const header = std.fmt.allocPrintSentinel(allocator, "{s}", .{value}, 0) catch return;
    defer allocator.free(header);
    soup.soup_message_headers_append(soup.soup_message_get_request_headers(message), "Cookie", header);
}

/// Copies the `Set-Cookie` header when it belongs to `dsh web`.
fn captureCookie(allocator: std.mem.Allocator, headers: *soup.MessageHeaders) ?[:0]u8 {
    const value = soup.soup_message_headers_get_one(headers, "Set-Cookie") orelse return null;
    const text = std.mem.span(value);
    if (!std.mem.startsWith(u8, text, cookie_prefix)) return null;
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{text}, 0) catch null;
}

/// Cookie name prefix used by `dsh web`.
const cookie_prefix = "dsh-auth-";

/// Reads the cookie value out of a `Set-Cookie` header.
pub fn cookieValue(header: []const u8) ?[]const u8 {
    const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;
    const pair = header[0..end];
    const separator = std.mem.indexOfScalar(u8, pair, '=') orelse return null;
    const value = pair[separator + 1 ..];
    return if (value.len == 0) null else value;
}

test "cookieValue reads the value before the attributes" {
    const header = "dsh-auth-abc=v1.body.sig; Max-Age=2592000; Path=/; HttpOnly; SameSite=Strict";
    try std.testing.expectEqualStrings("v1.body.sig", cookieValue(header).?);
    try std.testing.expectEqual(@as(?[]const u8, null), cookieValue("dsh-auth-abc="));
    try std.testing.expectEqual(@as(?[]const u8, null), cookieValue("no equals sign"));
}

test "cookieValue keeps a value with an equal sign" {
    try std.testing.expectEqualStrings("a=b", cookieValue("dsh-auth-x=a=b; Path=/").?);
}

/// Returns the token of a live test instance from the environment.
fn liveToken() ?[]const u8 {
    const raw = glib.getenv("DSH_TEST_TOKEN") orelse return null;
    return std.mem.span(raw);
}

test "live probe classifications" {
    const token = liveToken() orelse return;
    const allocator = std.testing.allocator;
    const plain = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/", .{}, 0);
    defer allocator.free(plain);
    const denied = run(allocator, plain, null);
    defer denied.deinit(allocator);
    try std.testing.expectEqual(Verdict.auth_required, denied.verdict);

    const launch = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/?token={s}", .{token}, 0);
    defer allocator.free(launch);
    const granted = run(allocator, launch, null);
    defer granted.deinit(allocator);
    try std.testing.expectEqual(Verdict.ok, granted.verdict);
    try std.testing.expect(granted.set_cookie != null);
}

test "live probe feeds the cookie back" {
    const token = liveToken() orelse return;
    const allocator = std.testing.allocator;
    const launch = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/?token={s}", .{token}, 0);
    defer allocator.free(launch);
    const granted = run(allocator, launch, null);
    defer granted.deinit(allocator);
    const header = granted.set_cookie orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;

    const plain = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/", .{}, 0);
    defer allocator.free(plain);
    const cookie = try std.fmt.allocPrintSentinel(allocator, "{s}", .{header[0..end]}, 0);
    defer allocator.free(cookie);
    const accepted = run(allocator, plain, cookie);
    defer accepted.deinit(allocator);
    try std.testing.expectEqual(Verdict.ok, accepted.verdict);
}

test "live minted cookie opens the default instance" {
    const port = glib.getenv("DSH_TEST_PORT") orelse return;
    const allocator = std.testing.allocator;
    const cookie = @import("cookie.zig");
    const user_dsh = @import("user_dsh.zig");

    const path = try user_dsh.credentialsPath(allocator);
    defer allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return error.TestUnexpectedResult;
    defer glib.free(contents);

    const authority = try std.fmt.allocPrintSentinel(allocator, "127.0.0.1:{s}", .{std.mem.span(port)}, 0);
    defer allocator.free(authority);
    const minted = try cookie.mint(allocator, contents[0..length], authority, @divTrunc(glib.getRealTime(), 1000));
    defer minted.deinit(allocator);

    const target = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:{s}/", .{std.mem.span(port)}, 0);
    defer allocator.free(target);
    const header = try std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0);
    defer allocator.free(header);

    const result = run(allocator, target, header);
    defer result.deinit(allocator);
    try std.testing.expectEqual(Verdict.ok, result.verdict);
}
