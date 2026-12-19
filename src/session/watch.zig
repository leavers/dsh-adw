//! Bind status to a particular service generation, independently of tab placement.
const std = @import("std");
const glib = @import("glib");
const coordinator = @import("../connect/coordinator.zig");
const monitor = @import("monitor.zig");
const history = @import("load.zig");
const probe = @import("../connect/probe.zig");
const relay = @import("../share/relay.zig");
const Target = coordinator.Target;
const allocator = std.heap.page_allocator;

/// Status of the server generation bound to a tab or share.
pub const State = enum {
    /// The connection is presumed usable until a failure is confirmed.
    online,
    /// The listener proof was lost, independently of any connectivity banner.
    revoked,
    /// A manual or attached address cannot be reached.
    offline,
    /// The application stopped the child or observed its exit.
    exited,
    /// The address now answers as something other than `dsh web`.
    changed,
    /// The server is reachable again but requires authentication.
    auth,
    /// The child is still running but its address cannot be reached.
    unresponsive,
    /// A different child now serves this connection mode.
    replaced,
    /// A built-in update triggered a restart. Bound tabs should reconnect.
    updated,
};
const Notify = *const fn (*anyopaque, State, ?*const coordinator.Link) void;

/// One observer bound to a specific target until `unsubscribe`.
pub const Subscription = struct {
    /// Owned copy of the original connection identity.
    target: Target,
    /// Caller data borrowed until unsubscribe.
    context: *anyopaque,
    /// Main-loop callback that may remove this subscription.
    notify: Notify,
    /// Monitor registration while probes are active.
    id: ?u64 = null,
    /// Pending initial notification source, or zero when none is queued.
    idle: c_uint = 0,
    /// Last confirmed connectivity, also retained during a window transfer.
    state: State = .online,
    /// Registration order for tracking observers across callbacks.
    serial: u64,
};

var subscriptions: std.ArrayList(*Subscription) = .empty;
var serial: u64 = 0;
var selected: ?Target = null;
var shared: ?*Subscription = null;
var switching = false;
var selectionChanged: ?*const fn (bool) void = null;

/// Connect process-wide callbacks before the first window opens.
pub fn init(changed: *const fn (bool) void) void {
    selectionChanged = changed;
    monitor.onForeign = rejectedProbe;
}

/// An anonymous probe disproves every prior binding at this address.
fn rejectedProbe(uri: []const u8, limit: u64) void {
    rejectAddress(uri, null, limit);
}

/// Compares both the server generation and its address.
fn matches(a: Target, b: Target) bool {
    return a.source == b.source and a.generation == b.generation and std.mem.eql(u8, a.uri, b.uri);
}

/// A copied tab or a later share retains the handshake of its originating page.
fn sameBinding(a: Target, b: Target) bool {
    return a.binding == b.binding and matches(a, b);
}

/// Returns whether the coordinator manages the server process.
fn owned(t: Target) bool {
    return t.source == .user or t.source == .builtin;
}

/// Checks for an exited or replaced child before monitoring its address.
fn initial(t: Target) State {
    if (!owned(t)) return .online;
    const live = coordinator.live(t.source) orelse return .exited;
    return if (matches(t, live)) .online else .replaced;
}

/// Watches a copy of the target and delivers changes asynchronously.
pub fn subscribe(target: *const Target, ctx: *anyopaque, callback: Notify) ?*Subscription {
    if (monitor.isStopped()) return null;
    const sub = allocator.create(Subscription) catch return null;
    const copy = target.clone() catch {
        allocator.destroy(sub);
        return null;
    };
    serial += 1;
    sub.* = .{ .target = copy, .context = ctx, .notify = callback, .serial = serial, .state = initial(copy) };
    subscriptions.append(allocator, sub) catch {
        copy.deinit();
        allocator.destroy(sub);
        return null;
    };
    if (sub.state == .online) sub.id = monitor.subscribe(copy.uri, sub, observed) else sub.idle = glib.idleAddOnce(deliverInitial, sub);
    return sub;
}

/// Reports a retired child after the caller has received its subscription.
fn deliverInitial(data: ?*anyopaque) callconv(.c) void {
    const sub: *Subscription = @ptrCast(@alignCast(data.?));
    sub.idle = 0;
    sub.notify(sub.context, sub.state, null);
}

/// Cancels pending notifications and releases the target and observer.
pub fn unsubscribe(sub: *Subscription) void {
    if (sub.idle != 0) _ = glib.Source.remove(sub.idle);
    if (sub.id) |id| monitor.unsubscribe(id);
    const i = std.mem.indexOfScalar(*Subscription, subscriptions.items, sub) orelse unreachable;
    _ = subscriptions.orderedRemove(i);
    if (subscriptions.items.len == 0) subscriptions.clearAndFree(allocator);
    sub.target.deinit();
    allocator.destroy(sub);
}

/// Stop offering a share for this binding until an online tab selects it again.
fn clearSelection(target: Target) void {
    const current = selected orelse return;
    if (!matches(current, target)) return;
    coordinator.clearOrigin();
    current.deinit();
    selected = null;
}

/// Snapshot before verification starts, so its result cannot retire a later handshake.
pub const bindingLimit = history.bindingLimit;

/// A shared probe covers every source at the address. Discovery only verifies attachments.
pub fn rejectAddress(uri: []const u8, source: ?coordinator.Source, limit: u64) void {
    history.revoke(source, uri, null, limit);
    if (selected) |target| {
        if (rejected(target, uri, source, limit)) clearSelection(target);
    }
    while (true) {
        for (subscriptions.items) |sub| {
            if (sub.target.revoked or !rejected(sub.target, uri, source, limit)) continue;
            notifyRevoked(sub.target.source, sub.target.generation, limit);
            break;
        } else break;
    }
}

/// Preserve handshakes completed while the request was in flight.
fn rejected(target: Target, uri: []const u8, source: ?coordinator.Source, limit: u64) bool {
    return (source == null or target.source == source.?) and target.binding <= limit and std.mem.eql(u8, target.uri, uri);
}

/// A probe or an explicit retry can disprove an identity even after a tab closes.
pub fn revoke(target: Target, limit: u64) void {
    history.revoke(target.source, target.uri, target.generation, limit);
    if (selected) |current| {
        if (current.binding <= limit) clearSelection(target);
    }
    notifyRevoked(target.source, target.generation, limit);
}

/// Callbacks may destroy the reporting subscription, including the relay.
fn notifyRevoked(source: coordinator.Source, generation: u64, limit: u64) void {
    while (true) {
        for (subscriptions.items) |peer| {
            if (peer.target.revoked or peer.target.binding > limit) continue;
            if (peer.target.source != source or peer.target.generation != generation) continue;
            peer.target.revoked = true;
            peer.notify(peer.context, .revoked, null);
            break;
        } else break;
    }
}

/// Ignores probes after the child retires or a different service answers.
fn observed(data: *anyopaque, result: probe.Status, confirmed: bool, limit: u64) void {
    const sub: *Subscription = @ptrCast(@alignCast(data));
    if (initial(sub.target) != .online or sub.state == .changed) return;
    if (!sub.target.revoked and sub.target.listener.replaced()) {
        const id = sub.serial;
        revoke(sub.target, limit);
        for (subscriptions.items) |live| {
            if (live.serial == id) break;
        } else return;
    }
    if (!confirmed) return;
    const state: State = switch (result) {
        .healthy => .online,
        .auth => if (sub.state == .online and !sub.target.revoked) .online else .auth,
        .foreign => .changed,
        .offline, .refused => if (owned(sub.target)) .unresponsive else .offline,
    };
    if (sub.state != state or state == .online) publish(sub, state, null);
}

/// Updates sharing availability before notifying the observer.
fn publish(sub: *Subscription, state: State, link: ?*const coordinator.Link) void {
    sub.state = state;
    if (state != .online and !sub.target.revoked) {
        if (selected) |current| {
            if (sameBinding(current, sub.target)) clearSelection(sub.target);
        }
        // A relay started after the first failure has not seen both samples.
        if (shared) |share| {
            if (share != sub and sameBinding(share.target, sub.target)) stopShare();
        }
    }
    sub.notify(sub.context, state, link);
}

/// The activated replacement is the sole case where all bound views should reload.
pub fn switchBuiltin(active: bool) void {
    switching = active;
}

/// Notifies affected observers in registration order, skipping any added by callbacks.
pub fn processChanged(source: coordinator.Source, generation: u64, link: ?*const coordinator.Link) void {
    if (monitor.isStopped()) return;
    const started = link != null;
    const limit = serial;
    var visited: u64 = 0;
    while (true) {
        for (subscriptions.items) |sub| {
            if (sub.serial <= visited or sub.serial > limit or sub.target.source != source) continue;
            if (started == (sub.target.generation == generation)) continue;
            visited = sub.serial;
            if (sub.id) |id| monitor.unsubscribe(id);
            sub.id = null;
            const updated = started and switching and source == .builtin;
            publish(sub, if (!started) .exited else if (updated) .updated else .replaced, if (updated) link else null);
            break;
        } else break;
    }
}

/// Enables sharing only when the selected target has no known failure.
pub fn select(target: ?*const Target, online: bool) void {
    if (monitor.isStopped() and target != null) return;
    if (selected) |old| old.deinit();
    selected = null;
    coordinator.clearOrigin();
    if (selectionChanged) |notify| notify(target != null and target.?.source == .builtin);
    if (!online) return;
    const t = target orelse return;
    if (t.revoked or initial(t.*) != .online or t.listener.replaced()) return;
    for (subscriptions.items) |sub| {
        if (!sub.target.revoked and sameBinding(sub.target, t.*) and sub.state != .online) return;
    }
    selected = t.clone() catch return;
    coordinator.select(t.*);
}

/// The relay may outlive the originating tab, so keep its own liveness subscription.
pub fn startShare(local: relay.Local) !void {
    if (relay.isRunning()) return;
    const target = selected orelse return error.NoLocalServer;
    if (target.listener.replaced()) return error.NoLocalServer;
    const sub = subscribe(&target, @ptrCast(&shared), shareChanged) orelse return error.OutOfMemory;
    errdefer unsubscribe(sub);
    if (sub.id == null) return error.NoLocalServer;
    shared = sub;
    errdefer shared = null;
    var verified = local;
    verified.listener = target.listener;
    try relay.start(verified);
}

/// Stops forwarding when the shared target leaves the online state.
fn shareChanged(_: *anyopaque, state: State, _: ?*const coordinator.Link) void {
    if (state != .online) stopShare();
}

/// Releases the relay's subscription and stops forwarding.
pub fn stopShare() void {
    if (shared) |sub| unsubscribe(sub);
    shared = null;
    relay.stop();
}

/// Stops sharing, clears the selection and shuts down the probe monitor.
pub fn shutdown() void {
    monitor.shutdown();
    for (subscriptions.items) |sub| {
        if (sub.idle != 0) _ = glib.Source.remove(sub.idle);
        sub.idle = 0;
        sub.id = null;
    }
    stopShare();
    select(null, false);
}
