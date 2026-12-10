//! HTTP/1.1 message framing: decides how many bytes carry a body, whether a
//! connection may carry another message, and when a chunked body has ended.
//! Pure functions so the connection loop can be tested without sockets.
const std = @import("std");
const http = @import("http.zig");

/// How the body of a message is delimited.
pub const Body = union(enum) {
    /// No body follows the head.
    none,
    /// Exactly this many bytes follow the head.
    length: u64,
    /// Chunked transfer coding, ending with the terminal chunk.
    chunked,
    /// The body runs until the peer closes the connection.
    until_eof,
};

/// Reads the status code out of a response head.
pub fn statusOf(head: []const u8) ?u16 {
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return null;
    const line = head[0..line_end];
    if (!std.mem.startsWith(u8, line, "HTTP/")) return null;
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const rest = line[space + 1 ..];
    const code = rest[0..@min(rest.len, 3)];
    if (code.len != 3) return null;
    return std.fmt.parseInt(u16, code, 10) catch null;
}

/// How a response body ends, given its status and head.
pub fn responseBody(status: u16, head: []const u8) Body {
    // These statuses never carry a body, whatever the headers say.
    if (status >= 100 and status < 200) return .none;
    if (status == 204 or status == 304) return .none;
    if (hasToken(head, "transfer-encoding", "chunked")) return .chunked;
    if (contentLength(head)) |length| return .{ .length = length };
    return .until_eof;
}

/// How a request body ends. A request without a length has no body.
pub fn requestBody(head: []const u8) Body {
    if (hasToken(head, "transfer-encoding", "chunked")) return .chunked;
    if (contentLength(head)) |length| return .{ .length = length };
    return .none;
}

/// Returns whether the peer wants another message on this connection.
pub fn wantsKeepAlive(head: []const u8) bool {
    if (hasToken(head, "connection", "close")) return false;
    const line_end = std.mem.indexOf(u8, head, "\r\n") orelse return false;
    const line = head[0..line_end];
    // The version ends the request line and follows the status code in a
    // response line; only a 1.0 peer has to ask for the connection.
    const version = versionOf(line) orelse return true;
    if (std.mem.startsWith(u8, version, "HTTP/1.0")) return hasToken(head, "connection", "keep-alive");
    return true;
}

/// Returns the version token of a request or status line.
fn versionOf(line: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, line, "HTTP/")) return line;
    const at = std.mem.indexOf(u8, line, " HTTP/") orelse return null;
    return line[at + 1 ..];
}

/// Parses a well-formed `Content-Length`, or returns null.
fn contentLength(head: []const u8) ?u64 {
    const value = http.headerValue(head, "content-length") orelse return null;
    return std.fmt.parseInt(u64, std.mem.trim(u8, value, " \t"), 10) catch null;
}

/// Returns whether a comma-separated header carries `needle` as a token.
fn hasToken(head: []const u8, name: []const u8, needle: []const u8) bool {
    var rest = http.headerValue(head, name) orelse return false;
    while (rest.len != 0) {
        const comma = std.mem.indexOfScalar(u8, rest, ',');
        const item = std.mem.trim(u8, if (comma) |index| rest[0..index] else rest, " \t");
        if (std.ascii.eqlIgnoreCase(item, needle)) return true;
        rest = if (comma) |index| rest[index + 1 ..] else "";
    }
    return false;
}

/// Incremental scanner for a chunked body. `feed` reports how many bytes of the
/// input belong to the body, so a caller can forward exactly those and drop what
/// follows the terminal chunk. Safe at every split point. Malformed input — a
/// non-hex size, a missing CRLF, or a size or trailer line over 128 bytes — ends
/// the body, so a caller that closes on `done` without the full chunk refuses it.
pub const Scan = struct {
    /// What the next byte belongs to.
    state: State = .size,
    /// Bytes of chunk data still expected in `.data`.
    remaining: u64 = 0,
    /// The size or trailer line being collected.
    line: [128]u8 = undefined,
    /// Bytes of `line` filled so far.
    line_len: usize = 0,

    /// Positions of the scanner inside a chunked body.
    const State = enum {
        /// Reading a chunk-size line.
        size,
        /// Reading chunk data.
        data,
        /// Reading the CR of the CRLF that ends chunk data.
        data_cr,
        /// Reading the LF of the CRLF that ends chunk data.
        data_lf,
        /// Reading trailer lines after the terminal chunk.
        trailer,
        /// The body ended.
        done,
    };

    /// One `feed` result: bytes that belong to the body, and whether it ended.
    pub const Step = struct {
        /// How many input bytes to forward, counting from the start of `bytes`.
        consumed: usize,
        /// Whether the terminal chunk and its trailers have been seen.
        done: bool,
    };

    /// Consumes `bytes`, returning the body prefix. Bytes after `consumed` are
    /// not part of the body and only appear once `done` is true.
    pub fn feed(self: *Scan, bytes: []const u8) Step {
        var used: usize = 0;
        while (used < bytes.len) {
            switch (self.state) {
                .done => return .{ .consumed = used, .done = true },
                .size, .trailer => {
                    if (self.line_len == self.line.len) {
                        self.state = .done;
                        return .{ .consumed = used, .done = true };
                    }
                    const byte = bytes[used];
                    self.line[self.line_len] = byte;
                    self.line_len += 1;
                    used += 1;
                    if (self.line_len < 2 or !std.mem.endsWith(u8, self.line[0..self.line_len], "\r\n")) continue;
                    if (self.state == .trailer) {
                        // An empty line ends the trailers and the body.
                        if (self.line[0] == '\r') {
                            self.state = .done;
                            return .{ .consumed = used, .done = true };
                        }
                        self.line_len = 0;
                        continue;
                    }
                    const size = self.chunkSize() orelse {
                        self.state = .done;
                        return .{ .consumed = used, .done = true };
                    };
                    self.line_len = 0;
                    self.remaining = size;
                    self.state = if (size == 0) .trailer else .data;
                },
                .data => {
                    const take = @min(self.remaining, bytes.len - used);
                    used += @intCast(take);
                    self.remaining -= take;
                    if (self.remaining == 0) self.state = .data_cr;
                },
                .data_cr => {
                    if (bytes[used] != '\r') {
                        self.state = .done;
                        return .{ .consumed = used, .done = true };
                    }
                    used += 1;
                    self.state = .data_lf;
                },
                .data_lf => {
                    if (bytes[used] != '\n') {
                        self.state = .done;
                        return .{ .consumed = used, .done = true };
                    }
                    used += 1;
                    self.state = .size;
                },
            }
        }
        return .{ .consumed = used, .done = self.state == .done };
    }

    /// Parses the buffered size line, ignoring chunk extensions.
    fn chunkSize(self: *Scan) ?u64 {
        const line = self.line[0 .. self.line_len - 2];
        const text = if (std.mem.indexOfScalar(u8, line, ';')) |semi| line[0..semi] else line;
        return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t"), 16) catch null;
    }
};

/// Feeds one chunked body through a scanner in every possible split and checks
/// the scanner consumed exactly the body.
fn expectScansAsOne(body: []const u8) !void {
    for (1..body.len + 1) |split| {
        var scan: Scan = .{};
        const first = scan.feed(body[0..split]);
        try std.testing.expectEqual(split, first.consumed);
        const second = scan.feed(body[split..]);
        try std.testing.expectEqual(body.len - split, second.consumed);
        try std.testing.expect(second.done);
    }
}

test "request framing: length, chunked, none, and keep-alive" {
    const with_length = "POST /api HTTP/1.1\r\nHost: h\r\nContent-Length: 12\r\n\r\n";
    try std.testing.expectEqual(Body{ .length = 12 }, requestBody(with_length));
    const chunked = "POST /api HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n";
    try std.testing.expectEqual(Body.chunked, requestBody(chunked));
    try std.testing.expectEqual(Body.none, requestBody("GET / HTTP/1.1\r\nHost: h\r\n\r\n"));

    try std.testing.expect(wantsKeepAlive("GET / HTTP/1.1\r\nHost: h\r\n\r\n"));
    try std.testing.expect(!wantsKeepAlive("GET / HTTP/1.1\r\nConnection: close\r\n\r\n"));
    try std.testing.expect(!wantsKeepAlive("GET / HTTP/1.1\r\nConnection: keep-alive, close\r\n\r\n"));
    try std.testing.expect(!wantsKeepAlive("GET / HTTP/1.0\r\n\r\n"));
    try std.testing.expect(wantsKeepAlive("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n"));
}

test "response framing: status decides whether a body follows" {
    try std.testing.expectEqual(@as(u16, 200), statusOf("HTTP/1.1 200 OK\r\n\r\n").?);
    try std.testing.expectEqual(Body.none, responseBody(204, "HTTP/1.1 204 No Content\r\n\r\n"));
    try std.testing.expectEqual(Body.none, responseBody(304, "HTTP/1.1 304 Not Modified\r\n\r\n"));
    try std.testing.expectEqual(Body.none, responseBody(101, "HTTP/1.1 101 Switching Protocols\r\n\r\n"));
    try std.testing.expectEqual(
        Body{ .length = 5 },
        responseBody(200, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"),
    );
    try std.testing.expectEqual(
        Body.chunked,
        responseBody(200, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"),
    );
    try std.testing.expectEqual(Body.until_eof, responseBody(200, "HTTP/1.1 200 OK\r\n\r\n"));
}

test "chunked scanner accepts every split and stops at the terminal chunk" {
    // "5\r\nhello\r\n0\r\n\r\n" plus a pipelined response that must be dropped.
    const body = "5\r\nhello\r\n0\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n";
    const end = std.mem.indexOf(u8, body, "\r\n\r\n").? + 4;
    for (1..end) |split| {
        var scan: Scan = .{};
        const first = scan.feed(body[0..split]);
        try std.testing.expectEqual(split, first.consumed);
        const second = scan.feed(body[split..]);
        try std.testing.expectEqual(end - split, second.consumed);
        try std.testing.expect(second.done);
    }
    var scan: Scan = .{};
    const whole = scan.feed(body);
    try std.testing.expectEqual(end, whole.consumed);
    try std.testing.expect(whole.done);
}

test "chunked scanner ends the body on a malformed or oversized line" {
    var malformed: Scan = .{};
    try std.testing.expect(malformed.feed("zz\r\n").done);
    var oversized: Scan = .{};
    var line: [130]u8 = @splat('a');
    const step = oversized.feed(&line);
    try std.testing.expect(step.done);
    try std.testing.expect(step.consumed < line.len);
}

test "chunked scanner handles trailers and extensions" {
    const body = "3;name=value\r\nabc\r\n0\r\nX-Trailer: v\r\n\r\n";
    try expectScansAsOne(body);
    var scan: Scan = .{};
    const step = scan.feed(body);
    try std.testing.expectEqual(body.len, step.consumed);
    try std.testing.expect(step.done);
}
