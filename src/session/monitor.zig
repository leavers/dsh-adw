//! Local dsh liveness subscriptions. All state belongs to the default main loop.
const std = @import("std");
const glib = @import("glib");
const gio = @import("gio");
const probe = @import("../connect/probe.zig");

/// Returns an owned target key or error.NotLocal for ineligible addresses.
pub const normalize = probe.normalize;

const allocator = if (@import("builtin").is_test) std.testing.allocator else std.heap.c_allocator;
const poll_interval_us = 5 * std.time.us_per_s;
const max_active = 3;
const Notify = *const fn (*anyopaque, probe.Status, bool, u64) void;

/// One caller, valid only until it unsubscribes.
const Observer = struct {
    /// Increasing ID also bounds the notification snapshot.
    id: u64,
    /// Borrowed until unsubscribe.
    context: *anyopaque,
    /// Runs on the main loop.
    notify: Notify,
    /// Only samples received since this subscription count towards a failure.
    failed: bool = false,
};

/// Remains registered until the last worker returns, including during cancellation.
const Target = struct {
    /// Owned normalized address, also borrowed by the worker.
    url: [:0]u8,
    /// Subscriptions sharing one request.
    observers: std.ArrayList(Observer) = .empty,
    /// Next start time in monotonic microseconds.
    due: i64,
    /// Only subscriptions present when this request started can receive its result.
    limit: u64 = 0,
    /// Bound indirect effects on shares and closed tabs to pre-probe handshakes.
    binding_limit: u64 = 0,
    /// Non-null from dispatch through the end of notification.
    cancel: ?*gio.Cancellable = null,
    /// Application held for this worker, absent in standalone tests.
    app: ?*gio.Application = null,
    /// Written by the worker before scheduling delivery.
    result: probe.Status = undefined,

    /// The callback may remove any observer or append a new one, reallocating the list.
    fn publish(self: *Target) void {
        // The original observer may have closed while a copy kept this request alive.
        if (self.result == .foreign) {
            if (onForeign) |reject| reject(self.url, self.binding_limit);
        }
        const failed = self.result != .healthy and self.result != .auth;
        var visited: u64 = 0;
        while (true) {
            for (self.observers.items) |*observer| {
                if (observer.id >= self.limit or observer.id <= visited) continue;
                visited = observer.id;
                const confirmed = !failed or observer.failed;
                observer.failed = failed;
                observer.notify(observer.context, self.result, confirmed, self.binding_limit);
                break;
            } else return;
        }
    }
};

/// Address-level rejection is independent of individual subscription lifetimes.
pub var onForeign: ?*const fn ([]const u8, u64) void = null;
var targets: std.ArrayList(*Target) = .empty;
var next_id: u64 = 1;
var active: usize = 0;
var timer: c_uint = 0;
var stopped = false;

/// Session callbacks must not recreate subscriptions while shutdown holds drain.
pub fn isStopped() bool {
    return stopped;
}

/// Report every sample so observers can check listener identity even on a 200.
/// Callbacks receive confirmation after two failures and the dispatch-time binding limit.
pub fn subscribe(target: []const u8, context: *anyopaque, notify: Notify) ?u64 {
    if (stopped) return null;
    const key = normalize(allocator, target) catch return null;
    const entry = for (targets.items) |existing| {
        if (std.mem.eql(u8, existing.url, key)) {
            allocator.free(key);
            break existing;
        }
    } else blk: {
        const fresh = allocator.create(Target) catch {
            allocator.free(key);
            return null;
        };
        fresh.* = .{ .url = key, .due = glib.getMonotonicTime() };
        targets.append(allocator, fresh) catch {
            allocator.free(key);
            allocator.destroy(fresh);
            return null;
        };
        break :blk fresh;
    };
    const id = next_id;
    entry.observers.append(allocator, .{ .id = id, .context = context, .notify = notify }) catch {
        collect();
        return null;
    };
    next_id += 1;
    // Coalesce observers added in the same main-loop turn before dispatch.
    if (entry.observers.items.len == 1 and entry.cancel == null and active < max_active) {
        if (timer != 0) _ = glib.Source.remove(timer);
        timer = glib.idleAddOnce(wake, null);
    }
    return id;
}

/// Prevents any subsequent callback for this ID, including during notification.
pub fn unsubscribe(id: u64) void {
    for (targets.items) |entry| {
        for (entry.observers.items, 0..) |observer, i| {
            if (observer.id != id) continue;
            _ = entry.observers.orderedRemove(i);
            collect();
            schedule();
            return;
        }
    }
}

/// Reject new work and release all callers. Existing application holds drain
/// when the cancellation completions arrive on the main loop.
pub fn shutdown() void {
    stopped = true;
    for (targets.items) |entry| entry.observers.clearRetainingCapacity();
    collect();
    schedule();
}

/// Cancel unused requests but keep the key reserved until completion, so a
/// rapid unsubscribe/resubscribe cannot overlap probes for the same target.
fn collect() void {
    var i = targets.items.len;
    while (i != 0) {
        i -= 1;
        const entry = targets.items[i];
        if (entry.observers.items.len != 0) continue;
        if (entry.cancel) |cancel| {
            cancel.cancel();
            entry.due = glib.getMonotonicTime();
            continue;
        }
        _ = targets.orderedRemove(i);
        entry.observers.deinit(allocator);
        allocator.free(entry.url);
        allocator.destroy(entry);
    }
    if (targets.items.len == 0) targets.clearAndFree(allocator);
}

/// Oldest due time wins even if new targets arrive continuously. A completion
/// pumps the queue again when all three slots are occupied.
fn schedule() void {
    if (timer != 0) {
        _ = glib.Source.remove(timer);
        timer = 0;
    }
    while (active < max_active) {
        var first: ?*Target = null;
        for (targets.items) |entry| {
            if (entry.cancel != null) continue;
            if (first == null or entry.due < first.?.due) first = entry;
        }
        const entry = first orelse return;
        const now = glib.getMonotonicTime();
        if (entry.due > now) {
            timer = glib.timeoutAddOnce(@intCast(@divTrunc(entry.due - now + 999, 1000)), wake, null);
            return;
        }
        dispatch(entry, now);
    }
}

/// Freeze both the observer list and the bindings a response may invalidate.
fn dispatch(entry: *Target, now: i64) void {
    entry.limit = next_id;
    entry.binding_limit = @import("load.zig").bindingLimit();
    entry.due = now + poll_interval_us;
    entry.cancel = gio.Cancellable.new();
    entry.app = gio.Application.getDefault();
    if (entry.app) |app| app.hold();
    active += 1;
    const thread = std.Thread.spawn(.{}, run, .{entry}) catch {
        entry.result = .offline;
        _ = glib.idleAddOnce(deliver, entry);
        return;
    };
    thread.detach();
}

/// The one-shot timer expires before the queue is examined again.
fn wake(_: ?*anyopaque) callconv(.c) void {
    timer = 0;
    schedule();
}

/// The worker only borrows the URL and cancellation token.
fn run(entry: *Target) void {
    entry.result = probe.check(allocator, entry.url, null, .{ .cancel = entry.cancel });
    _ = glib.idleAddOnce(deliver, entry);
}

/// Keep the slot occupied throughout notification so reentrant calls cannot
/// release the target or start another probe before the callback returns.
fn deliver(data: ?*anyopaque) callconv(.c) void {
    const entry: *Target = @ptrCast(@alignCast(data.?));
    const app = entry.app;
    const cancel = entry.cancel.?;
    if (cancel.isCancelled() == 0) entry.publish();
    @import("gobject").Object.unref(@ptrCast(cancel));
    entry.cancel = null;
    active -= 1;
    collect();
    schedule();
    if (app) |application| application.release();
}

test "normalize coalesces local origins without credentials and keeps the service path" {
    const alloc = std.testing.allocator;
    const clean = try normalize(alloc, "HTTP://u:p@LOCALHOST:80/web/?token=test#x");
    defer alloc.free(clean);
    try std.testing.expectEqualStrings("http://localhost/web/", clean);
    const v6 = try normalize(alloc, "https://[::1]:443");
    defer alloc.free(v6);
    try std.testing.expectEqualStrings("https://[::1]/", v6);
    const v4 = try normalize(alloc, "http://127.255.0.2:3010/");
    defer alloc.free(v4);
    try std.testing.expectEqualStrings("http://127.255.0.2:3010/", v4);
    for ([_][]const u8{ "http://localhost.example", "https://127.1", "http://127.0.0.1@outside/", "http://127.0.0.256/", "ftp://localhost/", "http://[::2]/", "http://[::1].example/", "http://[::1]evil:80/", "http://localhost:1_2/" }) |remote| {
        try std.testing.expectError(error.NotLocal, normalize(alloc, remote));
    }
}

/// Drive the main context while waiting for the next local request.
fn acceptProbe(server: *std.Io.net.Server) !std.Io.net.Stream {
    const deadline = glib.getMonotonicTime() + 8_000_000;
    var fds = [_]std.posix.pollfd{.{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    while (glib.getMonotonicTime() < deadline) {
        _ = glib.MainContext.iteration(null, 0);
        if (try std.posix.poll(&fds, 1) != 0) return server.accept(std.testing.io);
    }
    return error.NoRequest;
}

/// Answer and close one probe, returning its path for assertions.
fn respond(client: std.Io.net.Stream, response: []const u8, buf: []u8) ![]const u8 {
    const io = std.testing.io;
    defer client.close(io);
    var reader = client.reader(io, buf);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    var writer = client.writer(io, &.{});
    try writer.interface.writeAll(response);
    return line[4..std.mem.indexOfScalarPos(u8, line, 4, ' ').?];
}

const challenge = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\ndsh web authentication required";

/// Remove both subscriptions from inside the first callback.
const Listener = struct {
    /// Two peers sharing one probe.
    ids: [2]u64 = undefined,
    /// Callbacks received before removal.
    calls: u32 = 0,
    /// Last status delivered to the pair.
    status: ?probe.Status = null,

    /// Unsubscribe while the observer list is being traversed.
    fn changed(context: *anyopaque, status: probe.Status, confirmed: bool, _: u64) void {
        if (!confirmed) return;
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.status = status;
        for (self.ids) |id| unsubscribe(id);
    }
};

test "subscribe waits for two failures and a callback can remove itself and its peer" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://{f}/web?token=test", .{server.socket.address});
    var observer: Listener = .{};
    try std.testing.expect(subscribe("https://example.org/", &observer, Listener.changed) == null);
    for (&observer.ids) |*id| id.* = subscribe(url, &observer, Listener.changed).?;
    defer for (observer.ids) |id| unsubscribe(id);
    var request: [4096]u8 = undefined;
    const wrong = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n";
    for (0..2) |_| {
        const client = try acceptProbe(&server);
        try std.testing.expectEqualStrings("/web", try respond(client, wrong, &request));
        try std.testing.expectEqual(0, observer.calls);
    }
    const deadline = glib.getMonotonicTime() + 2_000_000;
    while (observer.calls == 0 and glib.getMonotonicTime() < deadline) {
        _ = glib.MainContext.iteration(null, 0);
        glib.usleep(1000);
    }
    try std.testing.expectEqual(1, observer.calls);
    try std.testing.expectEqual(probe.Status.foreign, observer.status.?);
}

/// Count open descriptors after each round has released its connections.
fn descriptorCount() !usize {
    const io = std.testing.io;
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    return count;
}

/// Count delivered results without assuming a worker completion order.
const Results = struct {
    /// Expected authentication challenges.
    auth: usize = 0,
    /// Replies other than a challenge.
    other: usize = 0,
    /// Confirmed results delivered to this observer.
    confirmed: usize = 0,

    /// Record every callback for the round.
    fn changed(context: *anyopaque, status: probe.Status, confirmed: bool, _: u64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (confirmed) self.confirmed += 1;
        if (status == .auth) self.auth += 1 else self.other += 1;
    }

    /// Drive deliveries with a bound on missing callbacks.
    fn wait(self: *@This(), expected: usize) !void {
        const deadline = glib.getMonotonicTime() + 2_000_000;
        while (self.auth + self.other < expected and glib.getMonotonicTime() < deadline) {
            if (glib.MainContext.iteration(null, 0) == 0) glib.usleep(100);
        }
        try std.testing.expectEqual(expected, self.auth);
        try std.testing.expectEqual(0, self.other);
    }
};

/// Hold a full batch open so the observed concurrency is independent of timing.
fn checkBatch(server: *std.Io.net.Server, seen: *[12]bool) !void {
    var streams: [3]std.Io.net.Stream = undefined;
    for (&streams) |*stream| stream.* = try acceptProbe(server);
    var fds = [_]std.posix.pollfd{.{ .fd = server.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(0, try std.posix.poll(&fds, 1));
    var buf: [4096]u8 = undefined;
    for (streams) |stream| {
        const path = try respond(stream, challenge, &buf);
        const i = try std.fmt.parseInt(usize, path[1..], 10);
        try std.testing.expect(i < seen.len and !seen[i]);
        seen[i] = true;
    }
}

test "subscribe shares 12 targets fairly in batches of three for 100 rounds without fd growth" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var warm: usize = 0;
    for (0..100) |round| {
        var results: Results = .{};
        var ids: [24]u64 = @splat(0);
        defer for (ids) |id| unsubscribe(id);
        var seen: [12]bool = @splat(false);
        for (&ids, 0..) |*id, index| {
            var buf: [128]u8 = undefined;
            const target = try std.fmt.bufPrint(&buf, "http://{f}/{d}?index={d}", .{ server.socket.address, index / 2, index });
            id.* = subscribe(target, &results, Results.changed).?;
        }
        for (0..4) |_| try checkBatch(&server, &seen);
        try results.wait(24);
        if (round == 1) warm = try descriptorCount();
        if (round == 99) try std.testing.expect(try descriptorCount() <= warm + 1);
    }
}

test "a newly verified subscriber does not receive a previous listener's outstanding response" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var old: Results = .{};
    var fresh: Results = .{};
    var buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://{f}/", .{server.socket.address});
    const first = subscribe(url, &old, Results.changed).?;
    defer unsubscribe(first);
    const client = try acceptProbe(&server);
    const second = subscribe(url, &fresh, Results.changed).?;
    defer unsubscribe(second);
    var request: [4096]u8 = undefined;
    const wrong = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n";
    _ = try respond(client, wrong, &request);
    _ = try respond(try acceptProbe(&server), wrong, &request);
    const deadline = glib.getMonotonicTime() + 2_000_000;
    while (old.other < 2 and glib.getMonotonicTime() < deadline) {
        if (glib.MainContext.iteration(null, 0) == 0) glib.usleep(100);
    }
    try std.testing.expectEqual(2, old.other);
    try std.testing.expectEqual(1, old.confirmed);
    try std.testing.expectEqual(1, fresh.other);
    try std.testing.expectEqual(0, fresh.confirmed);
}

test "unsubscribe cancels a stalled request and ignores its result after resubscription" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://{f}/", .{server.socket.address});
    var old: Results = .{};
    const id = subscribe(url, &old, Results.changed).?;
    const stalled = try acceptProbe(&server);
    defer stalled.close(std.testing.io);
    const start = glib.getMonotonicTime();
    unsubscribe(id);
    var current: Results = .{};
    const replacement = subscribe(url, &current, Results.changed).?;
    defer unsubscribe(replacement);
    var request: [4096]u8 = undefined;
    _ = try respond(try acceptProbe(&server), challenge, &request);
    try current.wait(1);
    try old.wait(0);
    try std.testing.expect(glib.getMonotonicTime() - start < 2_000_000);
}

test "shutdown drains in-flight work and rejects new subscriptions" {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    var buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&buf, "http://{f}/", .{server.socket.address});
    var results: Results = .{};
    _ = subscribe(url, &results, Results.changed).?;
    const stalled = try acceptProbe(&server);
    defer stalled.close(std.testing.io);
    shutdown();
    defer stopped = false;
    shutdown();
    try std.testing.expect(subscribe(url, &results, Results.changed) == null);
    const deadline = glib.getMonotonicTime() + 2_000_000;
    while (active != 0 and glib.getMonotonicTime() < deadline) {
        if (glib.MainContext.iteration(null, 0) == 0) glib.usleep(100);
    }
    try std.testing.expectEqual(0, active);
    try std.testing.expectEqual(0, targets.items.len);
    try std.testing.expectEqual(0, timer);
    try results.wait(0);
}
