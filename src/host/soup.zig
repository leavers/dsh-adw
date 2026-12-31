//! Minimal libsoup 3 ABI used by the dsh web probe and runtime downloader.
/// Opaque `SoupSession` instance.
pub const Session = opaque {};
/// Opaque `SoupMessage` instance.
pub const Message = opaque {};
/// Opaque `SoupMessageHeaders` collection.
pub const MessageHeaders = opaque {};

/// Return the login response before following its redirect.
pub const no_redirect: c_uint = 1 << 1;

/// Creates a session with the default proxy resolver.
pub extern fn soup_session_new() *Session;
/// Creates a request message; the caller owns it.
pub extern fn soup_message_new(method: [*:0]const u8, uri: [*:0]const u8) ?*Message;
/// Sets `SoupMessageFlags` on the request.
pub extern fn soup_message_set_flags(message: *Message, flags: c_uint) void;
/// Returns the status code of a finished message.
pub extern fn soup_message_get_status(message: *Message) c_uint;
/// Returns the headers sent with the request.
pub extern fn soup_message_get_request_headers(message: *Message) *MessageHeaders;
/// Returns the headers received with the response.
pub extern fn soup_message_get_response_headers(message: *Message) *MessageHeaders;
/// Returns the first value of a header, or null when it is absent.
pub extern fn soup_message_headers_get_one(headers: *MessageHeaders, name: [*:0]const u8) ?[*:0]const u8;
/// Appends a header value to the request.
pub extern fn soup_message_headers_append(
    headers: *MessageHeaders,
    name: [*:0]const u8,
    value: [*:0]const u8,
) void;

/// Drops a reference to a GObject.
pub extern fn g_object_unref(object: *anyopaque) void;

const std = @import("std");

/// Returns the response stream after reading headers.
extern fn soup_session_send(session: *Session, message: *Message, cancel: *anyopaque, err: *?*anyopaque) ?*anyopaque;
/// A null resolver disables proxies for this session.
extern fn soup_session_set_proxy_resolver(session: *Session, resolver: ?*anyopaque) void;
/// Reads decoded bytes, returning zero at EOF or a negative count on error.
extern fn g_input_stream_read(stream: *anyopaque, buffer: [*]u8, count: usize, cancel: *anyopaque, err: ?*?*anyopaque) isize;
/// Frees a GError returned by a failed send.
extern fn g_error_free(err: *anyopaque) void;
/// Checks both the error domain and code.
extern fn g_error_matches(err: *anyopaque, domain: u32, code: c_int) c_int;
/// Domain for GIO transport errors.
extern fn g_io_error_quark() u32;
/// Maps errno to the corresponding GIO code.
extern fn g_io_error_from_errno(code: c_int) c_int;
/// Allocates a cancellation token for one request.
extern fn g_cancellable_new() *anyopaque;
/// Wakes outstanding I/O and the deadline thread.
extern fn g_cancellable_cancel(cancel: *anyopaque) void;
/// Monotonic clock in microseconds.
extern fn g_get_monotonic_time() i64;
/// Acquires a pollable descriptor until release_fd.
extern fn g_cancellable_get_fd(cancel: *anyopaque) c_int;
/// Drops one reference to a cancellation descriptor.
extern fn g_cancellable_release_fd(cancel: *anyopaque) void;
/// A null token is never cancelled.
extern fn g_cancellable_is_cancelled(cancel: ?*anyopaque) c_int;

/// Receives decoded byte counts while a response body is read.
pub const BytesCallback = *const fn (?*anyopaque, u64, ?u64) void;

/// Limits apply to the entire GET and its decoded response body.
pub const Options = struct {
    /// Deadline including connection establishment and body reads.
    timeout_ms: u32,
    /// Absolute monotonic deadline for a multi-step operation, overriding timeout_ms.
    deadline_us: ?i64 = null,
    /// Maximum decoded response length.
    max_bytes: usize,
    /// Optional Accept header for content negotiation.
    accept: ?[:0]const u8 = null,
    /// One Cookie header without attributes.
    cookie: ?[:0]const u8 = null,
    /// Borrowed GCancellable.
    cancel: ?*anyopaque = null,
    /// Loopback requests must never go through a configured proxy.
    direct: bool = false,
    /// Called after each decoded chunk with bytes read so far and Content-Length when known.
    on_bytes: ?BytesCallback = null,
    /// Opaque context passed to `on_bytes`.
    bytes_context: ?*anyopaque = null,
};

/// Owned response, including the first cookie header when present.
pub const Response = struct {
    /// HTTP status, including redirects returned verbatim.
    status: c_uint,
    /// Decoded response bytes.
    body: []u8,
    /// Raw first Set-Cookie value, including attributes.
    set_cookie: ?[:0]u8,

    /// Releases the response and any associated header.
    pub fn deinit(self: Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        if (self.set_cookie) |header| allocator.free(header);
    }
};

/// Soup's socket timeout restarts on progress. Watch the absolute deadline and
/// the caller's cancellation fd even when no main loop is running.
fn interrupt(cancel: *anyopaque, parent: ?*anyopaque, deadline: i64) void {
    var fds = [2]std.posix.pollfd{
        .{ .fd = g_cancellable_get_fd(cancel), .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = if (parent) |p| g_cancellable_get_fd(p) else -1, .events = std.posix.POLL.IN, .revents = 0 },
    };
    defer if (fds[0].fd >= 0) g_cancellable_release_fd(cancel);
    defer if (fds[1].fd >= 0) g_cancellable_release_fd(parent.?);
    while (fds[0].fd >= 0 and (parent == null or fds[1].fd >= 0)) {
        const left = deadline - g_get_monotonic_time();
        if (left <= 0) break;
        const timeout: std.posix.timespec = .{ .sec = @intCast(@divTrunc(left, 1_000_000)), .nsec = @intCast(@rem(left, 1_000_000) * 1000) };
        _ = std.posix.ppoll(&fds, &timeout, null) catch |err| switch (err) {
            error.SignalInterrupt => continue,
            else => break,
        };
        break;
    }
    g_cancellable_cancel(cancel);
}

/// Blocking worker-thread GET. Never follows redirects.
pub fn get(allocator: std.mem.Allocator, url: [:0]const u8, options: Options) !Response {
    if (g_cancellable_is_cancelled(options.cancel) != 0) return error.Cancelled;
    const now = g_get_monotonic_time();
    const deadline = options.deadline_us orelse now + @as(i64, options.timeout_ms) * 1000;
    if (deadline <= now) return error.TimedOut;
    const cancel = g_cancellable_new();
    defer g_object_unref(cancel);
    const timer = try std.Thread.spawn(.{}, interrupt, .{ cancel, options.cancel, deadline });
    defer {
        g_cancellable_cancel(cancel);
        timer.join();
    }
    const result = transfer(allocator, url, options, cancel);
    if (g_cancellable_is_cancelled(options.cancel) != 0 or g_get_monotonic_time() >= deadline) {
        if (result) |reply| reply.deinit(allocator) else |_| {}
        return if (g_cancellable_is_cancelled(options.cancel) != 0) error.Cancelled else error.TimedOut;
    }
    return result;
}

/// Streams the decoded body with at most one scratch buffer beyond the limit.
fn transfer(allocator: std.mem.Allocator, url: [:0]const u8, options: Options, cancel: *anyopaque) !Response {
    const session = soup_session_new();
    defer g_object_unref(session);
    if (options.direct) soup_session_set_proxy_resolver(session, null);
    const message = soup_message_new("GET", url) orelse return error.InvalidUrl;
    defer g_object_unref(message);
    soup_message_set_flags(message, no_redirect);
    const headers = soup_message_get_request_headers(message);
    if (options.cookie) |cookie| soup_message_headers_append(headers, "Cookie", cookie);
    if (options.accept) |accept| soup_message_headers_append(headers, "Accept", accept);

    var failure: ?*anyopaque = null;
    const stream = soup_session_send(session, message, cancel, &failure) orelse {
        if (failure) |err| {
            defer g_error_free(err);
            const refused = g_io_error_from_errno(@backingInt(std.posix.E.CONNREFUSED));
            if (g_error_matches(err, g_io_error_quark(), refused) != 0) return error.ConnectionRefused;
        }
        return error.NetworkFailed;
    };
    defer g_object_unref(stream);
    const response_headers = soup_message_get_response_headers(message);
    const total: ?u64 = if (soup_message_headers_get_one(response_headers, "Content-Length")) |value|
        std.fmt.parseInt(u64, std.mem.trim(u8, std.mem.span(value), " \t"), 10) catch null
    else
        null;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    var buf: [16384]u8 = undefined;
    var received: u64 = 0;
    while (true) {
        const count = g_input_stream_read(stream, &buf, buf.len, cancel, null);
        if (count < 0) return error.NetworkFailed;
        if (count == 0) break;
        const chunk = buf[0..@intCast(count)];
        if (chunk.len > options.max_bytes - body.items.len) return error.TooLarge;
        try body.appendSlice(allocator, chunk);
        received += chunk.len;
        if (options.on_bytes) |on_bytes| on_bytes(options.bytes_context, received, total);
    }
    const header = soup_message_headers_get_one(response_headers, "Set-Cookie");
    const cookie = if (header) |h| try allocator.dupeSentinel(u8, std.mem.span(h), 0) else null;
    errdefer if (cookie) |h| allocator.free(h);
    return .{ .status = soup_message_get_status(message), .body = try body.toOwnedSlice(allocator), .set_cookie = cookie };
}
