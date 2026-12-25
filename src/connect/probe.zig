//! Checks that a URL is a `dsh web` server worth opening, and returns the
//! cookie that a launch-token URL hands out.
const std = @import("std");
const gio = @import("gio");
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

/// Recognizes only unambiguous loopback addresses and normalizes default ports.
fn localUri(target: []const u8) ?std.Uri {
    if (std.mem.indexOfAny(u8, target, " \r\n\t\x00") != null) return null;
    var uri = std.Uri.parse(target) catch return null;
    const host = (uri.host orelse return null).percent_encoded;
    // std.Uri tolerates trailing text after ']' and non-decimal port spellings.
    const rest = target[uri.scheme.len + 3 ..];
    const authority = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    const start = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| at + 1 else 0;
    const suffix = authority[start + host.len ..];
    if (suffix.len != 0) {
        if (suffix[0] != ':' or uri.port == null) return null;
        for (suffix[1..]) |c| if (!std.ascii.isDigit(c)) return null;
    }
    const secure = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!secure and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) return null;
    uri.scheme = if (secure) "https" else "http";
    if (uri.port == 0) return null;
    if (uri.port == @as(u16, if (secure) 443 else 80)) uri.port = null;
    if (std.ascii.eqlIgnoreCase(host, "localhost")) {
        uri.host = .{ .percent_encoded = "localhost" };
    } else if (!std.mem.eql(u8, host, "[::1]")) {
        const ip = std.Io.net.Ip4Address.parse(host, 0) catch return null;
        if (ip.bytes[0] != 127) return null;
    }
    return uri;
}

/// Owned local probe key, including the service path but no credentials or query.
pub fn normalize(allocator: std.mem.Allocator, target: []const u8) ![:0]u8 {
    const uri = localUri(target) orelse return error.NotLocal;
    const clean = uri.fmt(.{ .scheme = true, .authority = true, .path = true });
    return std.fmt.allocPrintSentinel(allocator, "{f}", .{clean}, 0);
}

/// A refusal positively identifies an absent listener. Other I/O failures do not.
pub const Status = enum {
    /// Marked dsh frontend.
    healthy,
    /// Marked dsh authentication challenge.
    auth,
    /// An unexpected HTTP response.
    foreign,
    /// The transport explicitly refused the connection.
    refused,
    /// Timed out, cancelled or otherwise unavailable.
    offline,
};

/// Borrowed cancellation signal and optional shared deadline across a launch.
pub const Limits = struct {
    /// Cancellation is independent of the per-request Soup timer.
    cancel: ?*gio.Cancellable = null,
    /// Absolute monotonic time in microseconds. Ordinary probes use three seconds.
    deadline_us: ?i64 = null,

    /// Abort local work before starting another blocking step.
    pub fn checkActive(self: Limits) !void {
        if (self.cancel) |token| if (token.isCancelled() != 0) return error.Canceled;
        if (self.deadline_us) |deadline| if (glib.getMonotonicTime() >= deadline) return error.StartTimeout;
    }

    /// Start the single budget for spawning, reading stdout and authenticating.
    pub fn startup(cancel: *gio.Cancellable) Limits {
        return .{ .cancel = cancel, .deadline_us = glib.getMonotonicTime() + 20_000_000 };
    }
};

/// A cancellable one-shot liveness check for a worker thread.
pub fn check(allocator: std.mem.Allocator, target: [:0]const u8, cookie: ?[]const u8, limits: Limits) Status {
    const reply = request(allocator, target, cookie, limits) catch |err| return switch (err) {
        error.ConnectionRefused => .refused,
        else => .offline,
    };
    defer reply.deinit(allocator);
    return classify(reply);
}

/// Fetches a page with optional cookie header and returns `__DSH_BOOT__.release.version`.
pub fn fetchBootVersion(allocator: std.mem.Allocator, target: [:0]const u8, cookie: ?[]const u8, limits: Limits) ?[:0]u8 {
    const reply = request(allocator, target, cookie, limits) catch return null;
    defer reply.deinit(allocator);
    if (reply.status != 200) return null;
    return bootVersion(allocator, reply.body);
}

/// `release` sub-object inside `__DSH_BOOT__`.
const BootRelease = struct {
    /// Reported release version string.
    version: ?[]const u8 = null,
};

/// Minimal JSON view of the `__DSH_BOOT__` global.
const RawBoot = struct {
    /// Optional `release` object inside `__DSH_BOOT__`.
    release: ?BootRelease = null,
};

/// Incremental string/escape/brace state for scanning one JSON object literal.
const JsonScan = struct {
    /// Open-brace nesting depth.
    depth: usize = 0,
    /// Whether the cursor is inside a quoted string.
    in_string: bool = false,
    /// Whether the previous character inside a string was a backslash.
    escaped: bool = false,
};

/// Feeds one byte to the scanner and returns true at the matching closing brace.
/// Updates escape/in-string flags for a byte inside a JSON string literal.
fn scanStringByte(scan: *JsonScan, ch: u8) void {
    if (scan.escaped) scan.escaped = false else if (ch == '\\') scan.escaped = true else if (ch == '"') scan.in_string = false;
}

/// Feeds one byte to the scanner and returns true at the matching closing brace.
fn scanJsonByte(scan: *JsonScan, ch: u8) bool {
    if (scan.in_string) {
        scanStringByte(scan, ch);
        return false;
    }
    switch (ch) {
        '"' => scan.in_string = true,
        '{' => scan.depth += 1,
        '}' => {
            scan.depth -|= 1;
            return scan.depth == 0;
        },
        else => {},
    }
    return false;
}

/// Finds the closing brace of the JSON object starting at `body[open]` (`'{'`), skipping strings.
fn objectEnd(body: []const u8, open: usize) ?usize {
    var scan: JsonScan = .{};
    for (body[open..], 0..) |ch, idx| {
        if (scanJsonByte(&scan, ch)) return open + idx + 1;
    }
    return null;
}

/// Extracts `__DSH_BOOT__.release.version` from HTML and returns an owned copy.
pub fn bootVersion(allocator: std.mem.Allocator, body: []const u8) ?[:0]u8 {
    const marker = std.mem.indexOf(u8, body, "__DSH_BOOT__") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, body, marker, '{') orelse return null;
    const end = objectEnd(body, open) orelse return null;
    var parsed = std.json.parseFromSlice(RawBoot, allocator, body[open..end], .{ .ignore_unknown_fields = true }) catch return null;
    defer parsed.deinit();
    const version = (parsed.value.release orelse return null).version orelse return null;
    return cleanVersion(allocator, version);
}

/// Duplicates a plausible non-empty dsh version string, or returns null.
fn cleanVersion(allocator: std.mem.Allocator, version: []const u8) ?[:0]u8 {
    if (version.len == 0 or version.len > 95) return null;
    for (version) |ch| if (ch <= 0x20 or ch == 0x7f) return null;
    return allocator.dupeSentinel(u8, version, 0) catch null;
}

/// Parsed `name` and `version` fields from a `package.json` file.
const PackageInfo = struct {
    /// Package name, if present.
    name: ?[]const u8 = null,
    /// Package version, if present.
    version: ?[]const u8 = null,
};

/// Outcome of reading one directory's `package.json`.
const PackageMatch = union(enum) {
    /// Directory is the `@deepseek-ai/dsh` package with this version.
    found: [:0]u8,
    /// Directory is a different named package; stop walking upward.
    stop,
    /// No readable package manifest here; keep walking upward.
    absent,
};

/// Classifies one `package.json`: dsh version, unrelated package, or unparsable.
fn matchDshPackage(allocator: std.mem.Allocator, bytes: []const u8) PackageMatch {
    var parsed = std.json.parseFromSlice(PackageInfo, allocator, bytes, .{ .ignore_unknown_fields = true }) catch return .absent;
    defer parsed.deinit();
    const name = parsed.value.name orelse return .absent;
    if (!std.mem.eql(u8, name, "@deepseek-ai/dsh")) return .stop;
    const v = cleanVersion(allocator, parsed.value.version orelse return .stop) orelse return .stop;
    return .{ .found = v };
}

/// Walks up from `start_dir` to read the enclosing `@deepseek-ai/dsh` package version.
pub fn packageDshVersion(allocator: std.mem.Allocator, start_dir: []const u8) ?[:0]u8 {
    if (start_dir.len == 0 or start_dir[0] != '/') return null;
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    var dir: []const u8 = start_dir;
    var steps: usize = 0;
    while (steps < 32) : (steps += 1) {
        const path = std.fmt.allocPrint(allocator, "{s}/package.json", .{dir}) catch return null;
        const m: PackageMatch = blk: {
            defer allocator.free(path);
            const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024)) catch break :blk .absent;
            defer allocator.free(bytes);
            break :blk matchDshPackage(allocator, bytes);
        };
        switch (m) {
            .found => |v| return v,
            .stop => return null,
            .absent => {},
        }
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (parent.len == dir.len) return null;
        dir = parent;
    }
    return null;
}

/// Requests a bounded page, using a borrowed cancellation token.
fn request(allocator: std.mem.Allocator, target: [:0]const u8, cookie: ?[]const u8, limits: Limits) !soup.Response {
    const header = if (cookie) |pair| try allocator.dupeSentinel(u8, pair, 0) else null;
    defer if (header) |h| allocator.free(h);
    return soup.get(allocator, target, .{
        .timeout_ms = 3000,
        .max_bytes = 256 * 1024,
        .cookie = header,
        .cancel = limits.cancel,
        .deadline_us = limits.deadline_us,
        .direct = localUri(target) != null,
    });
}

/// Only a marked page or a dsh authentication challenge establishes liveness.
fn classify(reply: soup.Response) Status {
    if (reply.status == 401) {
        if (std.mem.indexOf(u8, reply.body, auth_marker) != null) return .auth;
        // dsh 0.3 serves an HTML login form instead of the plain-text challenge.
        if (std.mem.indexOf(u8, reply.body, "<title>Connect to this Host</title>") != null and
            std.mem.indexOf(u8, reply.body, "<div class=\"wordmark\">HARNESS</div>") != null) return .auth;
    }
    if (reply.status == 200 and std.mem.indexOf(u8, reply.body, title_marker) != null) return .healthy;
    return .foreign;
}

/// Probes `target`, optionally with a `Cookie` header. Blocking: run it on a
/// worker thread.
pub fn run(allocator: std.mem.Allocator, target: [:0]const u8, cookie: ?[]const u8, limits: Limits) Result {
    var reply = request(allocator, target, cookie, limits) catch return .{ .verdict = .offline };
    defer reply.deinit(allocator);
    const header = takeCookie(&reply);
    const verdict: Verdict = switch (classify(reply)) {
        .auth => .auth_required,
        .healthy => .ok,
        else => if (reply.status == 303 and header != null) .ok else .not_dsh_web,
    };
    return .{ .verdict = verdict, .set_cookie = header };
}

/// Exchanges a local launch token once, then verifies that the resulting cookie
/// opens the same root. The caller owns the raw Set-Cookie header on success.
pub fn verify(allocator: std.mem.Allocator, launch: [:0]const u8, limits: Limits) ![:0]u8 {
    const uri = localUri(launch) orelse return error.NotLocal;
    const query = (uri.query orelse return error.NoToken).percent_encoded;
    if (!std.mem.startsWith(u8, query, "token=") or query.len == "token=".len or
        std.mem.indexOfScalar(u8, query, '&') != null) return error.NoToken;
    if (uri.user != null or (!uri.path.isEmpty() and !std.mem.eql(u8, uri.path.percent_encoded, "/"))) return error.InvalidUrl;
    const root = try normalize(allocator, launch);
    defer allocator.free(root);
    const target = try std.fmt.allocPrintSentinel(allocator, "{s}?{s}", .{ root, query }, 0);
    defer allocator.free(target);
    var exchange = try request(allocator, target, null, limits);
    defer exchange.deinit(allocator);
    if (exchange.status != 303) return error.AuthenticationRequired;
    const header = takeCookie(&exchange) orelse return error.NoCookie;
    errdefer allocator.free(header);
    const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;
    const page = try request(allocator, root, header[0..end], limits);
    defer page.deinit(allocator);
    if (classify(page) != .healthy) return error.AuthenticationRequired;
    return header;
}

/// Transfers ownership only for a nonempty dsh session cookie.
fn takeCookie(reply: *soup.Response) ?[:0]u8 {
    const header = reply.set_cookie orelse return null;
    if (!std.mem.startsWith(u8, header, cookie_prefix) or cookieValue(header) == null) return null;
    const end = std.mem.indexOfScalar(u8, header, '=').?;
    if (end == cookie_prefix.len or std.mem.indexOfAny(u8, header[0..end], " \t,") != null) return null;
    reply.set_cookie = null;
    return header;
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

test "both dsh login challenges require authentication, generic 401 pages do not" {
    var legacy = "dsh web authentication required".*;
    var login = "<title>Connect to this Host</title><div class=\"wordmark\">HARNESS</div>".*;
    var reply: soup.Response = .{ .status = 401, .body = &legacy, .set_cookie = null };
    try std.testing.expectEqual(Status.auth, classify(reply));
    reply.body = &login;
    try std.testing.expectEqual(Status.auth, classify(reply));
    reply.body = login[0.."<title>Connect to this Host</title>".len];
    try std.testing.expectEqual(Status.foreign, classify(reply));
    reply.body = login["<title>Connect to this Host</title>".len..];
    try std.testing.expectEqual(Status.foreign, classify(reply));
    reply.status = 200;
    reply.body = &login;
    try std.testing.expectEqual(Status.foreign, classify(reply));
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
    const denied = run(allocator, plain, null, .{});
    defer denied.deinit(allocator);
    try std.testing.expectEqual(Verdict.auth_required, denied.verdict);

    const launch = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/?token={s}", .{token}, 0);
    defer allocator.free(launch);
    const granted = run(allocator, launch, null, .{});
    defer granted.deinit(allocator);
    try std.testing.expectEqual(Verdict.ok, granted.verdict);
    try std.testing.expect(granted.set_cookie != null);
}

test "live probe feeds the cookie back" {
    const token = liveToken() orelse return;
    const allocator = std.testing.allocator;
    const launch = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/?token={s}", .{token}, 0);
    defer allocator.free(launch);
    const granted = run(allocator, launch, null, .{});
    defer granted.deinit(allocator);
    const header = granted.set_cookie orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfScalar(u8, header, ';') orelse header.len;

    const plain = try std.fmt.allocPrintSentinel(allocator, "http://127.0.0.1:13099/", .{}, 0);
    defer allocator.free(plain);
    const cookie = try std.fmt.allocPrintSentinel(allocator, "{s}", .{header[0..end]}, 0);
    defer allocator.free(cookie);
    const accepted = run(allocator, plain, cookie, .{});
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

    const result = run(allocator, target, header, .{});
    defer result.deinit(allocator);
    try std.testing.expectEqual(Verdict.ok, result.verdict);
}

test "check distinguishes a refused connection from an offline server" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    var buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&buf, "http://{f}/", .{server.socket.address}, 0);
    server.deinit(std.testing.io);
    try std.testing.expectEqual(Status.refused, check(std.testing.allocator, target, null, .{}));
}

test "bootVersion and packageDshVersion read dsh release metadata safely" {
    const alloc = std.testing.allocator;
    const html = "<script>globalThis.__DSH_BOOT__ = {\"name\":\"a } \\\" b\",\"release\":{\"version\":\"0.4.0-alpha.1\"}};</script>";
    const v = bootVersion(alloc, html).?;
    defer alloc.free(v);
    try std.testing.expectEqualStrings("0.4.0-alpha.1", v);
    try std.testing.expect(bootVersion(alloc, "__DSH_BOOT__ = {release:{version:''}};") == null);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "node_modules/@deepseek-ai/dsh/lib/bin");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "package.json", .data = "{\"name\":\"outer\",\"version\":\"9.9.9\"}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/@deepseek-ai/dsh/package.json", .data = "{\"name\":\"@deepseek-ai/dsh\",\"version\":\"0.3.0-rc.5\"}" });
    const bin_path = try tmp.dir.realPathFileAlloc(std.testing.io, "node_modules/@deepseek-ai/dsh/lib/bin", alloc);
    defer alloc.free(bin_path);
    const found = packageDshVersion(alloc, bin_path).?;
    defer alloc.free(found);
    try std.testing.expectEqualStrings("0.3.0-rc.5", found);
    const lib_path = bin_path[0 .. bin_path.len - 4];
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "node_modules/@deepseek-ai/dsh/lib/package.json", .data = "{\"name\":\"other\",\"version\":\"1.0.0\"}" });
    try std.testing.expect(packageDshVersion(alloc, lib_path) == null);
}

test "get has a total deadline without a GTK main loop and does not cancel its caller" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&buf, "http://{f}/", .{server.socket.address}, 0);
    const cancel = gio.Cancellable.new();
    defer soup.g_object_unref(cancel);
    const options: soup.Options = .{ .timeout_ms = 75, .max_bytes = 32, .direct = true, .cancel = cancel };
    const start = glib.getMonotonicTime();
    try std.testing.expectError(error.TimedOut, soup.get(std.testing.allocator, target, options));
    try std.testing.expect(glib.getMonotonicTime() - start < 1_000_000);
    try std.testing.expectEqual(0, cancel.isCancelled());
    cancel.cancel();
    try std.testing.expectError(error.Cancelled, soup.get(std.testing.allocator, target, options));
}

/// Local HTTP transcript for deterministic probes without a running dsh instance.
pub const Exchange = struct {
    /// Expected request line.
    request: []const u8 = "GET / HTTP/1.1",
    /// Optional header required for this exchange.
    header: ?[]const u8 = null,
    /// Complete HTTP response, including headers.
    response: []const u8,

    /// Serve one connection per exchange in order.
    pub fn serve(server: *std.Io.net.Server, exchanges: []const Exchange) !void {
        const io = std.testing.io;
        for (exchanges) |exchange| {
            const client = try server.accept(io);
            defer client.close(io);
            var buf: [4096]u8 = undefined;
            var total: usize = 0;
            while (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") == null) {
                var data = [_][]u8{buf[total..]};
                const count = try client.read(io, &data);
                if (count == 0) return error.ShortRequest;
                total += count;
            }
            if (!std.mem.startsWith(u8, buf[0..total], exchange.request)) return error.WrongTarget;
            if (exchange.header) |header| {
                if (std.mem.indexOf(u8, buf[0..total], header) == null) return error.MissingHeader;
            }
            var writer = client.writer(io, &.{});
            try writer.interface.writeAll(exchange.response);
        }
    }
};

test "run caps a marked response even when it has no content length" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrintSentinel(&buf, "http://{f}/", .{server.socket.address}, 0);
    const response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness" ++ @as([256 * 1024]u8, @splat('x'));
    var fixture = try io.concurrent(Exchange.serve, .{ &server, &.{.{ .response = response }} });
    defer fixture.cancel(io) catch {};
    const result = run(std.testing.allocator, target, null, .{});
    defer result.deinit(std.testing.allocator);
    try fixture.await(io);
    try std.testing.expectEqual(Verdict.offline, result.verdict);
}

test "verify exchanges a launch token once and checks the cookie at the original root" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var buf: [64]u8 = undefined;
    const launch = try std.fmt.bufPrintSentinel(&buf, "http://{f}/?token=test", .{server.socket.address}, 0);
    const grant: Exchange = .{
        .request = "GET /?token=test HTTP/1.1",
        .response = "HTTP/1.1 303 See Other\r\nLocation: /wrong\r\nSet-Cookie: dsh-auth-x=v1.test; Path=/\r\nContent-Length: 0\r\n\r\n",
    };
    const success: Exchange = .{
        .header = "Cookie: dsh-auth-x=v1.test\r\n",
        .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness",
    };
    const denied: Exchange = .{ .response = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\ndsh web authentication required" };
    var fixture = try io.concurrent(Exchange.serve, .{ &server, &.{ grant, success, grant, denied } });
    defer fixture.cancel(io) catch {};
    const header = try verify(std.testing.allocator, launch, .{});
    defer std.testing.allocator.free(header);
    try std.testing.expectEqualStrings("dsh-auth-x=v1.test; Path=/", header);
    try std.testing.expectError(error.AuthenticationRequired, verify(std.testing.allocator, launch, .{}));
    try fixture.await(io);
}

test "get sends the catalog Accept header and applies the cap after decompression" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrintSentinel(&buf, "http://{f}/", .{server.socket.address}, 0);
    // gzip of 1024 'x' bytes.
    const gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\xab\xa8\x18\x05\xa3\x60\x14\x8c\x54\x00\x00\x63\xf0\xd7\x48\x00\x04\x00\x00";
    const catalog: Exchange = .{
        .header = "Accept: application/vnd.npm.install-v1+json\r\n",
        .response = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nConnection: close\r\n\r\n" ++ gzip,
    };
    var fixture = try io.concurrent(Exchange.serve, .{ &server, &.{ catalog, catalog } });
    defer fixture.cancel(io) catch {};
    var options: soup.Options = .{ .timeout_ms = 10000, .max_bytes = 1024, .accept = "application/vnd.npm.install-v1+json", .direct = true };
    const result = try soup.get(std.testing.allocator, url, options);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(1024, result.body.len);
    options.max_bytes -= 1;
    try std.testing.expectError(error.TooLarge, soup.get(std.testing.allocator, url, options));
    try fixture.await(io);
}

test "verify bounds both token and cookie requests by the supplied startup deadline" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    for ([_]bool{ false, true }) |grant_token| {
        var server = try address.listen(io, .{});
        defer server.deinit(io);
        var buf: [96]u8 = undefined;
        const launch = try std.fmt.bufPrintSentinel(&buf, "http://{f}/?token=test", .{server.socket.address}, 0);
        const grant: Exchange = .{
            .request = "GET /?token=test HTTP/1.1",
            .response = "HTTP/1.1 303 See Other\r\nSet-Cookie: dsh-auth-x=v1.test; Path=/\r\nContent-Length: 0\r\n\r\n",
        };
        const replies: []const Exchange = if (grant_token) &.{grant} else &.{};
        var fixture = try io.concurrent(Exchange.serve, .{ &server, replies });
        defer fixture.cancel(io) catch {};
        const start = glib.getMonotonicTime();
        try std.testing.expectError(error.TimedOut, verify(std.testing.allocator, launch, .{ .deadline_us = start + 200_000 }));
        try std.testing.expect(glib.getMonotonicTime() - start < 1_000_000);
        try fixture.cancel(io);
    }
}
