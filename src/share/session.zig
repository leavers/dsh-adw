//! Per-device sessions. A token only has to be presented once: after the
//! redirect the browser sends a session cookie that the relay can check on its
//! own, without holding any `dsh web` credential.
const std = @import("std");
const token = @import("token.zig");

/// Cookie that carries a session to the browser.
pub const cookie_name = "dsh-share";

/// How long a session survives without being seen.
pub const idle_ms: i64 = 12 * 60 * 60 * 1000;

/// Most devices one share can hold at once; the least recently seen goes first.
pub const capacity = 16;

/// One browser that traded a token for a session.
pub const Session = struct {
    /// Session identifier, also the cookie value.
    id: token.Token,
    /// Creation time from `glib.getMonotonicTime`, in milliseconds.
    created_at_ms: i64,
    /// Last request time, used to evict the coldest session.
    last_seen_ms: i64,
};

/// Fixed-size session table; keeps the relay free of hash-map bookkeeping.
pub const Registry = struct {
    /// Live sessions, first `used` entries only.
    entries: [capacity]Session = undefined,
    /// Number of live entries at the front of `entries`.
    used: usize = 0,

    /// Adds a session and returns its `dsh-share=<id>` cookie pair. The caller
    /// frees the result.
    pub fn open(self: *Registry, allocator: std.mem.Allocator, now_ms: i64) ![:0]u8 {
        const session = Session{ .id = token.rotate(), .created_at_ms = now_ms, .last_seen_ms = now_ms };
        if (self.used == capacity) {
            self.entries[self.coldest()] = session;
        } else {
            self.entries[self.used] = session;
            self.used += 1;
        }
        return std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ cookie_name, session.id }, 0);
    }

    /// Returns whether `id` names a live session; a hit refreshes `last_seen_ms`.
    pub fn lookup(self: *Registry, id: []const u8, now_ms: i64) bool {
        for (self.entries[0..self.used]) |*session| {
            if (!token.matchesText(session.id, id)) continue;
            session.last_seen_ms = now_ms;
            return true;
        }
        return false;
    }

    /// Drops one session; returns whether it existed.
    pub fn revoke(self: *Registry, id: []const u8) bool {
        for (self.entries[0..self.used], 0..) |session, index| {
            if (!token.matchesText(session.id, id)) continue;
            self.entries[index] = self.entries[self.used - 1];
            self.used -= 1;
            return true;
        }
        return false;
    }

    /// Drops sessions idle past `idle_ms`; returns how many went away.
    pub fn reapExpired(self: *Registry, now_ms: i64) usize {
        var kept: usize = 0;
        var removed: usize = 0;
        for (self.entries[0..self.used]) |session| {
            if (now_ms - session.last_seen_ms > idle_ms) {
                removed += 1;
                continue;
            }
            self.entries[kept] = session;
            kept += 1;
        }
        self.used = kept;
        return removed;
    }

    /// Returns the number of live sessions.
    pub fn count(self: Registry) usize {
        return self.used;
    }

    /// Returns the index of the least recently seen session.
    fn coldest(self: Registry) usize {
        var index: usize = 0;
        for (self.entries[0..self.used], 0..) |session, candidate| {
            if (session.last_seen_ms < self.entries[index].last_seen_ms) index = candidate;
        }
        return index;
    }
};

test "open returns a cookie pair and lookup refreshes the session" {
    var registry = Registry{};
    const pair = try registry.open(std.testing.allocator, 1_000);
    defer std.testing.allocator.free(pair);
    try std.testing.expect(std.mem.startsWith(u8, pair, cookie_name ++ "="));
    const id = pair[cookie_name.len + 1 ..];
    try std.testing.expect(registry.lookup(id, 2_000));
    try std.testing.expectEqual(@as(i64, 2_000), registry.entries[0].last_seen_ms);
    try std.testing.expect(!registry.lookup("not-a-session-at-all-x", 2_000));
}

test "revoke drops only the named session" {
    var registry = Registry{};
    const first = try registry.open(std.testing.allocator, 1_000);
    defer std.testing.allocator.free(first);
    const second = try registry.open(std.testing.allocator, 1_000);
    defer std.testing.allocator.free(second);
    try std.testing.expect(registry.revoke(first[cookie_name.len + 1 ..]));
    try std.testing.expectEqual(@as(usize, 1), registry.count());
    try std.testing.expect(registry.lookup(second[cookie_name.len + 1 ..], 1_000));
    try std.testing.expect(!registry.revoke("not-a-session-at-all-x"));
}

test "capacity evicts the coldest session" {
    var registry = Registry{};
    var pairs: [capacity][:0]u8 = undefined;
    defer for (pairs) |pair| std.testing.allocator.free(pair);
    for (&pairs, 0..) |*slot, index| slot.* = try registry.open(std.testing.allocator, @intCast(index));
    const coldest = pairs[0][cookie_name.len + 1 ..];
    const newest = try registry.open(std.testing.allocator, 10_000);
    defer std.testing.allocator.free(newest);
    try std.testing.expectEqual(@as(usize, capacity), registry.count());
    try std.testing.expect(!registry.lookup(coldest, 10_000));
    try std.testing.expect(registry.lookup(newest[cookie_name.len + 1 ..], 10_000));
}

test "reapExpired drops idle sessions only" {
    var registry = Registry{};
    const stale = try registry.open(std.testing.allocator, 0);
    defer std.testing.allocator.free(stale);
    const fresh = try registry.open(std.testing.allocator, idle_ms + idle_ms);
    defer std.testing.allocator.free(fresh);
    try std.testing.expectEqual(@as(usize, 1), registry.reapExpired(idle_ms + idle_ms + 1));
    try std.testing.expect(registry.lookup(fresh[cookie_name.len + 1 ..], idle_ms + idle_ms + 1));
}
