//! Manual-URL compatibility probe cache keyed by tab pointer address.

const std = @import("std");
const matrix = @import("matrix.zig");
const options = @import("build_options");

/// In-memory compatibility warning state for manual tabs; never persisted.
pub const ManualCompat = struct {
    /// Per-tab pointer-address keys mapping to formatted warning titles (owned).
    titles: std.AutoHashMapUnmanaged(usize, [:0]u8) = .empty,
    /// Per-tab pointer-address dismissal flags for the current navigation.
    dismissed: std.AutoHashMapUnmanaged(usize, bool) = .empty,

    /// Releases all allocated strings and backing hash maps.
    pub fn deinit(self: *ManualCompat) void {
        const allocator = std.heap.page_allocator;
        var it = self.titles.valueIterator();
        while (it.next()) |value| allocator.free(value.*);
        self.titles.deinit(allocator);
        self.dismissed.deinit(allocator);
    }

    /// Drops a tab's stored warning and dismissal on navigation start or close.
    pub fn reset(self: *ManualCompat, view_key: usize) void {
        if (self.titles.fetchRemove(view_key)) |kv| std.heap.page_allocator.free(kv.value);
        _ = self.dismissed.remove(view_key);
    }

    /// Hides the warning for a tab until its next navigation.
    pub fn dismiss(self: *ManualCompat, view_key: usize) void {
        self.dismissed.put(std.heap.page_allocator, view_key, true) catch {};
    }

    /// Stores the formatted warning title for `version` when unallowed by the local matrix.
    pub fn storeVersion(self: *ManualCompat, view_key: usize, version: []const u8, template: [:0]const u8) void {
        if (version.len == 0) return;
        var loaded = matrix.loadLocal(std.heap.page_allocator);
        defer if (loaded) |*m| m.deinit();
        if (matrix.isAllowed(if (loaded) |*m| m else null, options.version, version)) {
            self.reset(view_key);
            return;
        }
        const allocator = std.heap.page_allocator;
        const text = std.fmt.allocPrintSentinel(allocator, "{s} ({s})", .{ template, version }, 0) catch return;
        if (self.titles.fetchPut(allocator, view_key, text) catch null) |old| allocator.free(old.value);
        self.dismissed.put(allocator, view_key, false) catch {};
    }

    /// Returns the warning title for an undismissed manual tab, or null.
    pub fn title(self: *ManualCompat, view_key: usize) ?[:0]const u8 {
        if (self.dismissed.get(view_key) orelse false) return null;
        return self.titles.get(view_key);
    }
};

test "ManualCompat stores, dismisses and resets entries" {
    var compat: ManualCompat = .{};
    defer compat.deinit();
    try std.testing.expect(compat.title(1) == null);
    compat.dismiss(1);
    try std.testing.expect(compat.title(1) == null);
    compat.reset(1);
    try std.testing.expect(compat.title(1) == null);
}
