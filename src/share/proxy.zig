//! The share proxy: binds the port visitors reach and moves bytes between a
//! visitor and the local `dsh web`, including the tunnel an upgraded connection
//! turns into.
const std = @import("std");
const zio = @import("zio");
const framing = @import("framing.zig");
const http = @import("http.zig");

const allocator = std.heap.page_allocator;

/// Milliseconds a peer may stay silent between messages before it is dropped.
pub const idle_ms: u64 = 5_000;
/// Milliseconds a single write may stall before the connection is dropped.
const write_ms: u64 = 30_000;
/// Milliseconds to wait for `dsh web` to accept a forwarded connection.
const connect_ms: u64 = 5_000;
/// Milliseconds to wait for `dsh web` to start answering.
const response_ms: u64 = 30_000;
/// Milliseconds a connection keeps running after one direction of an upgraded
/// stream ended.
const drain_ms: u64 = 5_000;
/// Milliseconds an upgraded stream may stay silent in one direction.
const tunnel_idle_ms: u64 = 120_000;

/// Where to forward and what to sign for; owned by the relay.
pub const Target = struct {
    /// Original listener, checked after connecting and before sending a cookie.
    listener: @import("../connect/user_dsh.zig").Listener = .{},
    /// Loopback authority of the local `dsh web`, e.g. `127.0.0.1:13080`.
    host: [:0]const u8,
    /// Port of the local `dsh web` that requests go to.
    port: u16,
    /// Signed `dsh web` cookie installed on every forwarded request.
    cookie_pair: [:0]const u8,
};

/// First port reserved for sharing, next to the ports `dsh web` uses.
pub const first_port: u16 = 13180;
/// Marker for an unused socket.
pub const no_socket: std.posix.socket_t = -1;

/// A listening socket and the port it was bound to.
pub const Bound = struct {
    /// Listening socket on every interface.
    socket: std.posix.socket_t,
    /// Port the socket is bound to.
    port: u16,
};

/// Binds the first free share port from `first_port` upward.
pub fn bind() error{NoFreePort}!Bound {
    return bindFrom(first_port, {}, struct {
        /// Opens a share listener on `candidate`.
        fn attempt(_: void, candidate: u16) ?std.posix.socket_t {
            return open(candidate);
        }
    }.attempt);
}

/// Attempts `attempt_open` from `start` through `65535`, returning the first bound socket.
fn bindFrom(start: u16, context: anytype, comptime attempt_open: fn (@TypeOf(context), u16) ?std.posix.socket_t) error{NoFreePort}!Bound {
    var port: u32 = start;
    while (port <= std.math.maxInt(u16)) : (port += 1) {
        const candidate: u16 = @intCast(port);
        const socket = attempt_open(context, candidate) orelse continue;
        return .{ .socket = socket, .port = candidate };
    }
    return error.NoFreePort;
}

/// Binds one port on every interface, or returns null when it is taken.
/// Non-blocking is required by zio's `epoll` and `io_uring` `net_accept` fast paths.
pub fn open(port: u16) ?std.posix.socket_t {
    const rc = std.posix.system.socket(
        std.posix.AF.INET,
        std.posix.SOCK.STREAM | std.posix.SOCK.NONBLOCK | std.posix.SOCK.CLOEXEC,
        0,
    );
    if (std.posix.errno(rc) != .SUCCESS) return null;
    const socket: std.posix.socket_t = @intCast(rc);
    errdefer _ = std.posix.system.close(socket);
    var reuse: c_int = 1;
    _ = std.posix.system.setsockopt(
        socket,
        std.posix.SOL.SOCKET,
        std.posix.SO.REUSEADDR,
        std.mem.asBytes(&reuse),
        @sizeOf(c_int),
    );
    // Any address, so phones on the same network can reach it.
    var any = std.posix.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    if (std.posix.errno(std.posix.system.bind(socket, @ptrCast(&any), @sizeOf(@TypeOf(any)))) != .SUCCESS) return null;
    if (std.posix.errno(std.posix.system.listen(socket, 128)) != .SUCCESS) return null;
    return socket;
}

/// Makes one loopback connection, so a listening accept loop wakes and sees it.
pub fn poke(port: u16) void {
    const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (std.posix.errno(rc) != .SUCCESS) return;
    const socket: std.posix.socket_t = @intCast(rc);
    defer _ = std.posix.system.close(socket);
    var loopback = std.posix.sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    _ = std.posix.system.connect(socket, @ptrCast(&loopback), @sizeOf(@TypeOf(loopback)));
}

/// Sends a finished response; the caller closes the connection.
pub fn respond(client: zio.net.Stream, response: ?[]u8) void {
    if (response) |text| {
        defer allocator.free(text);
        client.writeAll(text, .fromMilliseconds(write_ms)) catch {};
    }
}

/// What one forwarded request leaves for its connection.
pub const Forward = enum {
    /// The connection is done; its task closes it.
    close,
    /// Another request may follow on the same socket.
    reuse,
    /// The socket now belongs to a tunnel that closes it when it ends.
    handed,
};

/// Forwards one request and answers it from the local server.
pub fn forward(target: Target, group: *zio.Group, client: zio.net.Stream, head: []const u8, carried: []const u8) !Forward {
    const upgrading = http.headerValue(head, "upgrade") != null;
    const head_only = std.mem.startsWith(u8, head, "HEAD ");
    const client_keeps = framing.wantsKeepAlive(head);
    const request = http.rewrite(allocator, head, target.host, target.cookie_pair, client_keeps) catch {
        respond(client, gatewayFailure());
        return .close;
    };
    defer allocator.free(request);
    const upstream_address = zio.net.IpAddress.parseIp4("127.0.0.1", target.port) catch unreachable;
    var upstream = upstream_address.connect(.{ .timeout = .fromMilliseconds(connect_ms) }) catch {
        respond(client, gatewayFailure());
        return .close;
    };
    // A tunnel takes both sockets, so only a request that stays here closes it.
    var owned = true;
    defer if (owned) upstream.close();
    if (target.listener.replaced()) {
        respond(client, gatewayFailure());
        return .close;
    }
    try upstream.writeAll(request, .fromMilliseconds(write_ms));
    const pipelined = try sendRequestBody(client, upstream, carried, framing.requestBody(head));

    var storage: [http.max_head]u8 = undefined;
    var reader = http.Reader{ .stream = upstream, .buffer = &storage };
    var head_from: usize = 0;
    var response = try reader.head(.fromMilliseconds(response_ms)) orelse return .close;
    var status = framing.statusOf(storage[0..response.head_end]) orelse return .close;
    // An interim answer carries no body; the real one follows on the same stream.
    // `101` is not interim: it ends the exchange and hands the stream over.
    var interim: u8 = 0;
    while (status != 101 and status < 200) {
        if (interim == 8) return .close;
        interim += 1;
        head_from = response.head_end;
        reader.start = head_from;
        response = try reader.head(.fromMilliseconds(response_ms)) orelse return .close;
        status = framing.statusOf(storage[head_from..response.head_end]) orelse return .close;
    }
    const response_head = storage[head_from..response.head_end];
    const rest = storage[response.head_end..response.total];
    try client.writeAll(response_head, .fromMilliseconds(write_ms));
    if (status == 101) {
        try client.writeAll(rest, .fromMilliseconds(write_ms));
        owned = false;
        tunnel(group, client, upstream);
        return .handed;
    }
    // An upgrade the server did not take leaves the stream in no shape to carry
    // another request, and a server that answered `close` has already decided
    // against one. Bytes the visitor sent past this request cannot be answered.
    const reuse = client_keeps and !upgrading and framing.wantsKeepAlive(response_head) and !pipelined;
    const idle = zio.Timeout.fromMilliseconds(idle_ms);
    switch (if (head_only) framing.Body.none else framing.responseBody(status, response_head)) {
        .none => return if (reuse) .reuse else .close,
        .length => |length| {
            const first: usize = @intCast(@min(length, rest.len));
            try client.writeAll(rest[0..first], .fromMilliseconds(write_ms));
            try copyExactly(upstream, client, length - first, idle);
            return if (reuse) .reuse else .close;
        },
        .chunked => {
            const ended = try relayChunked(client, upstream, rest, idle);
            return if (reuse and ended) .reuse else .close;
        },
        .until_eof => {
            try copyUntilEof(client, upstream, rest, idle);
            return .close;
        },
    }
}

/// Sends the request body, starting with what arrived along with the head.
/// Returns whether the visitor sent bytes past this request.
fn sendRequestBody(client: zio.net.Stream, upstream: zio.net.Stream, carried: []const u8, body: framing.Body) !bool {
    const timeout = zio.Timeout.fromMilliseconds(write_ms);
    switch (body) {
        // A request without framing has no body; bytes after it belong to a
        // request this relay does not serve.
        .none, .until_eof => return carried.len != 0,
        .length => |length| {
            const first: usize = @intCast(@min(length, carried.len));
            try upstream.writeAll(carried[0..first], timeout);
            try copyExactly(client, upstream, length - first, timeout);
            return carried.len > length;
        },
        .chunked => {
            var scan: framing.Scan = .{};
            var buffer: [16 * 1024]u8 = undefined;
            if (carried.len != 0) {
                const step = scan.feed(carried);
                try upstream.writeAll(carried[0..step.consumed], timeout);
                if (step.done) return step.consumed != carried.len;
            }
            while (true) {
                const size = try client.read(&buffer, .fromMilliseconds(idle_ms));
                if (size == 0) return error.UnexpectedEof;
                const step = scan.feed(buffer[0..size]);
                try upstream.writeAll(buffer[0..step.consumed], timeout);
                if (step.done) return step.consumed != size;
            }
        },
    }
}

/// Moves exactly `remaining` bytes, or fails when the source ends first.
fn copyExactly(source: zio.net.Stream, target: zio.net.Stream, remaining: u64, timeout: zio.Timeout) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var left = remaining;
    while (left != 0) {
        const want: usize = @intCast(@min(left, buffer.len));
        const size = try source.read(buffer[0..want], timeout);
        if (size == 0) return error.UnexpectedEof;
        try target.writeAll(buffer[0..size], .fromMilliseconds(write_ms));
        left -= size;
    }
}

/// Forwards a chunked body; returns whether the terminal chunk was reached.
fn relayChunked(client: zio.net.Stream, upstream: zio.net.Stream, rest: []const u8, timeout: zio.Timeout) !bool {
    var scan: framing.Scan = .{};
    var buffer: [16 * 1024]u8 = undefined;
    if (rest.len != 0) {
        const step = scan.feed(rest);
        try client.writeAll(rest[0..step.consumed], .fromMilliseconds(write_ms));
        if (step.done) return step.consumed == rest.len;
    }
    while (true) {
        const size = try upstream.read(&buffer, timeout);
        if (size == 0) return false;
        const step = scan.feed(buffer[0..size]);
        try client.writeAll(buffer[0..step.consumed], .fromMilliseconds(write_ms));
        if (step.done) return step.consumed == size;
    }
}

/// Copies the rest of an unframed body until the local server closes.
fn copyUntilEof(client: zio.net.Stream, upstream: zio.net.Stream, rest: []const u8, timeout: zio.Timeout) !void {
    try client.writeAll(rest, .fromMilliseconds(write_ms));
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const size = try upstream.read(&buffer, timeout);
        if (size == 0) return;
        try client.writeAll(buffer[0..size], .fromMilliseconds(write_ms));
    }
}

/// Bookkeeping for an upgraded connection, freed by whichever task leaves last.
const Tunnel = struct {
    /// Users still holding this struct; the last one out frees it.
    users: std.atomic.Value(u8),
    /// Directions that already ended.
    ended: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    /// Directions that were started.
    pumps: u8 = 0,
    /// Set whenever a direction ends, so the hand-off stops waiting.
    first: zio.Event = .init,
    /// The two sockets, closed by whichever task leaves last so no pump ever
    /// writes into a descriptor the relay has already handed back.
    client: zio.net.Stream,
    /// The local `dsh web` side of the tunnel.
    upstream: zio.net.Stream,
};

/// Hands an upgraded connection to two copy tasks and waits out the drain
/// window. Both sockets belong to the tunnel from here on.
fn tunnel(group: *zio.Group, client: zio.net.Stream, upstream: zio.net.Stream) void {
    const watch = allocator.create(Tunnel) catch {
        client.close();
        upstream.close();
        return;
    };
    watch.* = .{ .users = std.atomic.Value(u8).init(1), .client = client, .upstream = upstream };
    // This task's own reference is released by the `defer` below, so no pump can
    // free the struct while it is still waiting here.
    defer if (watch.users.fetchSub(1, .acq_rel) == 1) closeTunnel(watch);
    spawnDirection(group, watch, client, upstream);
    spawnDirection(group, watch, upstream, client);
    if (watch.pumps == 0) return;
    watch.first.wait() catch return;
    // Whatever the first side still had to deliver gets a moment; the last pump
    // out closes both sockets, which ends the other direction either way.
    if (watch.ended.load(.acquire) < watch.pumps) {
        zio.sleep(zio.Duration.fromMilliseconds(@intCast(drain_ms))) catch {};
    }
}

/// Starts one direction of a tunnel, counting its use before it can run.
fn spawnDirection(group: *zio.Group, watch: *Tunnel, source: zio.net.Stream, target: zio.net.Stream) void {
    _ = watch.users.fetchAdd(1, .monotonic);
    group.spawn(pumpDirection, .{ source, target, watch }) catch {
        if (watch.users.fetchSub(1, .acq_rel) == 1) closeTunnel(watch);
        return;
    };
    watch.pumps += 1;
}

/// Copies one direction of an upgraded connection until it ends.
fn pumpDirection(source: zio.net.Stream, target: zio.net.Stream, watch: *Tunnel) zio.Cancelable!void {
    defer leave(watch);
    var buffer: [16 * 1024]u8 = undefined;
    while (true) {
        const size = source.read(&buffer, .fromMilliseconds(tunnel_idle_ms)) catch return;
        if (size == 0) break;
        target.writeAll(buffer[0..size], .fromMilliseconds(write_ms)) catch return;
    }
    // Half-close so the other direction can still deliver what it has.
    target.shutdown(.send) catch {};
}

/// Marks one direction ended and frees what the last one leaves behind.
fn leave(watch: *Tunnel) void {
    _ = watch.ended.fetchAdd(1, .monotonic);
    watch.first.set();
    if (watch.users.fetchSub(1, .acq_rel) == 1) closeTunnel(watch);
}

/// Closes both tunnel sockets and frees the bookkeeping; last user only.
fn closeTunnel(watch: *Tunnel) void {
    watch.client.close();
    watch.upstream.close();
    allocator.destroy(watch);
}

/// Builds the response shown when the local server cannot be reached.
fn gatewayFailure() ?[]u8 {
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{},
    ) catch null;
}

/// Builds the response shown when a request frames its body two ways.
pub fn malformedRequest() ?[]u8 {
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{},
    ) catch null;
}

/// Stub socket opener controlled by a minimum free port threshold for unit tests.
const FakeSocketOpener = struct {
    /// Minimum port number accepted by the stub.
    min_free: u32,

    /// Returns a sentinel socket descriptor once `candidate` reaches `min_free`.
    fn attempt(self: @This(), candidate: u16) ?std.posix.socket_t {
        return if (candidate >= self.min_free) 42 else null;
    }
};

test "bindFrom searches from 13180 beyond 13279 and reports NoFreePort at 65535" {
    const first = try bindFrom(first_port, FakeSocketOpener{ .min_free = 0 }, FakeSocketOpener.attempt);
    try std.testing.expectEqual(@as(u16, 13180), first.port);

    const past_old_cap = try bindFrom(first_port, FakeSocketOpener{ .min_free = 13300 }, FakeSocketOpener.attempt);
    try std.testing.expectEqual(@as(u16, 13300), past_old_cap.port);

    const top = try bindFrom(65534, FakeSocketOpener{ .min_free = 65535 }, FakeSocketOpener.attempt);
    try std.testing.expectEqual(@as(u16, 65535), top.port);

    try std.testing.expectError(error.NoFreePort, bindFrom(65534, FakeSocketOpener{ .min_free = 65536 }, FakeSocketOpener.attempt));
}

test "open returns a non-blocking listening socket" {
    const bound = try bind();
    defer _ = std.posix.system.close(bound.socket);
    const flags = std.posix.system.fcntl(bound.socket, std.posix.F.GETFL, @as(c_int, 0));
    const nonblock: @TypeOf(flags) = @as(@TypeOf(flags), 1) << @bitOffsetOf(std.posix.system.O, "NONBLOCK");
    try std.testing.expect((flags & nonblock) != 0);
}
