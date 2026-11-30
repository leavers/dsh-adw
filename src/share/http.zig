//! HTTP/1.1 head handling for the share relay: locate the head, read the
//! request target, and rewrite the headers that `dsh web` uses for trust.
const std = @import("std");

/// Longest head the relay accepts; a browser head is well under a kilobyte.
pub const max_head = 16 * 1024;

/// Returns the offset just past the blank line ending a request head.
pub fn headEnd(buffer: []const u8) ?usize {
    const index = std.mem.indexOf(u8, buffer, "\r\n\r\n") orelse return null;
    return index + 4;
}

/// Returns the request target of the head, path and query included.
pub fn requestTarget(head: []const u8) ?[]const u8 {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return null;
    var fields = std.mem.splitScalar(u8, head[0..line_end], ' ');
    _ = fields.next() orelse return null;
    return fields.next();
}

/// Returns the value of one query parameter, or null when it is absent.
pub fn queryParam(target: []const u8, name: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, target, '?') orelse return null;
    var parameters = std.mem.splitScalar(u8, target[start + 1 ..], '&');
    while (parameters.next()) |parameter| {
        const split = std.mem.indexOfScalar(u8, parameter, '=') orelse continue;
        if (std.mem.eql(u8, parameter[0..split], name)) return parameter[split + 1 ..];
    }
    return null;
}

/// Returns the value of one header, matched case-insensitively.
pub fn headerValue(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// Returns the value of one cookie in a `Cookie` header.
pub fn cookieValue(cookie_header: []const u8, name: []const u8) ?[]const u8 {
    var cookies = std.mem.splitScalar(u8, cookie_header, ';');
    while (cookies.next()) |cookie| {
        const trimmed = std.mem.trim(u8, cookie, " \t");
        const split = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        if (std.mem.eql(u8, trimmed[0..split], name)) return trimmed[split + 1 ..];
    }
    return null;
}

/// Rebuilds the head for `dsh web`: the request line is untouched, the headers
/// that reveal or authorize the visitor are replaced, and framing headers are
/// dropped because the relay closes each connection after one exchange.
pub fn rewrite(
    allocator: std.mem.Allocator,
    head: []const u8,
    upstream: []const u8,
    cookie_pair: []const u8,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return error.MalformedHead;
    try out.appendSlice(allocator, head[0..line_end]);
    try out.appendSlice(allocator, "\r\n");
    const origin = headerValue(head, "origin") != null;
    const upgrade = headerValue(head, "upgrade") != null;
    try copyHeaders(allocator, &out, head);
    try out.print(allocator, "Host: {s}\r\n", .{upstream});
    if (origin) try out.print(allocator, "Origin: http://{s}\r\n", .{upstream});
    try out.print(allocator, "Cookie: {s}\r\n", .{cookie_pair});
    // A websocket needs `Connection: upgrade`; everything else is answered on
    // this connection only, so the relay serves one exchange per socket.
    const connection = if (upgrade) "upgrade" else "close";
    try out.print(allocator, "Sec-Fetch-Site: same-origin\r\nConnection: {s}\r\n\r\n", .{connection});
    return out.toOwnedSlice(allocator);
}

/// Headers that the relay replaces or must not forward.
const replaced = [_][]const u8{ "host", "origin", "referer", "cookie", "sec-fetch-site", "connection", "keep-alive" };

/// Copies every header that `rewrite` does not replace.
fn copyHeaders(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), head: []const u8) !void {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (isReplaced(line[0..colon])) continue;
        try out.appendSlice(allocator, line);
        try out.appendSlice(allocator, "\r\n");
    }
}

/// Returns whether `rewrite` replaces or drops a header.
fn isReplaced(name: []const u8) bool {
    for (replaced) |candidate| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return true;
    }
    return false;
}

/// Builds the response that turns a share token into a session cookie.
pub fn redirect(allocator: std.mem.Allocator, location: []const u8, session_pair: []const u8) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 303 See Other\r\nLocation: {s}\r\nSet-Cookie: {s}; Path=/; HttpOnly; SameSite=Lax\r\n" ++
            "Cache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{ location, session_pair },
    );
}

/// Builds the response shown when neither a token nor a session is valid.
pub fn unauthorized(allocator: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 401 Unauthorized\r\nContent-Type: text/plain; charset=utf-8\r\n" ++
            "Content-Length: {d}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n{s}",
        .{ unauthorized_body.len, unauthorized_body },
    );
}

/// Body of the rejection page; it names the app so a visitor knows where the
/// link came from.
const unauthorized_body = "This share link is no longer valid. Ask for a new QR code.\n";

test "headEnd and requestTarget find the request line" {
    const head = "GET /?token=abc HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n\r\n";
    try std.testing.expectEqual(@as(usize, head.len), headEnd(head).?);
    try std.testing.expectEqualStrings("/?token=abc", requestTarget(head).?);
    try std.testing.expect(headEnd("GET / HTTP/1.1\r\n") == null);
}

test "queryParam and cookieValue read one value each" {
    try std.testing.expectEqualStrings("abc", queryParam("/?a=1&token=abc", "token").?);
    try std.testing.expect(queryParam("/?atoken=abc", "token") == null);
    try std.testing.expect(queryParam("/", "token") == null);
    try std.testing.expectEqualStrings("xyz", cookieValue("a=1; dsh-share=xyz", "dsh-share").?);
    try std.testing.expect(cookieValue("a=1", "dsh-share") == null);
}

test "rewrite replaces the trust headers and keeps the rest" {
    const head = "POST /api/x HTTP/1.1\r\nHost: 192.168.1.20:13180\r\nOrigin: http://192.168.1.20:13180\r\n" ++
        "Referer: http://192.168.1.20:13180/\r\nCookie: dsh-share=abc; other=1\r\n" ++
        "Sec-Fetch-Site: cross-site\r\nContent-Length: 2\r\n\r\n";
    const out = try rewrite(std.testing.allocator, head, "127.0.0.1:13080", "dsh-auth-k=v1.body.sig");
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "POST /api/x HTTP/1.1\r\n"));
    try std.testing.expectEqualStrings("127.0.0.1:13080", headerValue(out, "host").?);
    try std.testing.expectEqualStrings("http://127.0.0.1:13080", headerValue(out, "origin").?);
    try std.testing.expect(headerValue(out, "referer") == null);
    try std.testing.expectEqualStrings("dsh-auth-k=v1.body.sig", headerValue(out, "cookie").?);
    try std.testing.expectEqualStrings("same-origin", headerValue(out, "sec-fetch-site").?);
    try std.testing.expectEqualStrings("2", headerValue(out, "content-length").?);
    try std.testing.expectEqualStrings("close", headerValue(out, "connection").?);
}

test "rewrite omits Origin when the request had none" {
    const head = "GET / HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n\r\n";
    const out = try rewrite(std.testing.allocator, head, "127.0.0.1:13080", "dsh-auth-k=v");
    defer std.testing.allocator.free(out);
    try std.testing.expect(headerValue(out, "origin") == null);
}

test "redirect and unauthorized are complete responses" {
    const moved = try redirect(std.testing.allocator, "/", "dsh-share=abc");
    defer std.testing.allocator.free(moved);
    try std.testing.expect(std.mem.startsWith(u8, moved, "HTTP/1.1 303"));
    try std.testing.expect(std.mem.endsWith(u8, moved, "\r\n\r\n"));
    try std.testing.expectEqualStrings("dsh-share=abc; Path=/; HttpOnly; SameSite=Lax", headerValue(moved, "set-cookie").?);
    const denied = try unauthorized(std.testing.allocator);
    defer std.testing.allocator.free(denied);
    try std.testing.expect(std.mem.startsWith(u8, denied, "HTTP/1.1 401"));
    try std.testing.expect(std.mem.endsWith(u8, denied, unauthorized_body));
}

test "rewrite keeps a websocket upgrade open" {
    const head = "GET /api/remote.mux HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n" ++
        "Upgrade: websocket\r\nConnection: Upgrade\r\n\r\n";
    const out = try rewrite(std.testing.allocator, head, "127.0.0.1:13080", "dsh-auth-k=v");
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("upgrade", headerValue(out, "connection").?);
    try std.testing.expectEqualStrings("websocket", headerValue(out, "upgrade").?);
}
