//! Bind status to a particular service generation, independently of tab placement.
const std = @import("std");
const glib = @import("glib");
const coordinator = @import("../connect/coordinator.zig");
const monitor = @import("monitor.zig");
const history = @import("load.zig");
const probe = @import("../connect/probe.zig");
const relay = @import("../share/relay.zig");
const permission_store = @import("../web/permission_store.zig");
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
    /// A previously offline or exited listener answers again and needs verification.
    verify,
};
const Notify = *const fn (*anyopaque, State, ?*const coordinator.Link) void;

/// Tracks monitoring and anonymous-401 handling after credential-only recovery.
const Recovery = enum {
    /// Normal subscription with full process or listener ownership.
    none,
    /// Recovered by credentials without listener proof; tolerates anonymous 401 while keeping `revoked`.
    credential_only,
    /// Credential-only recovery disproved by a foreign response or revocation; still monitored, challenges on 401.
    disproved,
};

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
    /// Recovery mode for targets rebound without kernel listener proof.
    recovery: Recovery = .none,
    /// Registration order for tracking observers across callbacks.
    serial: u64,
};

var subscriptions: std.ArrayList(*Subscription) = .empty;
var serial: u64 = 0;
var selected: ?Target = null;
var switching = false;

/// Open tabs per normalized origin, so sharing survives tab switches and ends
/// when the last tab for that origin closes.
const OriginEntry = struct {
    /// Normalized origin shared by the open tabs.
    origin: [:0]u8,
    /// Number of currently open tabs for this origin.
    tabs: usize,
};
var tab_origins: std.ArrayList(OriginEntry) = .empty;

/// One running relay per origin and the subscription watching its liveness.
const Share = struct {
    /// Origin owning the relay and its liveness subscription.
    origin: [:0]u8,
    /// Subscription tracking the origin's destination target.
    sub: ?*Subscription = null,
};
var shares: std.ArrayList(*Share) = .empty;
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

/// Returns whether the coordinator manages the server process without listener proof.
fn owned(t: Target) bool {
    return (t.source == .user or t.source == .builtin) and t.listener.inode == 0;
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

/// Drops anonymous-401 tolerance for a credential-only recovery while keeping monitoring active.
fn disprove(sub: *Subscription) void {
    if (sub.recovery == .credential_only) sub.recovery = .disproved;
}

/// Returns the next unrevoked subscription matching `uri`, `source`, and `limit`.
fn nextRejected(uri: []const u8, source: ?coordinator.Source, limit: u64) ?*Subscription {
    for (subscriptions.items) |sub| {
        if (sub.target.revoked or !rejected(sub.target, uri, source, limit)) continue;
        return sub;
    }
    return null;
}

/// A shared probe covers every source at the address. Discovery only verifies attachments.
pub fn rejectAddress(uri: []const u8, source: ?coordinator.Source, limit: u64) void {
    history.revoke(source, uri, null, limit);
    if (selected) |target| {
        if (rejected(target, uri, source, limit)) clearSelection(target);
    }
    for (subscriptions.items) |sub| {
        if (rejected(sub.target, uri, source, limit)) disprove(sub);
    }
    while (nextRejected(uri, source, limit)) |sub| {
        notifyRevoked(sub.target.source, sub.target.generation, limit);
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

/// Returns the next unrevoked peer matching `source`, `generation`, and `limit`.
fn nextRevocable(source: coordinator.Source, generation: u64, limit: u64) ?*Subscription {
    for (subscriptions.items) |peer| {
        if (peer.target.revoked or peer.target.binding > limit) continue;
        if (peer.target.source != source or peer.target.generation != generation) continue;
        return peer;
    }
    return null;
}

/// Callbacks may destroy the reporting subscription, including the relay.
fn notifyRevoked(source: coordinator.Source, generation: u64, limit: u64) void {
    for (subscriptions.items) |peer| {
        if (peer.target.binding > limit) continue;
        if (peer.target.source != source or peer.target.generation != generation) continue;
        disprove(peer);
    }
    while (nextRevocable(source, generation, limit)) |peer| {
        peer.target.revoked = true;
        peer.notify(peer.context, .revoked, null);
    }
}

/// Handles probes for an exited owned child until a replacement answers.
fn observedExited(sub: *Subscription, result: probe.Status) void {
    if (owned(sub.target) and coordinator.live(sub.target.source) != null) return;
    if (sub.target.source == .builtin and switching) return;
    if (result == .healthy or result == .auth) sub.notify(sub.context, .verify, null);
}

/// Maps a confirmed probe result to the next subscription state, or null when deferring to `verify`.
fn nextObservedState(sub: *Subscription, result: probe.Status) ?State {
    const recovering = sub.state == .offline or sub.state == .unresponsive;
    return switch (result) {
        .healthy => if (recovering and (sub.target.revoked or sub.target.listener.replaced())) null else .online,
        .auth => if (sub.state == .online and (!sub.target.revoked or sub.recovery == .credential_only))
            .online
        else if (recovering)
            null
        else
            .auth,
        .foreign => .changed,
        .offline, .refused => if (owned(sub.target)) .unresponsive else .offline,
    };
}

/// Ignores probes after the child retires or a different service answers.
fn observed(data: *anyopaque, result: probe.Status, confirmed: bool, limit: u64) void {
    const sub: *Subscription = @ptrCast(@alignCast(data));
    if (sub.state == .changed or sub.state == .replaced) return;
    if (sub.state == .exited) return observedExited(sub, result);
    if (sub.recovery == .none and initial(sub.target) != .online) return;
    if (!sub.target.revoked and sub.target.listener.replaced()) {
        const id = sub.serial;
        revoke(sub.target, limit);
        for (subscriptions.items) |live| {
            if (live.serial == id) break;
        } else return;
    }
    if (result == .foreign) disprove(sub);
    if (!confirmed) return;
    const state = nextObservedState(sub, result) orelse return sub.notify(sub.context, .verify, null);
    if (sub.state != state or state == .online) publish(sub, state, null);
}

/// Silently seeds an attached offline tab without emitting a reentrant callback.
pub fn seedOffline(sub: *Subscription) void {
    if (sub.id != null and sub.state != .exited) sub.state = .offline;
}

/// Reports whether a background recovery result may still update this subscription.
pub fn acceptsVerifyResult(sub: *const Subscription) bool {
    return sub.state != .replaced and sub.state != .changed and sub.state != .auth;
}

/// Updates subscription state and clears sharing eligibility without calling `notify`.
pub fn markState(sub: *Subscription, state: State) void {
    sub.state = state;
    if (state != .online and !sub.target.revoked) clearAvailability(sub);
}

/// Replaces the monitored identity after re-verification while keeping probes active.
pub fn rebind(sub: *Subscription, target: *Target, state: State, allocate_binding: bool) void {
    const saved_binding = target.binding;
    const saved_generation = target.generation;
    if (allocate_binding) {
        const next_binding = history.nextBinding();
        target.binding = next_binding;
        if (target.source == .attached) target.generation = next_binding;
    }
    const copy = target.clone() catch {
        target.binding = saved_binding;
        target.generation = saved_generation;
        return;
    };
    retainOrigin(target.uri);
    releaseOrigin(sub.target.uri);
    sub.target.deinit();
    sub.target = copy;
    sub.state = state;
    sub.recovery = if (state == .online and sub.target.revoked and sub.target.listener.inode == 0)
        .credential_only
    else
        .none;
}

/// Clears selection and stops any active share tied to a failing subscription.
fn clearAvailability(sub: *Subscription) void {
    if (selected) |current| {
        if (sameBinding(current, sub.target)) clearSelection(sub.target);
    }
    // A relay started after the first failure has not seen both samples.
    for (shares.items) |entry| {
        const watcher = entry.sub orelse continue;
        if (watcher != sub and sameBinding(watcher.target, sub.target)) {
            stopShareFor(entry.origin);
            return;
        }
    }
}

/// Updates sharing availability before notifying the observer.
fn publish(sub: *Subscription, state: State, link: ?*const coordinator.Link) void {
    markState(sub, state);
    sub.notify(sub.context, state, link);
}

/// The activated replacement is the sole case where all bound views should reload.
pub fn switchBuiltin(active: bool) void {
    switching = active;
}

/// Reports whether the built-in updater is replacing the managed child.
pub fn isSwitching() bool {
    return switching;
}

/// Publishes one child exit or replacement event for a matching subscription.
fn notifyProcessChange(sub: *Subscription, source: coordinator.Source, started: bool, link: ?*const coordinator.Link) void {
    if (started) {
        if (sub.id) |id| monitor.unsubscribe(id);
        sub.id = null;
    }
    const updated = started and switching and source == .builtin;
    publish(sub, if (!started) .exited else if (updated) .updated else .replaced, if (updated) link else null);
}

/// Returns the next matching subscription registered before `limit`.
fn nextAffected(source: coordinator.Source, generation: u64, started: bool, visited: u64, limit: u64) ?*Subscription {
    for (subscriptions.items) |sub| {
        if (sub.serial <= visited or sub.serial > limit or sub.target.source != source) continue;
        if (started == (sub.target.generation == generation)) continue;
        return sub;
    }
    return null;
}

/// Notifies affected observers in registration order, skipping any added by callbacks.
pub fn processChanged(source: coordinator.Source, generation: u64, link: ?*const coordinator.Link) void {
    if (monitor.isStopped()) return;
    const started = link != null;
    const limit = serial;
    var visited: u64 = 0;
    while (nextAffected(source, generation, started, visited, limit)) |sub| {
        visited = sub.serial;
        notifyProcessChange(sub, source, started, link);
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

/// Returns an online tab target for `origin`, preferring the selected one.
pub fn targetFor(origin: []const u8) ?*const Target {
    if (selected) |*current| {
        if (matchesShareTarget(current.*, origin)) return current;
    }
    for (subscriptions.items) |sub| {
        if (sub.state == .online and matchesShareTarget(sub.target, origin)) return &sub.target;
    }
    return null;
}

/// Reports whether a target is online and belongs to `origin`.
fn matchesShareTarget(target: Target, origin: []const u8) bool {
    return usableForShare(target) and originMatches(target.uri, origin);
}

/// Compares a target URI's normalized origin with `origin`.
fn originMatches(uri: []const u8, origin: []const u8) bool {
    const value = originOf(uri) orelse return false;
    defer allocator.free(value);
    return std.mem.eql(u8, value, origin);
}

/// Returns whether a target can forward traffic to its local dsh web.
fn usableForShare(target: Target) bool {
    return !target.revoked and !target.listener.replaced() and initial(target) == .online;
}

/// Starts sharing for an origin; survives tab switches while any tab of that
/// origin remains open.
pub fn startShare(origin: []const u8, local: relay.Local) !void {
    if (findShare(origin) != null) return;
    const target = targetFor(origin) orelse return error.NoLocalServer;
    const target_origin = originOf(target.uri) orelse return error.NoLocalServer;
    defer allocator.free(target_origin);
    if (!std.mem.eql(u8, target_origin, origin)) return error.NoLocalServer;
    if (target.listener.replaced()) return error.NoLocalServer;
    if (!originOpen(origin)) return error.NoLocalServer;
    const entry = allocator.create(Share) catch return error.OutOfMemory;
    entry.* = .{ .origin = allocator.dupeSentinel(u8, origin, 0) catch {
        allocator.destroy(entry);
        return error.OutOfMemory;
    } };
    const sub = subscribe(target, @ptrCast(entry), shareChanged) orelse {
        allocator.free(entry.origin);
        allocator.destroy(entry);
        return error.OutOfMemory;
    };
    if (sub.id == null) {
        unsubscribe(sub);
        allocator.free(entry.origin);
        allocator.destroy(entry);
        return error.NoLocalServer;
    }
    entry.sub = sub;
    shares.append(allocator, entry) catch {
        unsubscribe(sub);
        allocator.free(entry.origin);
        allocator.destroy(entry);
        return error.OutOfMemory;
    };
    var verified = local;
    verified.listener = target.listener;
    relay.start(entry.origin, verified) catch |failure| {
        stopShareFor(entry.origin);
        return failure;
    };
}

/// Stops forwarding when the shared origin leaves the online state.
fn shareChanged(context: *anyopaque, state: State, _: ?*const coordinator.Link) void {
    const entry: *Share = @ptrCast(@alignCast(context));
    if (state != .online) stopShareFor(entry.origin);
}

/// Normalizes a URL to the origin key used for tab counts and sharing.
fn originOf(uri: []const u8) ?[:0]u8 {
    return permission_store.normalizeOrigin(allocator, uri) catch null;
}

/// Counts a newly bound tab against its origin.
pub fn retainOrigin(uri: []const u8) void {
    const origin = originOf(uri) orelse return;
    for (tab_origins.items) |*entry| {
        if (std.mem.eql(u8, entry.origin, origin)) {
            entry.tabs += 1;
            allocator.free(origin);
            return;
        }
    }
    tab_origins.append(allocator, .{ .origin = origin, .tabs = 1 }) catch allocator.free(origin);
}

/// Releases one tab; stops that origin's share when its last tab closes.
pub fn releaseOrigin(uri: []const u8) void {
    const origin = originOf(uri) orelse return;
    for (tab_origins.items, 0..) |*entry, index| {
        if (!std.mem.eql(u8, entry.origin, origin)) continue;
        allocator.free(origin);
        if (entry.tabs > 1) {
            entry.tabs -= 1;
            return;
        }
        stopShareFor(entry.origin);
        allocator.free(entry.origin);
        _ = tab_origins.orderedRemove(index);
        return;
    }
    allocator.free(origin);
}

/// Returns the selected tab's normalized origin, owned by the caller.
pub fn activeOrigin() ?[:0]u8 {
    const target = selected orelse return null;
    return originOf(target.uri);
}

/// Finds the relay owned by an origin.
fn findShare(origin: []const u8) ?*Share {
    for (shares.items) |entry| {
        if (std.mem.eql(u8, entry.origin, origin)) return entry;
    }
    return null;
}

/// Checks whether the tab origin that started a share still exists.
fn originOpen(origin: []const u8) bool {
    for (tab_origins.items) |entry| {
        if (std.mem.eql(u8, entry.origin, origin)) return entry.tabs > 0;
    }
    return false;
}

/// Stops sharing for one origin, releasing its port and liveness watcher.
pub fn stopShareFor(origin: []const u8) void {
    for (shares.items, 0..) |entry, index| {
        if (!std.mem.eql(u8, entry.origin, origin)) continue;
        _ = shares.orderedRemove(index);
        if (entry.sub) |sub| unsubscribe(sub);
        relay.stop(entry.origin);
        allocator.free(entry.origin);
        allocator.destroy(entry);
        if (shares.items.len == 0) shares.clearAndFree(allocator);
        return;
    }
}

/// Stops sharing, clears the selection and shuts down the probe monitor.
pub fn shutdown() void {
    monitor.shutdown();
    for (subscriptions.items) |sub| {
        if (sub.idle != 0) _ = glib.Source.remove(sub.idle);
        sub.idle = 0;
        sub.id = null;
    }
    while (shares.items.len != 0) stopShareFor(shares.items[0].origin);
    for (tab_origins.items) |entry| allocator.free(entry.origin);
    tab_origins.clearAndFree(allocator);
    select(null, false);
}

/// Captures the latest state delivered to a test subscription.
const TestCapture = struct {
    /// Last delivered state.
    last: ?State = null,
    /// Number of notifications received.
    calls: u32 = 0,
    /// Records a state transition delivered by `watch.observed`.
    fn notify(ctx: *anyopaque, state: State, _: ?*const coordinator.Link) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.last = state;
        self.calls += 1;
    }
};

test "exited owned targets request verification on recovery while revoked online auth still challenges" {
    var cap: TestCapture = .{};
    const uri = "http://127.0.0.1:13091/";
    var user_target = try Target.init(.user, 1, uri);
    defer user_target.deinit();
    var sub = Subscription{ .target = try user_target.clone(), .context = &cap, .notify = TestCapture.notify, .serial = 1, .state = .exited };
    defer sub.target.deinit();

    observed(&sub, .refused, false, 0);
    observed(&sub, .refused, true, 0);
    try std.testing.expectEqual(@as(u32, 0), cap.calls);
    observed(&sub, .healthy, true, 0);
    try std.testing.expectEqual(State.verify, cap.last.?);
    try std.testing.expectEqual(State.exited, sub.state);

    // During a built-in update switch, do not request silent reverify.
    sub.target.source = .builtin;
    cap = .{};
    switchBuiltin(true);
    defer switchBuiltin(false);
    observed(&sub, .healthy, true, 0);
    try std.testing.expectEqual(@as(u32, 0), cap.calls);
    switchBuiltin(false);
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.verify, cap.last.?);

    // Once rebound with listener proof, owned() becomes false so initial() returns online.
    sub.target.listener = .{ .pid = 1, .fd = 3, .inode = 42 };
    try std.testing.expect(!owned(sub.target));
    try std.testing.expectEqual(State.online, initial(sub.target));

    // Unconfirmed offline is ignored; confirmed offline auth triggers verification.
    sub.target.source = .attached;
    sub.target.listener = .{};
    sub.state = .offline;
    cap = .{};
    observed(&sub, .auth, false, 0);
    try std.testing.expectEqual(@as(u32, 0), cap.calls);
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.verify, cap.last.?);
    try std.testing.expectEqual(State.offline, sub.state);

    // Online target revoked by foreign probe must challenge immediately on 401.
    sub.state = .online;
    sub.target.revoked = true;
    cap = .{};
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.auth, cap.last.?);

    // A revoked offline target must reverify even on anonymous 200.
    sub.state = .offline;
    cap = .{};
    observed(&sub, .healthy, true, 0);
    try std.testing.expectEqual(State.verify, cap.last.?);

    // Terminal states ignore further probes.
    for ([_]State{ .changed, .replaced }) |terminal| {
        sub.state = terminal;
        cap = .{};
        observed(&sub, .healthy, true, 0);
        try std.testing.expectEqual(@as(u32, 0), cap.calls);
    }

    // Credential-only rebind keeps monitoring and tolerates anonymous 401 while staying revoked.
    var flatpak_target = try Target.init(.user, 1, uri);
    defer flatpak_target.deinit();
    flatpak_target.revoked = true;
    rebind(&sub, &flatpak_target, .online, false);
    try std.testing.expect(sub.recovery == .credential_only and sub.target.revoked);
    cap = .{};
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.online, cap.last.?);
    // A foreign probe clears anonymous-401 tolerance while keeping monitoring active.
    observed(&sub, .foreign, false, 0);
    try std.testing.expectEqual(Recovery.disproved, sub.recovery);
    cap = .{};
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.auth, cap.last.?);
    // Explicit revoke() must also disprove an already-revoked credential-only subscription.
    rebind(&sub, &flatpak_target, .online, false);
    try subscriptions.append(allocator, &sub);
    defer _ = subscriptions.pop();
    revoke(sub.target, sub.target.binding);
    try std.testing.expectEqual(Recovery.disproved, sub.recovery);
    cap = .{};
    observed(&sub, .auth, true, 0);
    try std.testing.expectEqual(State.auth, cap.last.?);
    rebind(&sub, &flatpak_target, .online, false);
    cap = .{};
    observed(&sub, .refused, true, 0);
    try std.testing.expectEqual(State.unresponsive, cap.last.?);
}
