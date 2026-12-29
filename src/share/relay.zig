//! Shares this machine's `dsh web` with the local network. A visitor proves
//! itself once by redeeming a rotating token, then rides a per-device session
//! the relay checks on its own; every forwarded request is rewritten to look
//! like it came from loopback, which is what `dsh web` trusts.
const std = @import("std");
const glib = @import("glib");
const zio = @import("zio");
const address = @import("address.zig");
const http = @import("http.zig");
const proxy = @import("proxy.zig");
const session = @import("session.zig");
const token = @import("token.zig");

const allocator = std.heap.page_allocator;

/// Seconds a share token stays valid before it is rotated.
const rotate_seconds = 30;
/// Milliseconds a rotated-out token keeps working, so a code scanned just before
/// the rotation still works.
const grace_ms: i64 = 10_000;
/// Seconds between sweeps for idle sessions.
const reap_seconds = 15;
/// Forwarded connections served at once.
const max_connections = 32;
/// Watchers that redraw when the share URL changes.
const subscriber_capacity = 8;

/// Where to forward and what to sign for, resolved by the connection layer.
pub const Local = struct {
    /// Loopback port of the local `dsh web`.
    port: u16,
    /// Signed `dsh web` cookie installed on every forwarded request.
    cookie_pair: [:0]const u8,
    /// External listener observed at attachment.
    listener: @import("../connect/user_dsh.zig").Listener = .{},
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

/// Guards the mutable half of a relay. Every holder finishes in microseconds
/// and never waits on a socket, so a short spin beats a futex here.
/// `std.Thread.Mutex` is not in this Zig.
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

/// The running relay. Everything it owns is freed by `stop`.
const Relay = struct {
    /// Origin whose local dsh web this relay serves.
    origin: [:0]u8,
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
    /// Original socket identity copied into each upstream request.
    original: @import("../connect/user_dsh.zig").Listener = .{},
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
    /// Guards the token, the session table, and the URL.
    mutex: Mutex = .{},
    /// Connections that hold a slot, so new ones are refused past the cap.
    inflight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Set by `stop`; the accept loop answers by returning.
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Background thread that runs the runtime; joined by `stop`.
    runner: ?std.Thread = null,

    /// Releases every allocation of a stopped relay.
    fn deinit(self: *Relay) void {
        allocator.free(self.origin);
        self.hosts.deinit(allocator);
        allocator.free(self.upstream);
        allocator.free(self.cookie_pair);
        allocator.free(self.url);
    }
};

/// Running relays keyed by origin. Heap-allocated because connection tasks
/// keep a pointer to the relay that outlives a tab.
const max_relays = 16;
var active: [max_relays]?*Relay = @splat(null);

/// Finds the running relay for `origin`.
fn find(origin: []const u8) ?*Relay {
    for (active) |maybe| {
        const relay = maybe orelse continue;
        if (std.mem.eql(u8, relay.origin, origin)) return relay;
    }
    return null;
}
/// Registered watchers, kept apart from `active` so a dialog can subscribe first.
var subscribers: [subscriber_capacity]?Subscriber = @splat(null);

/// Starts sharing for `origin`; does nothing when that origin is already shared.
pub fn start(origin: [:0]const u8, local: Local) Failure!void {
    if (find(origin) != null) return;
    var slot: ?usize = null;
    for (&active, 0..) |maybe, index| {
        if (maybe == null) {
            slot = index;
            break;
        }
    }
    const index = slot orelse return error.StartFailed;
    var hosts = address.collect(allocator);
    if (hosts.len == 0) {
        hosts.deinit(allocator);
        return error.NoNetwork;
    }
    const bound = proxy.bind() catch |failure| {
        hosts.deinit(allocator);
        return failure;
    };
    const relay = try create(hosts, bound, local, origin);
    relay.runner = std.Thread.spawn(.{}, run, .{relay}) catch {
        _ = std.posix.system.close(relay.listener);
        relay.deinit();
        allocator.destroy(relay);
        return error.StartFailed;
    };
    active[index] = relay;
    announce();
}

/// Builds a relay around the addresses it may be reached on and a bound
/// listening socket, releasing both when any allocation fails.
fn create(hosts: address.List, bound: proxy.Bound, local: Local, origin: [:0]const u8) Failure!*Relay {
    errdefer {
        var owned = hosts;
        owned.deinit(allocator);
    }
    errdefer _ = std.posix.system.close(bound.socket);
    const origin_copy = allocator.dupeSentinel(u8, origin, 0) catch return error.OutOfMemory;
    errdefer allocator.free(origin_copy);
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
        .origin = origin_copy,
        .hosts = hosts,
        .port = bound.port,
        .listener = bound.socket,
        .upstream = upstream,
        .upstream_port = local.port,
        .original = local.listener,
        .cookie_pair = cookie_pair,
        .url = url,
        .current = current,
        .rotated_at_ms = now_ms,
        .reaped_at_ms = now_ms,
    };
    return relay;
}

/// Stops sharing for `origin` and releases its port; safe when not running.
pub fn stop(origin: []const u8) void {
    var index: ?usize = null;
    for (active, 0..) |maybe, i| {
        if (maybe) |relay| {
            if (std.mem.eql(u8, relay.origin, origin)) {
                index = i;
                break;
            }
        }
    }
    stopSlot(index orelse return);
}

/// Stops the relay occupying `slot` and frees it.
fn stopSlot(slot: usize) void {
    const relay = active[slot] orelse return;
    active[slot] = null;
    // One loopback connection the accept loop drops on sight, so the runtime
    // ends without a wake from this thread into the runtime's loop.
    relay.stopping.store(true, .release);
    proxy.poke(relay.port);
    // The runtime cancels every connection before returning, so nothing it
    // started can outlive the relay this thread is about to free.
    if (relay.runner) |runner| runner.join();
    relay.runner = null;
    // The runtime thread hands the listener over or closes it; this only covers
    // a relay that never got that far.
    if (relay.listener != proxy.no_socket) _ = std.posix.system.close(relay.listener);
    relay.deinit();
    allocator.destroy(relay);
    announce();
}

/// Stops every relay before the process exits.
pub fn release() void {
    for (0..active.len) |slot| {
        if (active[slot] != null) stopSlot(slot);
    }
}

/// Returns whether a relay is listening for `origin`.
pub fn isRunning(origin: []const u8) bool {
    return find(origin) != null;
}

/// Returns the URL behind `origin`'s QR code; the caller frees it.
pub fn shareUrl(origin: []const u8) ?[:0]u8 {
    const relay = find(origin) orelse return null;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return allocator.dupeSentinel(u8, relay.url, 0) catch null;
}

/// Returns how many addresses the share offers.
pub fn hostCount(origin: []const u8) usize {
    const relay = find(origin) orelse return 0;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return relay.hosts.len;
}

/// Returns the address at `index`; the caller frees it.
pub fn hostAt(origin: []const u8, index: usize) ?[:0]u8 {
    const relay = find(origin) orelse return null;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (index >= relay.hosts.len) return null;
    return allocator.dupeSentinel(u8, relay.hosts.hosts[index], 0) catch null;
}

/// Returns the position of the address the share URL names.
pub fn selectedHost(origin: []const u8) usize {
    const relay = find(origin) orelse return 0;
    relay.mutex.lock();
    defer relay.mutex.unlock();
    return relay.selected;
}

/// Points the share URL and the QR code at another address; the listener and
/// every connected session stay as they are.
pub fn selectHost(origin: []const u8, index: usize) void {
    const relay = find(origin) orelse return;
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

/// Runs the relay's event loop: accept connections, rotate, and sweep.
fn run(relay: *Relay) void {
    // The runtime stays on this thread, which becomes its main executor, so the
    // GTK main loop never sees a zio task and every spawn below is legal.
    var runtime = zio.Runtime.init(allocator, .{ .executors = .exact(2) }) catch return;
    defer runtime.deinit();
    // The listener was bound before this thread existed so `start` could report
    // a busy port; from here on the runtime owns the descriptor.
    var server = zio.net.Server{ .socket = .{ .handle = relay.listener, .address = undefined } };
    server.socket.setNoDelay(true) catch {};
    relay.listener = proxy.no_socket;
    var group: zio.Group = .init;
    group.spawn(tickLoop, .{relay}) catch {};
    // The accept loop is the main task: it returns once `stop` poke arrives, and
    // cancelling then ends the tick loop and every connection.
    acceptLoop(relay, server, &group) catch {};
    group.cancel();
    server.close();
}

/// Accepts connections until the runtime cancels the loop.
fn acceptLoop(relay: *Relay, server: zio.net.Server, group: *zio.Group) zio.Cancelable!void {
    while (true) {
        const stream = server.accept(.{}) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                if (relay.stopping.load(.acquire)) return;
                // A persistent error such as a full fd table must not spin.
                zio.sleep(zio.Duration.fromMilliseconds(20)) catch return;
                continue;
            },
        };
        if (relay.stopping.load(.acquire)) {
            stream.close();
            return;
        }
        if (relay.inflight.fetchAdd(1, .monotonic) >= max_connections) {
            _ = relay.inflight.fetchSub(1, .monotonic);
            group.spawn(refuse, .{stream}) catch stream.close();
            continue;
        }
        group.spawn(connection, .{ relay, group, stream }) catch {
            _ = relay.inflight.fetchSub(1, .monotonic);
            stream.close();
        };
    }
}

/// Rotates the share token and sweeps sessions while the relay runs.
fn tickLoop(relay: *Relay) zio.Cancelable!void {
    while (true) {
        zio.sleep(zio.Duration.fromMilliseconds(250)) catch return;
        const now_ms = nowMs();
        if (rotateIfDue(relay, now_ms)) _ = glib.idleAddOnce(&announceIdle, null);
        reapIfDue(relay, now_ms);
    }
}

/// Turns a visitor away when every slot is taken.
fn refuse(stream: zio.net.Stream) zio.Cancelable!void {
    defer stream.close();
    proxy.respond(stream, http.unavailable(allocator) catch null);
}

/// Serves one visitor connection until it ends.
fn connection(relay: *Relay, group: *zio.Group, client: zio.net.Stream) zio.Cancelable!void {
    defer _ = relay.inflight.fetchSub(1, .monotonic);
    // A visitor that vanishes mid-request is normal and needs no report.
    const served = serve(relay, group, client) catch return client.close();
    if (served == .closed) client.close();
}

/// Whether a connection still owns its socket or handed it to a tunnel.
const Served = enum {
    /// The connection is over; nothing else holds its socket.
    closed,
    /// An upgraded stream now owns the socket and closes it when it ends.
    handed,
};

/// Serves requests on one connection for as long as both sides allow it.
fn serve(relay: *Relay, group: *zio.Group, client: zio.net.Stream) !Served {
    var buffer: [http.max_head]u8 = undefined;
    var reader = http.Reader{ .stream = client, .buffer = &buffer };
    const target = proxy.Target{
        .host = relay.upstream,
        .port = relay.upstream_port,
        .listener = relay.original,
        .cookie_pair = relay.cookie_pair,
    };
    while (true) {
        const message = try reader.head(.fromMilliseconds(proxy.idle_ms)) orelse return .closed;
        const carried = buffer[0..message.total];
        const head = carried[0..message.head_end];
        switch (handleRequest(relay, head, nowMs())) {
            .unauthorized => {
                proxy.respond(client, http.unauthorized(allocator) catch null);
                return .closed;
            },
            .redeemed => |pair| {
                defer allocator.free(pair);
                proxy.respond(client, http.redirect(allocator, "/", pair) catch null);
                return .closed;
            },
            .forward => {},
        }
        switch (try forwardOne(group, target, client, head, carried[message.head_end..])) {
            .handed => return .handed,
            .close => return .closed,
            .reuse => {
                reader.filled = 0;
                reader.start = 0;
            },
        }
    }
}

/// Forwards one request, refusing a head that frames its body two ways before
/// any byte of it reaches the local server.
fn forwardOne(group: *zio.Group, target: proxy.Target, client: zio.net.Stream, head: []const u8, carried: []const u8) !proxy.Forward {
    if (http.framingConflict(head)) {
        proxy.respond(client, proxy.malformedRequest());
        return .close;
    }
    return proxy.forward(target, group, client, head, carried);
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
    // The rotation tick frees and replaces `hosts` every 30 seconds, so a
    // connection task may only read it under the same lock.
    relay.mutex.lock();
    defer relay.mutex.unlock();
    // A name, not a literal address: a domain can be repointed at any time.
    return relay.hosts.holds(header[0..colon]);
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

/// Writes all of `bytes`, retrying short writes. `MSG_NOSIGNAL` keeps a closed
/// peer from killing the process with `SIGPIPE`. Test client helper only.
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

/// Connects to the relay on loopback, preferring IPv4 because that is where it
/// listens. Test client helper only.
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
    const due = now_ms - relay.rotated_at_ms >= rotate_seconds * 1000;
    relay.mutex.unlock();
    if (!due) return false;
    // Both of these take a system call, so they run before the lock and only
    // the commit holds it; a connection task never spins behind them.
    var fresh = address.collect(allocator);
    const current = token.rotate();
    relay.mutex.lock();
    defer relay.mutex.unlock();
    // Another tick won the race while this one was collecting.
    if (now_ms - relay.rotated_at_ms < rotate_seconds * 1000) {
        fresh.deinit(allocator);
        return false;
    }
    relay.previous = relay.current;
    relay.previous_expires_at_ms = now_ms + grace_ms;
    relay.current = current;
    relay.rotated_at_ms = now_ms;
    claimHosts(relay, &fresh);
    const url = token.url(allocator, relay.hosts.hosts[relay.selected], relay.port, relay.current) catch return true;
    allocator.free(relay.url);
    relay.url = url;
    return true;
}

/// Swaps in freshly collected addresses so a VPN coming up or going away shows
/// up, keeping the chosen one when it is still there. Called with the lock held;
/// `fresh` is consumed either way.
fn claimHosts(relay: *Relay, fresh: *address.List) void {
    if (fresh.len == 0) {
        fresh.deinit(allocator);
        return;
    }
    const previous = relay.hosts.hosts[relay.selected];
    relay.selected = fresh.indexOf(previous) orelse 0;
    relay.hosts.deinit(allocator);
    relay.hosts = fresh.*;
}

/// Drops sessions nobody has used for a while.
fn reapIfDue(relay: *Relay, now_ms: i64) void {
    relay.mutex.lock();
    defer relay.mutex.unlock();
    if (now_ms - relay.reaped_at_ms < reap_seconds * 1000) return;
    relay.reaped_at_ms = now_ms;
    _ = relay.sessions.reapExpired(now_ms);
}

/// Main-loop wrapper for announce.
fn announceIdle(_: ?*anyopaque) callconv(.c) void {
    announce();
}

/// Asks every watcher to redraw, on the main loop.
fn announce() void {
    for (subscribers) |maybe| {
        const watcher = maybe orelse continue;
        watcher.notify(watcher.context);
    }
}

/// Builds a stopped relay with fixed strings, so tests need no sockets.
const test_origin: [:0]const u8 = "http://127.0.0.1:13080";

/// Builds a stopped relay with fixed strings, so tests need no sockets.
fn newTestRelay() !*Relay {
    const relay = try allocator.create(Relay);
    var hosts = address.List{};
    hosts.hosts[0] = try allocator.dupeSentinel(u8, "192.168.1.20", 0);
    hosts.raw[0] = @bitCast([4]u8{ 192, 168, 1, 20 });
    hosts.len = 1;
    relay.* = .{
        .origin = try allocator.dupeSentinel(u8, test_origin, 0),
        .hosts = hosts,
        .port = 13180,
        .listener = proxy.no_socket,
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
/// Starts a relay in front of the fake upstream, skipping without addresses.
fn startTestRelay(port: u16) !void {
    var hosts = address.collect(allocator);
    const available = hosts.len;
    hosts.deinit(allocator);
    if (available == 0) return error.SkipZigTest;
    start(test_origin, .{ .port = port, .cookie_pair = "dsh-auth-x=v" }) catch return error.SkipZigTest;
}

/// A visitor that has redeemed the token, with what its requests need.
const Visitor = struct {
    /// Port the relay listens on.
    port: u16,
    /// `host:port` the visitor typed, as it appears in the URL.
    authority: []u8,
    /// Cookie pair the redemption handed back.
    pair: []u8,

    /// Releases what opening the session allocated.
    fn deinit(self: Visitor) void {
        allocator.free(self.authority);
        allocator.free(self.pair);
    }
};

/// Starts a relay in front of `fake`, redeems its token, and returns the visitor.
fn joinAsVisitor(fake: *FakeUpstream) !Visitor {
    try startTestRelay(fake.port);
    const url = shareUrl(test_origin).?;
    defer allocator.free(url);
    const slash = std.mem.lastIndexOfScalar(u8, url, '/').?;
    const authority = url[std.mem.indexOf(u8, url, "://").? + 3 .. slash];
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':').?;
    const port = try std.fmt.parseInt(u16, authority[colon + 1 ..], 10);
    const token_text = url[std.mem.indexOf(u8, url, "token=").? + 6 ..];
    const scanned = try std.fmt.allocPrintSentinel(allocator, "GET /?token={s} HTTP/1.1\r\nHost: {s}\r\nConnection: close\r\n\r\n", .{ token_text, authority }, 0);
    defer allocator.free(scanned);
    const answer = try roundTrip(port, scanned);
    defer allocator.free(answer);
    const at = std.mem.indexOf(u8, answer, "dsh-share=") orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfScalarPos(u8, answer, at, ';') orelse answer.len;
    const pair = try allocator.dupe(u8, answer[at..end]);
    errdefer allocator.free(pair);
    const authority_copy = try allocator.dupe(u8, authority);
    return .{ .port = port, .authority = authority_copy, .pair = pair };
}

/// A fake upstream, the relay in front of it, and one visitor socket.
const Wiring = struct {
    /// The fake `dsh web` the relay forwards to.
    fake: *FakeUpstream,
    /// The visitor the relay admitted.
    visitor: Visitor,
    /// Connection to the relay as that visitor.
    socket: std.posix.socket_t,
    /// Bytes the visitor has received so far.
    answer: std.ArrayList(u8) = .empty,

    /// Starts the fake, the relay, and one visitor socket.
    fn start(keep_alive: bool, upgrade_banner: bool) !Wiring {
        const fake = try FakeUpstream.start(keep_alive, upgrade_banner);
        errdefer fake.stop();
        const visitor = try joinAsVisitor(fake);
        errdefer {
            stop(test_origin);
            visitor.deinit();
        }
        const socket = connectTo(visitor.port) orelse return error.SkipZigTest;
        return .{ .fake = fake, .visitor = visitor, .socket = socket };
    }

    /// Closes the socket, stops the relay and fake, and frees the visitor.
    fn deinit(self: *Wiring) void {
        self.answer.deinit(allocator);
        _ = std.posix.system.close(self.socket);
        stop(test_origin);
        self.fake.stop();
        self.visitor.deinit();
    }
};

/// Sends `text` as a visitor request and reads until `needle` appears `want` times.
fn ask(wiring: *Wiring, comptime text: []const u8, needle: []const u8, want: usize) !void {
    const request = try visitorRequest(wiring.visitor, text);
    defer allocator.free(request);
    try exchange(wiring.socket, request, &wiring.answer, needle, want);
}

/// Builds a request carrying `visitor`'s cookie, with `text` as the rest.
fn visitorRequest(visitor: Visitor, comptime text: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, text, .{ visitor.authority, visitor.pair }, 0);
}

/// Sends one request and reads until the answer holds `want` copies of `needle`.
fn exchange(socket: std.posix.socket_t, request: []const u8, answer: *std.ArrayList(u8), needle: []const u8, want: usize) !void {
    try writeAll(socket, request);
    var buffer: [4096]u8 = undefined;
    while (std.mem.count(u8, answer.items, needle) < want) {
        const size = try std.posix.read(socket, &buffer);
        if (size == 0) return error.TestUnexpectedResult;
        try answer.appendSlice(allocator, buffer[0..size]);
    }
}

test "relay end to end: redeem the token, then ride the session cookie" {
    var wiring = try Wiring.start(false, false);
    defer wiring.deinit();
    const returning = try visitorRequest(wiring.visitor, "GET / HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nConnection: close\r\n\r\n");
    defer allocator.free(returning);
    const forwarded = try roundTrip(wiring.visitor.port, returning);
    defer allocator.free(forwarded);
    try std.testing.expect(std.mem.indexOf(u8, forwarded, "200 OK") != null);
    try std.testing.expect(wiring.fake.saw_cookie.load(.acquire));
    // A request without the cookie is refused.
    const anonymous = try std.fmt.allocPrintSentinel(allocator, "GET / HTTP/1.1\r\nHost: {s}\r\n\r\n", .{wiring.visitor.authority}, 0);
    defer allocator.free(anonymous);
    const denied = try roundTrip(wiring.visitor.port, anonymous);
    defer allocator.free(denied);
    try std.testing.expect(std.mem.startsWith(u8, denied, "HTTP/1.1 401"));
}

test "relay keeps a visitor connection alive until the visitor closes it" {
    var wiring = try Wiring.start(true, false);
    defer wiring.deinit();
    try ask(&wiring, "GET /a HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\n\r\n", "fake", 1);
    // The same connection must still carry a request that ends it.
    try ask(&wiring, "GET /b HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nConnection: close\r\n\r\n", "fake", 2);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wiring.answer.items, "200 OK"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, wiring.answer.items, "fake"));
}

/// Local stand-in for `dsh web`.
const FakeUpstream = struct {
    /// Listening socket on loopback.
    listener: std.posix.socket_t,
    /// Port the relay forwards to.
    port: u16,
    /// Set when a forwarded request carried a `dsh web` cookie.
    saw_cookie: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Whether replies invite another request on the same connection.
    keep_alive: bool = false,
    /// Whether the `101` answer carries a first frame in the same send.
    upgrade_banner: bool = false,
    /// Accept thread, joined by `stop` so it cannot touch freed memory.
    thread: ?std.Thread = null,

    /// Binds a loopback port and serves on a detached thread.
    fn start(keep_alive: bool, upgrade_banner: bool) !*FakeUpstream {
        const server = try allocator.create(FakeUpstream);
        server.keep_alive = keep_alive;
        server.upgrade_banner = upgrade_banner;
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
            // A `POST` gets an interim `100` before the real answer.
            if (std.mem.startsWith(u8, buffer[0..size], "POST ")) {
                const cont = "HTTP/1.1 100 Continue\r\n\r\n";
                _ = std.posix.system.sendto(client, cont.ptr, cont.len, std.posix.MSG.NOSIGNAL, null, 0);
            }
            // An upgrade gets a `101`, then echoes until the relay closes.
            if (http.headerValue(buffer[0..size], "upgrade") != null) {
                const swt = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
                const reply = if (self.upgrade_banner) swt ++ "FIRST-FRAME" else swt;
                _ = std.posix.system.sendto(client, reply.ptr, reply.len, std.posix.MSG.NOSIGNAL, null, 0);
                while (true) {
                    const got = std.posix.read(client, &buffer) catch break;
                    if (got == 0) break;
                    _ = std.posix.system.sendto(client, buffer[0..got].ptr, got, std.posix.MSG.NOSIGNAL, null, 0);
                }
                _ = std.posix.system.close(client);
                continue;
            }
            const reply = if (self.keep_alive)
                "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: keep-alive\r\n\r\nfake"
            else
                "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nfake";
            _ = std.posix.system.sendto(client, reply.ptr, reply.len, std.posix.MSG.NOSIGNAL, null, 0);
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

test "relay answers a HEAD without waiting for a body" {
    var wiring = try Wiring.start(true, false);
    defer wiring.deinit();
    // The fake answers with a body; the relay must not wait for one.
    try ask(&wiring, "HEAD / HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\n\r\n", "200 OK", 1);
}

test "relay skips an interim 100 response" {
    var wiring = try Wiring.start(true, false);
    defer wiring.deinit();
    try ask(&wiring, "POST /api/remote.mux HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nContent-Length: 0\r\n\r\n", "200 OK", 1);
    try exchange(wiring.socket, "", &wiring.answer, "fake", 1);
    // The interim answer never reaches the visitor.
    try std.testing.expect(std.mem.indexOf(u8, wiring.answer.items, "100 Continue") == null);
}

test "relay tunnels an upgraded connection both ways and stop ends it" {
    var wiring = try Wiring.start(false, false);
    defer wiring.deinit();
    const request = try visitorRequest(wiring.visitor, "GET /api/remote.mux HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\n" ++ "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
    defer allocator.free(request);
    try exchange(wiring.socket, request, &wiring.answer, "101 Switching Protocols", 1);
    // A byte the visitor sends after the upgrade reaches the fake and comes back.
    try exchange(wiring.socket, "ping", &wiring.answer, "ping", 1);
    // Both pumps still hold the sockets, so this only returns if cancel reaches
    // them and the last one out closes both.
    stop(test_origin);
    try std.testing.expect(!isRunning(test_origin));
    var buffer: [16]u8 = undefined;
    const size = std.posix.read(wiring.socket, &buffer) catch 0;
    try std.testing.expectEqual(@as(usize, 0), size);
}

test "relay forwards a first frame sent with the 101 response" {
    var wiring = try Wiring.start(false, true);
    defer wiring.deinit();
    // Fail by timeout instead of hanging when the first frame never arrives.
    const timeout = std.posix.timeval{ .sec = 5, .usec = 0 };
    try std.posix.setsockopt(wiring.socket, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    const request = try visitorRequest(wiring.visitor, "GET /api/remote.mux HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\n" ++ "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n");
    defer allocator.free(request);
    try writeAll(wiring.socket, request);
    const head = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
    const banner = "FIRST-FRAME";
    const expected = head ++ banner;
    var buffer: [256]u8 = undefined;
    while (wiring.answer.items.len < expected.len) {
        const size = try std.posix.read(wiring.socket, &buffer);
        if (size == 0) return error.TestUnexpectedResult;
        try wiring.answer.appendSlice(allocator, buffer[0..size]);
    }
    // The banner follows the head terminator with no byte lost in between.
    try std.testing.expectEqualStrings(expected, wiring.answer.items);
    // The upgraded connection still echoes both ways afterwards.
    try exchange(wiring.socket, "ping", &wiring.answer, "ping", 1);
    stop(test_origin);
    try std.testing.expect(!isRunning(test_origin));
    const size = try std.posix.read(wiring.socket, &buffer);
    try std.testing.expectEqual(@as(usize, 0), size);
}

test "relay cancels a visitor that never sent a request" {
    try start(test_origin, .{ .port = 13090, .cookie_pair = "dsh=x" });
    defer stop(test_origin);
    const socket = connectTo(find(test_origin).?.port) orelse return error.SkipZigTest;
    defer _ = std.posix.system.close(socket);
    stop(test_origin);
    try std.testing.expect(!isRunning(test_origin));
    var buffer: [16]u8 = undefined;
    const size = std.posix.read(socket, &buffer) catch 0;
    try std.testing.expectEqual(@as(usize, 0), size);
}

test "relay refuses a body framed two ways" {
    var wiring = try Wiring.start(false, false);
    defer wiring.deinit();
    const request = try visitorRequest(wiring.visitor, "POST / HTTP/1.1\r\nHost: {s}\r\nCookie: {s}\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\nabcd");
    defer allocator.free(request);
    const answer = try roundTrip(wiring.visitor.port, request);
    defer allocator.free(answer);
    try std.testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 400"));
}

/// Count changes delivered to one dialog by the application-wide relay.
fn countChanges(ctx: ?*anyopaque) callconv(.c) void {
    const count: *usize = @ptrCast(@alignCast(ctx.?));
    count.* += 1;
}

test "relay notifies both dialogs and a second start keeps the original target" {
    var counts = [_]usize{ 0, 0 };
    const first = subscribe(countChanges, &counts[0]).?;
    defer unsubscribe(first);
    const second = subscribe(countChanges, &counts[1]).?;
    defer unsubscribe(second);
    try startTestRelay(13080);
    defer stop(test_origin);
    try startTestRelay(13081);
    try std.testing.expectEqual(13080, find(test_origin).?.upstream_port);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, &counts);
    stop(test_origin);
    try std.testing.expectEqualSlices(usize, &.{ 2, 2 }, &counts);
}

test "relay stops and releases its port" {
    try start(test_origin, .{ .port = 13080, .cookie_pair = "dsh=x" });
    defer stop(test_origin);
    const port = find(test_origin).?.port;
    try std.testing.expect(isRunning(test_origin));
    stop(test_origin);
    try std.testing.expect(!isRunning(test_origin));
    const again = proxy.open(port) orelse return error.PortStillBound;
    _ = std.posix.system.close(again);
}

test "relays stay isolated per origin" {
    const other: [:0]const u8 = "http://127.0.0.1:13081";
    start(test_origin, .{ .port = 13080, .cookie_pair = "dsh=x" }) catch return error.SkipZigTest;
    defer stop(test_origin);
    start(other, .{ .port = 13081, .cookie_pair = "dsh=y" }) catch return error.SkipZigTest;
    defer stop(other);
    try std.testing.expect(isRunning(test_origin) and isRunning(other));
    stop(test_origin);
    try std.testing.expect(!isRunning(test_origin) and isRunning(other));
    stop(other);
    try std.testing.expect(!isRunning(other));
}
