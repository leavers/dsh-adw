const std = @import("std");

/// Components of a `dsh web` URL that the connection flow needs.
pub const Parsed = struct {
    /// The URL with `http://` added when the user typed no scheme.
    full: [:0]u8,
    /// The URL without the launch token, safe to persist in settings.
    clean: [:0]u8,
    /// Host and port formatted as the audience that `dsh web` binds cookies to.
    authority: [:0]u8,
    /// Bare host name, which is what a cookie is scoped to.
    host: [:0]u8,
    /// Whether the URL uses TLS.
    secure: bool,
    /// Whether the URL carries a `token` query parameter.
    has_token: bool,
};

/// Frees every allocation of a parsed URL.
pub fn deinit(allocator: std.mem.Allocator, parsed: Parsed) void {
    allocator.free(parsed.full);
    allocator.free(parsed.clean);
    allocator.free(parsed.authority);
    allocator.free(parsed.host);
}

/// Returns whether a string is an absolute HTTP or HTTPS URL.
pub fn isHttp(value: []const u8) bool {
    return startsWithScheme(value, "http://") or startsWithScheme(value, "https://");
}

/// Longest address the entry row accepts.
const max_address = 2048;

/// Returns whether a string is an address that `parse` accepts.
pub fn isValid(raw: []const u8) bool {
    var buffer: [max_address]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const full = absoluteOf(fixed.allocator(), raw) catch return false;
    return uriOf(full) != null;
}

/// Scheme assumed for an address typed without one, as in `localhost:3080`.
const assumed_scheme = "http://";

/// Returns whether the text starts with an explicit `<scheme>://`.
fn hasScheme(text: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return false;
    return std.mem.startsWith(u8, text[colon..], "://");
}

/// Returns `raw` trimmed, with `http://` in front when it carries no scheme.
fn absoluteOf(allocator: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (hasScheme(text)) return allocator.dupe(u8, text);
    return std.mem.concat(allocator, u8, &.{ assumed_scheme, text });
}

/// Parses the absolute HTTP or HTTPS URL that `parse` and `isValid` accept.
fn uriOf(raw: []const u8) ?std.Uri {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    // An address holds no whitespace, so a phrase such as "not a url" is not one.
    if (std.mem.indexOfAny(u8, text, " \t\r\n") != null) return null;
    const uri = std.Uri.parse(text) catch return null;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!secure and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    if (uri.host == null or uri.host.?.isEmpty()) return null;
    return uri;
}

/// Returns whether a string starts with a scheme, ignoring letter case.
fn startsWithScheme(value: []const u8, scheme: []const u8) bool {
    if (value.len < scheme.len) return false;
    return std.ascii.eqlIgnoreCase(value[0..scheme.len], scheme);
}

/// Returns whether a query string carries a `token` parameter.
fn hasToken(query: []const u8) bool {
    var parameters = std.mem.splitScalar(u8, query, '&');
    while (parameters.next()) |parameter| {
        if (std.mem.startsWith(u8, parameter, "token=")) return true;
    }
    return false;
}

/// Returns the port that the scheme omits from an authority.
fn defaultPort(secure: bool) u16 {
    return if (secure) 443 else 80;
}

/// Formats `host[:port]`, dropping the port that the scheme implies.
fn formatHostPort(allocator: std.mem.Allocator, uri: std.Uri, secure: bool) ![:0]u8 {
    const host = uri.host.?.percent_encoded;
    const port = uri.port orelse return std.fmt.allocPrintSentinel(allocator, "{s}", .{host}, 0);
    if (port == defaultPort(secure)) return std.fmt.allocPrintSentinel(allocator, "{s}", .{host}, 0);
    return std.fmt.allocPrintSentinel(allocator, "{s}:{d}", .{ host, port }, 0);
}

/// Formats the bare host name of a URI.
fn formatHost(allocator: std.mem.Allocator, uri: std.Uri) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{uri.host.?.percent_encoded}, 0);
}

/// Formats the audience that `dsh web` binds a session cookie to.
fn formatAuthority(allocator: std.mem.Allocator, uri: std.Uri, secure: bool) ![:0]u8 {
    const host_port = try formatHostPort(allocator, uri, secure);
    defer allocator.free(host_port);
    if (!secure) return std.fmt.allocPrintSentinel(allocator, "{s}", .{host_port}, 0);
    return std.fmt.allocPrintSentinel(allocator, "https://{s}", .{host_port}, 0);
}

/// Formats the URL without its query string.
fn formatClean(allocator: std.mem.Allocator, uri: std.Uri, secure: bool) ![:0]u8 {
    const host_port = try formatHostPort(allocator, uri, secure);
    defer allocator.free(host_port);
    const scheme = if (secure) "https" else "http";
    const path: []const u8 = if (uri.path.isEmpty()) "/" else uri.path.percent_encoded;
    return std.fmt.allocPrintSentinel(allocator, "{s}://{s}{s}", .{ scheme, host_port, path }, 0);
}

/// Parses a `dsh web` URL into the components the connection flow uses.
pub fn parse(allocator: std.mem.Allocator, raw: []const u8) !Parsed {
    const absolute = try absoluteOf(allocator, raw);
    defer allocator.free(absolute);
    const uri = uriOf(absolute) orelse return error.InvalidUrl;
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");

    const token = if (uri.query) |query| hasToken(query.percent_encoded) else false;
    const full = try std.fmt.allocPrintSentinel(allocator, "{s}", .{absolute}, 0);
    errdefer allocator.free(full);
    const clean = try formatClean(allocator, uri, secure);
    errdefer allocator.free(clean);
    return .{
        .full = full,
        .clean = clean,
        .authority = try formatAuthority(allocator, uri, secure),
        .host = try formatHost(allocator, uri),
        .secure = secure,
        .has_token = token,
    };
}

test "isHttp accepts only http and https" {
    try std.testing.expect(isHttp("http://127.0.0.1:3080/"));
    try std.testing.expect(isHttp("HTTPS://example.com"));
    try std.testing.expect(!isHttp("ftp://example.com"));
    try std.testing.expect(!isHttp("example.com"));
}

test "isValid matches what parse accepts" {
    try std.testing.expect(isValid("http://127.0.0.1:3080/?token=abc"));
    try std.testing.expect(isValid(" https://dsh.example.com/\n"));
    try std.testing.expect(isValid("localhost:3080"));
    try std.testing.expect(isValid("127.0.0.1:3080/?token=abc"));
    try std.testing.expect(isValid("dsh.example.com/harness/"));
    try std.testing.expect(isValid("localhost:3080/?next=://example.com"));
    try std.testing.expect(!isValid(""));
    try std.testing.expect(!isValid("http://"));
    try std.testing.expect(!isValid("http:///path"));
    try std.testing.expect(!isValid("file:///etc/passwd"));
    try std.testing.expect(!isValid("ftp://example.com"));
    try std.testing.expect(!isValid("abc:def"));
    try std.testing.expect(!isValid("not a url"));
}

test "parse assumes http for an address without a scheme" {
    const parsed = try parse(std.testing.allocator, " localhost:3080/?token=abc\n");
    defer deinit(std.testing.allocator, parsed);

    try std.testing.expectEqualStrings("http://localhost:3080/?token=abc", parsed.full);
    try std.testing.expectEqualStrings("http://localhost:3080/", parsed.clean);
    try std.testing.expectEqualStrings("localhost:3080", parsed.authority);
    try std.testing.expectEqualStrings("localhost", parsed.host);
    try std.testing.expect(parsed.has_token);
    try std.testing.expect(!parsed.secure);
}

test "parse strips the launch token and port defaults" {
    const parsed = try parse(std.testing.allocator, " http://127.0.0.1:3080/?token=abc\n");
    defer deinit(std.testing.allocator, parsed);

    try std.testing.expectEqualStrings("http://127.0.0.1:3080/", parsed.clean);
    try std.testing.expectEqualStrings("127.0.0.1:3080", parsed.authority);
    try std.testing.expectEqualStrings("127.0.0.1", parsed.host);
    try std.testing.expectEqualStrings("http://127.0.0.1:3080/?token=abc", parsed.full);
    try std.testing.expect(parsed.has_token);
    try std.testing.expect(!parsed.secure);
}

test "parse keeps paths and TLS origins" {
    const parsed = try parse(std.testing.allocator, "https://dsh.example.com/harness/?token=abc&next=%2F");
    defer deinit(std.testing.allocator, parsed);

    try std.testing.expectEqualStrings("https://dsh.example.com/harness/", parsed.clean);
    try std.testing.expectEqualStrings("https://dsh.example.com", parsed.authority);
    try std.testing.expect(parsed.secure);
}

test "parse rejects other schemes and missing hosts" {
    try std.testing.expectError(error.InvalidUrl, parse(std.testing.allocator, "file:///etc/passwd"));
    try std.testing.expectError(error.InvalidUrl, parse(std.testing.allocator, "http:///path"));
    try std.testing.expectError(error.InvalidUrl, parse(std.testing.allocator, "not a url"));
}

test "parse omits default ports from the authority" {
    const plain = try parse(std.testing.allocator, "http://localhost:80/");
    defer deinit(std.testing.allocator, plain);
    try std.testing.expectEqualStrings("localhost", plain.authority);

    const secure = try parse(std.testing.allocator, "https://localhost:443/");
    defer deinit(std.testing.allocator, secure);
    try std.testing.expectEqualStrings("https://localhost", secure.authority);
}
