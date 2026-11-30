//! Shares this machine's `dsh web` with the local network. A visitor proves
//! itself once by redeeming a rotating token, then rides a per-device session
//! the relay checks on its own; every forwarded request is rewritten to look
//! like it came from loopback, which is what `dsh web` trusts.
const std = @import("std");
const glib = @import("glib");
const address = @import("address.zig");
const http = @import("http.zig");
const session = @import("session.zig");
const token = @import("token.zig");

const allocator = std.heap.page_allocator;

/// Port range reserved for sharing, next to the range `dsh web` uses.
const first_port: u16 = 13180;
const last_port: u16 = 13279;
/// Seconds a share token stays valid before it is rotated.
const rotate_seconds = 30;
/// Milliseconds a rotated-out token keeps working, so a code scanned just before
/// the rotation still works.
const grace_ms: i64 = 10_000;
/// Seconds between sweeps for idle sessions.
const reap_seconds = 15;
/// Forwarded connections served at once; each one costs a thread.
const max_connections = 32;
/// Watchers that redraw when the share URL changes.
const subscriber_capacity = 8;
/// Seconds a connection may stay silent before it is dropped; a sleeping phone
/// must not hold a slot forever.
const idle_seconds = 120;
/// Milliseconds between checks on a connection that is finishing.
const drain_tick_ms: usize = 500;
/// Milliseconds the remaining direction may take to finish after one side ended.
const drain_ms: usize = 5_000;
/// Marker for an unused socket slot.
const no_socket: std.posix.socket_t = -1;

/// Where to forward and what to sign for, resolved by the connection layer.
pub const Local = struct {
    /// Loopback port of the local `dsh web`.
    port: u16,
    /// Signed `dsh web` cookie installed on every forwarded request.
    cookie_pair: [:0]const u8,
};

/// Failures that the dialog turns into a message.
pub const Failure = error{
    NoFreePort,
    NoNetwork,
    StartFailed,
    OutOfMemory,
};

/// Receives a redraw request on the main loop after the share URL changed.
pub const Notify = *const fn (?*anyopaque) callconv(.c) void;

/// A short critical section, never held across a syscall on a socket.
const Mutex = struct {
    /// Whether some thread holds the lock.
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Spins until this thread owns the lock.
    fn lock(self: *Mutex) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    /// Releases the lock.
    fn unlock(self: *Mutex) void {
        self.locked.store(false, .release);
    }
};

/// One registered watcher.
const Subscriber = struct {
    /// Callback invoked on the main loop.
    notify: Notify,
    /// Caller-owned pointer handed to `notify`.
    context: ?*anyopaque,
};

/// A forwarding thread's slot, cleared when the thread ends.
const Slot = struct {
    /// Accepted visitor socket, shut down to unblock the thread.
    client: std.posix.socket_t = no_socket,
    /// Forwarding thread, joined by `stop`.
    thread: ?std.Thread = null,
};

/// The running relay. Everything it owns is freed by `stop`.
const Relay = struct {
    /// Addresses a visitor may reach this relay on, best first.
    hosts: address.List,
    /// Position in `hosts` whose URL the QR code shows.
    selected: usize = 0,
    /// Port the listener is bound to.
    port: u16,
    /// Listening socket on every interface.
    listener: std.posix.socket_t,
    /// Authority the forwarded request is rewritten to, e.g. `127.0.0.1:13080`.
    upstream: [:0]u8,
    /// Port of the local `dsh web` that requests go to.
    upstream_port: u16,
    /// Signed `dsh web` cookie installed on every forwarded request.
    cookie_pair: [:0]u8,
    /// URL behind the QR code; rebuilt on every rotation.
    url: [:0]u8,
    /// Token a visitor may redeem right now.
    current: token.Token,
    /// Token the last rotation replaced, accepted until `previous_expires_at_ms`.
    previous: ?token.Token = null,
    /// Monotonic time at which `previous` stops working.
    previous_expires_at_ms: i64 = 0,
    /// Monotonic time of the last rotation.
    rotated_at_ms: i64 = 0,
    /// Monotonic time of the last session sweep.
    reaped_at_ms: i64 = 0,
    /// Live visitor sessions.
    sessions: session.Registry = .{},
    /// Guards the token, the session table, the URL, and the slots.
    mutex: Mutex = .{},
    /// Set by `stop` to make the background thread and every link thread exit.
    quitting: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Slots of running link threads.
    slots: [max_connections]Slot = @splat(.{}),
    /// Background thread that accepts and rotates; joined by `stop`.
    runner: ?std.Thread = null,

    /// Releases every allocation of a stopped relay.
    fn deinit(self: *Relay) void {
        self.hosts.deinit(allocator);
        allocator.free(self.upstream);
        allocator.free(self.cookie_pair);
        allocator.free(self.url);
    }
};

/// The running relay, absent while sharing is off. Heap-allocated because
/// forwarding threads keep a pointer to it.
var active: ?*Relay = null;
/// Registered watchers, kept apart from `active` so a dialog can subscribe first.
var subscribers: [subscriber_capacity]?Subscriber = @splat(null);

/// Starts sharing; does nothing when a relay is already running.
pub fn start(local: Local) Failure!void {
    if (active != null) return;
    var hosts = address.collect(allocator);
    if (hosts.len == 0) {
        hosts.deinit(allocator);
        return error.NoNetwork;
    }
    const bound = listen() catch |failure| {
        hosts.deinit(allocator);
        return failure;
    };
    const relay = try create(hosts, bound, local);
    relay.runner = std.Thread.spawn(.{}, run, .{relay}) catch {
        relay.deinit();
        allocator.destroy(relay);
        return error.StartFailed;
    };
    active = relay;
}

/// Builds a relay around the addresses it may be reached on and a bound
/// listening socket, releasing both when any allocation fails.
fn create(hosts: address.List, bound: Bound, local: Local) Failure!*Relay {
    errdefer {
        var owned = hosts;
        owned.deinit(allocator);
    }
    errdefer _ = std.posix.system.close(bound.socket);
    const upstream = std.fmt.allocPrintSentinel(allocator, "127.0.0.1:{d}", .{local.port}, 0) catch
        return error.OutOfMemory;
    errdefer allocator.free(upstream);
    const cookie_pair = allocator.dupeSentinel(u8, local.cookie_pair, 0) catch return error.OutOfMemory;
    errdefer allocator.free(cookie_pair);
    const current = token.rotate();
    const url = token.url(allocator, hosts.hosts[0], bound.port, current) catch return error.OutOfMemory;
    errdefer allocator.free(url);
    const relay = allocator.create(Relay) catch return error.OutOfMemory;
    const now_ms = nowMs();
    relay.* = .{
        .hosts = hosts,
        .port = bound.port,
        .listener = bound.socket,
        .upstream = upstream,
        .upstream_port = local.port,
        .cookie_pair = cookie_pair,
        .url = url,
        .current = current,
        .rotated_at_ms = now_ms,
        .reaped_at_ms = now_ms,
    };
    return relay;
}

/// Stops sharing and releases the port; safe to call when not running.
pub fn stop() void {
    const relay = active orelse return;
    active = null;
    relay.quitting.store(true, .release);
    // A connection the accept loop has not picked up yet would otherwise keep
    // it in `poll` until the next timeout.
    _ = std.posix.system.shutdown(relay.listener, std.posix.SHUT.RDWR);
    // Join the accept thread first: it must not claim a slot after the sweep
    // below, or its link thread would outlive the relay.
    if (relay.runner) |runner| runner.join();
    relay.runner = null;
    for (&relay.slots) |*slot| {
        if (slot.client == no_socket) continue;
        _ = std.posix.system.shutdown(slot.client, std.posix.SHUT.RDWR);
        if (slot.thread) |thread| thread.join();
        slot.thread = null;
    }
    _ = std.posix.system.close(relay.listener);
    relay.deinit();
    allocator.destroy(relay);
}

/// Stops sharing before the process exits.
pub fn release() void {
    stop();
}

/// Returns whether a relay is listening.
pub fn isRunning() bool {
    return active != null;
}

/// Returns the URL behind the QR code; the caller frees it.
pub fn shareUrl() ?[:0]u8 {
    const relay = active orelse return null;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return allocator.dupeSentinel(u8, relay.url, 0) catch null;
}

/// Returns how many addresses the share offers.
pub fn hostCount() usize {
    const relay = active orelse return 0;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return relay.hosts.len;
}

/// Returns the address at `index`; the caller frees it.
pub fn hostAt(index: usize) ?[:0]u8 {
    const relay = active orelse return null;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (index >= relay.hosts.len) return null;
    return allocator.dupeSentinel(u8, relay.hosts.hosts[index], 0) catch null;
}

/// Returns the position of the address the share URL names.
pub fn selectedHost() usize {
    const relay = active orelse return 0;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return relay.selected;
}

/// Points the share URL and the QR code at another address; the listener and
/// every connected session stay as they are.
pub fn selectHost(index: usize) void {
    const relay = active orelse return;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    _ = repoint(relay, index);
}

/// Rewrites the URL for `index`; returns whether it changed.
fn repoint(relay: *Relay, index: usize) bool {
    if (index >= relay.hosts.len or index == relay.selected) return false;
    const url = token.url(allocator, relay.hosts.hosts[index], relay.port, relay.current) catch return false;
    allocator.free(relay.url);
    relay.url = url;
    relay.selected = index;
    return true;
}

/// Registers `notify` for share-URL changes; returns the slot, or null when full.
pub fn subscribe(notify: Notify, context: ?*anyopaque) ?usize {
    for (&subscribers, 0..) |*slot, index| {
        if (slot.* != null) continue;
        slot.* = .{ .notify = notify, .context = context };
        return index;
    }
    return null;
}

/// Drops a registration made by `subscribe`.
pub fn unsubscribe(index: usize) void {
    if (index < subscribers.len) subscribers[index] = null;
}

/// Returns the current monotonic time in milliseconds.
fn nowMs() i64 {
    return @divTrunc(glib.getMonotonicTime(), 1000);
}

/// A listening socket and the port it was bound to.
const Bound = struct {
    /// Listening socket on every interface.
    socket: std.posix.socket_t,
    /// Port the socket is bound to.
    port: u16,
};

/// Binds the first free port of the share range.
fn listen() Failure!Bound {
    var port = first_port;
    while (port <= last_port) : (port += 1) {
        const socket = openListener(port) orelse continue;
        return .{ .socket = socket, .port = port };
    }
    return error.NoFreePort;
}

/// Binds one port on every interface, or returns null when it is taken.
fn openListener(port: u16) ?std.posix.socket_t {
    const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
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

/// Accepts connections, rotates the token, and sweeps idle sessions.
fn run(relay: *Relay) void {
    var descriptors = [_]std.posix.pollfd{.{ .fd = relay.listener, .events = std.posix.POLL.IN, .revents = 0 }};
    while (!relay.quitting.load(.acquire)) {
        _ = std.posix.poll(&descriptors, 250) catch return;
        if (relay.quitting.load(.acquire)) return;
        if (descriptors[0].revents & std.posix.POLL.IN != 0) accept(relay);
        const now_ms = nowMs();
        if (rotateIfDue(relay, now_ms)) _ = glib.idleAddOnce(&announce, null);
        reapIfDue(relay, now_ms);
    }
}

/// Takes one pending connection and serves it on its own thread.
fn accept(relay: *Relay) void {
    const rc = std.posix.system.accept4(relay.listener, null, null, std.posix.SOCK.CLOEXEC);
    if (std.posix.errno(rc) != .SUCCESS) return;
    const client: std.posix.socket_t = @intCast(rc);
    // A peer that connects and says nothing must not hold a slot forever; the
    // cap is lifted once the request is known and the connection is pumping.
    setReadTimeout(client, idle_seconds);
    const index = claimSlot(relay, client) orelse {
        _ = std.posix.system.close(client);
        return;
    };
    relay.slots[index].thread = std.Thread.spawn(.{}, serve, .{ relay, index }) catch {
        relay.slots[index] = .{};
        _ = std.posix.system.close(client);
        return;
    };
    if (relay.quitting.load(.acquire)) _ = std.posix.system.shutdown(client, std.posix.SHUT.RDWR);
}

/// Caps how long a peer may stall a read; zero clears the cap.
fn setReadTimeout(socket: std.posix.socket_t, seconds: i32) void {
    var timeout = std.posix.timeval{ .sec = seconds, .usec = 0 };
    _ = std.posix.system.setsockopt(
        socket,
        std.posix.SOL.SOCKET,
        std.posix.SO.RCVTIMEO,
        std.mem.asBytes(&timeout),
        @sizeOf(std.posix.timeval),
    );
}

/// Stores `client` in a free slot and returns its index.
fn claimSlot(relay: *Relay, client: std.posix.socket_t) ?usize {
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (relay.quitting.load(.acquire)) return null;
    for (&relay.slots, 0..) |*slot, index| {
        if (slot.client != no_socket) continue;
        slot.client = client;
        return index;
    }
    return null;
}

/// Serves one visitor connection: authenticate, then forward.
fn serve(relay: *Relay, index: usize) void {
    var buffer: [http.max_head]u8 = undefined;
    const client = relay.slots[index].client;
    defer {
        relay.mutex.lock();
        relay.slots[index] = .{};
        relay.mutex.unlock();
    }
    const request = readHead(client, &buffer) orelse {
        _ = std.posix.system.close(client);
        return;
    };
    const head = buffer[0..request.head_end];
    switch (handleRequest(relay, head, nowMs())) {
        .unauthorized => respond(client, http.unauthorized(allocator) catch null),
        .redeemed => |pair_value| {
            defer allocator.free(pair_value);
            respond(client, http.redirect(allocator, "/", pair_value) catch null);
        },
        .forward => forward(relay, client, head, buffer[request.head_end..request.total]),
    }
}

/// What `serve` does with a finished request head.
const Outcome = union(enum) {
    /// Refuse with 401.
    unauthorized,
    /// Answer with a redirect that installs this session cookie.
    redeemed: [:0]u8,
    /// Forward the request to the local server.
    forward,
};

/// Decides who may read the application: a valid token buys a session, and a
/// session cookie is what keeps a browser connected after the token rotates.
fn handleRequest(relay: *Relay, head: []const u8, now_ms: i64) Outcome {
    // The share URL names one of this machine's addresses; anything else is a
    // rebinding attempt trying to borrow the cookie the browser already holds.
    if (!hostAllowed(relay, http.headerValue(head, "host") orelse "")) return .unauthorized;
    const target = http.requestTarget(head) orelse return .unauthorized;
    if (http.queryParam(target, "token")) |presented| return redeem(relay, presented, now_ms);
    if (!sessionAllowed(relay, head, now_ms)) return .unauthorized;
    return .forward;
}

/// Returns whether a `Host` header names one of this relay's own authorities.
fn hostAllowed(relay: *Relay, header: []const u8) bool {
    const colon = std.mem.lastIndexOfScalar(u8, header, ':') orelse return false;
    const port = std.fmt.parseInt(u16, header[colon + 1 ..], 10) catch return false;
    if (port != relay.port) return false;
    // A name, not a literal address: a domain can be repointed at any time.
    return relay.hosts.holds(header[0..colon]);
}

/// State of a parsed request head.
const Request = struct {
    /// Offset just past the blank line.
    head_end: usize,
    /// Bytes read so far, including any body that arrived with the head.
    total: usize,
};

/// Reads until the head is complete, or gives up when the peer closes.
fn readHead(client: std.posix.socket_t, buffer: []u8) ?Request {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const size = std.posix.read(client, buffer[filled..]) catch return null;
        if (size == 0) return null;
        filled += size;
        if (http.headEnd(buffer[0..filled])) |head_end| return .{ .head_end = head_end, .total = filled };
    }
    return null;
}

/// Turns a share token into a session cookie pair, or refuses.
fn redeem(relay: *Relay, presented: []const u8, now_ms: i64) Outcome {
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (!acceptedToken(relay, presented, now_ms)) return .unauthorized;
    const pair = relay.sessions.open(allocator, now_ms) catch return .unauthorized;
    return .{ .redeemed = pair };
}

/// Returns whether `presented` is the current token or one still in its grace period.
fn acceptedToken(relay: *Relay, presented: []const u8, now_ms: i64) bool {
    if (token.matchesText(relay.current, presented)) return true;
    const previous = relay.previous orelse return false;
    return now_ms <= relay.previous_expires_at_ms and token.matchesText(previous, presented);
}

/// Returns whether a returning visitor holds a live session cookie.
fn sessionAllowed(relay: *Relay, head: []const u8, now_ms: i64) bool {
    const cookies = http.headerValue(head, "cookie") orelse return false;
    const id = http.cookieValue(cookies, session.cookie_name) orelse return false;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return relay.sessions.lookup(id, now_ms);
}

/// Sends a finished response and closes the connection.
fn respond(client: std.posix.socket_t, response: ?[]u8) void {
    if (response) |text| {
        defer allocator.free(text);
        writeAll(client, text) catch {};
    }
    _ = std.posix.system.close(client);
}

/// Connects to the local `dsh web` and pumps bytes both ways until either side ends.
fn forward(relay: *Relay, client: std.posix.socket_t, head: []const u8, body: []const u8) void {
    const upstream = connectTo(relay.upstream_port) orelse {
        respond(client, gatewayFailure());
        return;
    };
    defer _ = std.posix.system.close(upstream);
    const request = http.rewrite(allocator, head, relay.upstream, relay.cookie_pair) catch {
        respond(client, gatewayFailure());
        return;
    };
    defer allocator.free(request);
    writeAll(upstream, request) catch {};
    if (body.len != 0) writeAll(upstream, body) catch {};
    setReadTimeout(client, 0);
    pump(client, upstream);
    _ = std.posix.system.close(client);
}

/// Builds the response shown when the local server cannot be reached.
fn gatewayFailure() ?[]u8 {
    return std.fmt.allocPrint(
        allocator,
        "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        .{},
    ) catch null;
}

/// Copies bytes between the visitor and the local server until both directions end.
fn pump(client: std.posix.socket_t, upstream: std.posix.socket_t) void {
    var buffer: [16 * 1024]u8 = undefined;
    var from_client = true;
    var from_upstream = true;
    var draining: usize = 0;
    while (from_client or from_upstream) {
        var descriptors = [_]std.posix.pollfd{
            .{ .fd = client, .events = if (from_client) std.posix.POLL.IN else 0, .revents = 0 },
            .{ .fd = upstream, .events = if (from_upstream) std.posix.POLL.IN else 0, .revents = 0 },
        };
        _ = std.posix.poll(&descriptors, drain_tick_ms) catch return;
        if (copyReady(client, upstream, &descriptors[0], &buffer, &from_client) == .stop) return;
        if (copyReady(upstream, client, &descriptors[1], &buffer, &from_upstream) == .stop) return;
        // A browser that opened the app and walked away still counts as alive;
        // only after one side ended is the rest given a moment to drain.
        draining = if (from_client and from_upstream) 0 else draining + 1;
        if (draining * drain_tick_ms > drain_ms) return;
    }
}

/// Result of one direction of `pump`.
const Copy = enum {
    /// Keep pumping this direction.
    alive,
    /// Give up on the whole connection.
    stop,
};

/// Moves whatever `source` has ready into `target`.
fn copyReady(
    source: std.posix.socket_t,
    target: std.posix.socket_t,
    descriptor: *std.posix.pollfd,
    buffer: []u8,
    live: *bool,
) Copy {
    const events = descriptor.revents;
    if (events & std.posix.POLL.NVAL != 0) return .stop;
    if (events & std.posix.POLL.IN == 0 and events & (std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) return .alive;
    const size = std.posix.read(source, buffer) catch return .stop;
    if (size == 0) {
        // Done sending this way; tell the other side no more data follows.
        _ = std.posix.system.shutdown(target, std.posix.SHUT.WR);
        live.* = false;
        return .alive;
    }
    _ = writeAll(target, buffer[0..size]) catch return .stop;
    return .alive;
}

/// Writes all of `bytes`, retrying short writes. `MSG_NOSIGNAL` keeps a closed
/// peer from killing the process with `SIGPIPE`.
fn writeAll(socket: std.posix.socket_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const rc = std.posix.system.sendto(
            socket,
            bytes.ptr + written,
            bytes.len - written,
            std.posix.MSG.NOSIGNAL,
            null,
            0,
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => written += @intCast(rc),
            .INTR => continue,
            else => return error.WriteFailed,
        }
    }
}

/// Connects to the local `dsh web` on loopback, preferring IPv4 because that is
/// where `dsh web` listens.
fn connectTo(port: u16) ?std.posix.socket_t {
    const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (std.posix.errno(rc) != .SUCCESS) return null;
    const socket: std.posix.socket_t = @intCast(rc);
    var target = std.posix.sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = @bitCast([4]u8{ 127, 0, 0, 1 }),
    };
    if (std.posix.errno(std.posix.system.connect(socket, @ptrCast(&target), @sizeOf(@TypeOf(target)))) != .SUCCESS) {
        _ = std.posix.system.close(socket);
        return null;
    }
    return socket;
}

/// Rotates the share token when its lifetime is over; returns whether it did.
fn rotateIfDue(relay: *Relay, now_ms: i64) bool {
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (now_ms - relay.rotated_at_ms < rotate_seconds * 1000) return false;
    relay.previous = relay.current;
    relay.previous_expires_at_ms = now_ms + grace_ms;
    relay.current = token.rotate();
    relay.rotated_at_ms = now_ms;
    refreshHosts(relay);
    const url = token.url(allocator, relay.hosts.hosts[relay.selected], relay.port, relay.current) catch return false;
    allocator.free(relay.url);
    relay.url = url;
    return true;
}

/// Re-reads the machine's addresses so a VPN coming up or going away shows up;
/// keeps the chosen one when it is still there. Called with the lock held.
fn refreshHosts(relay: *Relay) void {
    var fresh = address.collect(allocator);
    if (fresh.len == 0) {
        fresh.deinit(allocator);
        return;
    }
    const previous = relay.hosts.hosts[relay.selected];
    relay.selected = fresh.indexOf(previous) orelse 0;
    relay.hosts.deinit(allocator);
    relay.hosts = fresh;
}

/// Drops sessions nobody has used for a while.
fn reapIfDue(relay: *Relay, now_ms: i64) void {
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (now_ms - relay.reaped_at_ms < reap_seconds * 1000) return;
    relay.reaped_at_ms = now_ms;
    _ = relay.sessions.reapExpired(now_ms);
}

/// Asks every watcher to redraw, on the main loop.
fn announce(_: ?*anyopaque) callconv(.c) void {
    for (subscribers) |maybe| {
        const watcher = maybe orelse continue;
        watcher.notify(watcher.context);
    }
}

/// Builds a stopped relay with fixed strings, so tests need no sockets.
fn newTestRelay() !*Relay {
    const relay = try allocator.create(Relay);
    var hosts = address.List{};
    hosts.hosts[0] = try allocator.dupeSentinel(u8, "192.168.1.20", 0);
    hosts.raw[0] = @bitCast([4]u8{ 192, 168, 1, 20 });
    hosts.len = 1;
    relay.* = .{
        .hosts = hosts,
        .port = 13180,
        .listener = no_socket,
        .upstream = try allocator.dupeSentinel(u8, "127.0.0.1:13080", 0),
        .upstream_port = 13080,
        .cookie_pair = try allocator.dupeSentinel(u8, "dsh-auth-x=v", 0),
        .url = try allocator.dupeSentinel(u8, "http://192.168.1.20:13180/?token=start", 0),
        .current = "abcdefghijklmnopqrstuv".*,
        .rotated_at_ms = 1_000,
        .reaped_at_ms = 1_000,
    };
    return relay;
}

/// Releases a relay built by `newTestRelay`.
fn destroyTestRelay(relay: *Relay) void {
    relay.deinit();
    allocator.destroy(relay);
}

test "handleRequest redeems one token, then trusts the session cookie" {
    const relay = try newTestRelay();
    defer destroyTestRelay(relay);
    const now_ms = 2_000;

    // The share URL names one address; anything else is a rebinding attempt.
    const foreign = "GET / HTTP/1.1\r\nHost: evil.example\r\n\r\n";
    try std.testing.expectEqual(Outcome.unauthorized, handleRequest(relay, foreign, now_ms));
    // A host name, and this relay's address on another port, are refused too.
    const same_host_other_port = "GET / HTTP/1.1\r\nHost: 192.168.1.20:13181\r\n\r\n";
    try std.testing.expectEqual(Outcome.unauthorized, handleRequest(relay, same_host_other_port, now_ms));
    // The share token is redeemed once and answered with a session cookie.
    const scanned = "GET /?token=abcdefghijklmnopqrstuv HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n\r\n";
    const issued = switch (handleRequest(relay, scanned, now_ms)) {
        .redeemed => |pair| pair,
        else => return error.TestUnexpectedResult,
    };
    defer allocator.free(issued);

    // The cookie works afterwards, even though the token is now spent.
    const returned = try std.fmt.allocPrintSentinel(
        allocator,
        "GET / HTTP/1.1\r\nHost: 192.168.1.20:13180\r\nCookie: {s}\r\n\r\n",
        .{issued},
        0,
    );
    defer allocator.free(returned);
    try std.testing.expectEqual(Outcome.forward, handleRequest(relay, returned, now_ms));
    // Without the cookie the same request is refused.
    const anonymous = "GET / HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n\r\n";
    try std.testing.expectEqual(Outcome.unauthorized, handleRequest(relay, anonymous, now_ms));
    // A spent token does not buy a second session.
    try std.testing.expectEqual(Outcome.unauthorized, handleRequest(relay, "GET /?token=zzzzzzzzzzzzzzzzzzzzzz HTTP/1.1\r\nHost: 192.168.1.20:13180\r\n\r\n", now_ms));
}

test "rotateIfDue replaces the token, keeps the old one briefly, and rewrites the URL" {
    const relay = try newTestRelay();
    defer destroyTestRelay(relay);

    try std.testing.expect(!rotateIfDue(relay, 1_500));
    try std.testing.expect(rotateIfDue(relay, 31_000));
    try std.testing.expect(relay.previous != null);
    try std.testing.expect(!std.mem.eql(u8, &relay.current, &"abcdefghijklmnopqrstuv".*));
    // The URL follows the selected address, which rotation re-reads from the host.
    try std.testing.expect(std.mem.indexOf(u8, relay.url, ":13180/?token=") != null);
    try std.testing.expect(std.mem.endsWith(u8, relay.url, &relay.current));

    // The old token keeps working inside the grace window and stops after it.
    try std.testing.expect(acceptedToken(relay, &"abcdefghijklmnopqrstuv".*, 32_000));
    try std.testing.expect(acceptedToken(relay, &"abcdefghijklmnopqrstuv".*, 41_000));
    try std.testing.expect(!acceptedToken(relay, &"abcdefghijklmnopqrstuv".*, 41_001));
    try std.testing.expect(acceptedToken(relay, &relay.current, 90_000));
    try std.testing.expect(!acceptedToken(relay, "not-a-token-at-all-xxx", 90_000));
}
test "repoint moves the URL to another address" {
    const relay = try newTestRelay();
    defer destroyTestRelay(relay);
    relay.hosts.hosts[1] = try allocator.dupeSentinel(u8, "100.65.133.104", 0);
    relay.hosts.raw[1] = @bitCast([4]u8{ 100, 65, 133, 104 });
    relay.hosts.len = 2;

    // Only the address in the URL changes; the port and token stay.
    try std.testing.expect(repoint(relay, 1));
    const url = relay.url;
    try std.testing.expectEqualStrings(
        "http://100.65.133.104:13180/?token=abcdefghijklmnopqrstuv",
        url,
    );
    try std.testing.expectEqual(@as(usize, 1), relay.selected);
    // An index that is not offered, or the current one, leaves the URL alone.
    try std.testing.expect(!repoint(relay, 7));
    try std.testing.expect(!repoint(relay, 1));
    try std.testing.expectEqual(@as(usize, 1), relay.selected);
}
test "relay end to end: redeem the token, then ride the session cookie" {
    const fake = try FakeUpstream.start();
    defer fake.stop();
    var hosts = address.collect(allocator);
    const available = hosts.len;
    hosts.deinit(allocator);
    if (available == 0) return error.SkipZigTest;
    start(.{ .port = fake.port, .cookie_pair = "dsh-auth-x=v" }) catch return error.SkipZigTest;
    defer stop();
    const url = shareUrl().?;
    defer allocator.free(url);
    const slash = std.mem.lastIndexOfScalar(u8, url, '/').?;
    const authority_string = url[std.mem.indexOf(u8, url, "://").? + 3 .. slash];
    const port = try std.fmt.parseInt(u16, authority_string[std.mem.lastIndexOfScalar(u8, authority_string, ':').? + 1 ..], 10);
    const token_text = url[std.mem.indexOf(u8, url, "token=").? + 6 ..];
    const scanned = try std.fmt.allocPrintSentinel(allocator, "GET /?token={s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ token_text, authority_string }, 0);
    defer allocator.free(scanned);
    const answer = try roundTrip(port, scanned);
    defer allocator.free(answer);
    try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 303"));
    const at = std.mem.indexOf(u8, answer, "dsh-share=").?;
    const pair = answer[at..std.mem.indexOfScalarPos(u8, answer, at, ';').?];
    const returning = try std.fmt.allocPrintSentinel(allocator, "GET / HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nConnection: close\r\n\r\n", .{ authority_string, pair }, 0);
    defer allocator.free(returning);
    const forwarded = try roundTrip(port, returning);
    defer allocator.free(forwarded);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "200 OK") != null);
    try std.testing.expect(fake.saw_cookie.load(.acquire));
    // A request without the cookie is refused.
    const anonymous = try std.fmt.allocPrintSentinel(allocator, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{authority_string}, 0);
    defer allocator.free(anonymous);
    const denied = try roundTrip(port, anonymous);
    defer allocator.free(denied);
    try std.testing.expect(std.mem.startsWith(u8, denied, "HTTP/1.1 401"));
}

/// Local stand-in for `dsh web`.
const FakeUpstream = struct {
    /// Listening socket on loopback.
    listener: std.posix.socket_t,
    /// Port the relay forwards to.
    port: u16,
    /// Set when a forwarded request carried a `dsh web` cookie.
    saw_cookie: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Accept thread, joined by `stop` so it cannot touch freed memory.
    thread: ?std.Thread = null,

    /// Binds a loopback port and serves on a detached thread.
    fn start() !*FakeUpstream {
        const server = try allocator.create(FakeUpstream);
        const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
        if (std.posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
        server.listener = @intCast(rc);
        var any = std.posix.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        _ = std.posix.system.bind(server.listener, @ptrCast(&any), @sizeOf(@TypeOf(any)));
        _ = std.posix.system.listen(server.listener, 8);
        var length: std.posix.socklen_t = @sizeOf(@TypeOf(any));
        _ = std.posix.system.getsockname(server.listener, @ptrCast(&any), &length);
        server.port = std.mem.bigToNative(u16, any.port);
        server.thread = try std.Thread.spawn(.{}, FakeUpstream.serve, .{server});
        return server;
    }

    /// Answers every request with a fixed body.
    fn serve(self: *FakeUpstream) void {
        while (true) {
            const rc = std.posix.system.accept4(self.listener, null, null, std.posix.SOCK.CLOEXEC);
            if (std.posix.errno(rc) != .SUCCESS) return;
            const client: std.posix.socket_t = @intCast(rc);
            var buffer: [4096]u8 = undefined;
            const size = std.posix.read(client, &buffer) catch 0;
            if (http.headerValue(buffer[0..size], "cookie")) |value| {
                if (std.mem.indexOf(u8, value, "dsh-auth-") != null) self.saw_cookie.store(true, .release);
            }
            const reply = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nfake";
            _ = std.posix.system.sendto(client, reply, reply.len, std.posix.MSG.NOSIGNAL, null, 0);
            _ = std.posix.system.close(client);
        }
    }

    /// Stops the stand-in server.
    fn stop(self: *FakeUpstream) void {
        _ = std.posix.system.shutdown(self.listener, std.posix.SHUT.RDWR);
        if (self.thread) |thread| thread.join();
        _ = std.posix.system.close(self.listener);
        allocator.destroy(self);
    }
};

/// Sends one raw request through the relay and reads the whole answer.
fn roundTrip(port: u16, request: []const u8) ![]u8 {
    const socket = connectTo(port) orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(socket);
    try writeAll(socket, request);
    var answer: std.ArrayList(u8) = .empty;
    errdefer answer.deinit(allocator);
    var buffer: [4096]u8 = undefined;
    while (true) {
        const size = std.posix.read(socket, &buffer) catch break;
        if (size == 0) break;
        try answer.appendSlice(allocator, buffer[0..size]);
    }
    return answer.toOwnedSlice(allocator);
}
