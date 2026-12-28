//! Compatibility warnings for a single manually opened page.
const std = @import("std");
const matrix = @import("../../update/matrix.zig");
const options = @import("build_options");
const i18n = @import("../../shared/i18n.zig");
const Source = @import("../../session/coordinator.zig").Source;
const allocator = std.heap.page_allocator;

/// Warning and dismissal belong to a navigation, even when the page changes windows.
pub const ManualCompat = struct {
    /// Independent of connection attempts and tab attachment.
    generation: u64 = 0,
    /// Owned copy of the formatted JavaScript result.
    warning: ?[:0]u8 = null,
    /// Suppresses late results until navigation or unbinding.
    dismissed: bool = false,

    /// Invalidates outstanding probes and releases the current title.
    pub fn reset(self: *ManualCompat) void {
        self.clear();
        self.generation +%= 1;
        self.dismissed = false;
    }

    /// Hides the warning for the rest of this navigation.
    pub fn dismiss(self: *ManualCompat) void {
        self.clear();
        self.dismissed = true;
    }

    /// Releases the owned title without changing the navigation.
    fn clear(self: *ManualCompat) void {
        if (self.warning) |text| allocator.free(text);
        self.warning = null;
    }

    /// Returns the borrowed version only when the local matrix advises a warning.
    pub fn unverified(version: []const u8) ?[]const u8 {
        var loaded = matrix.loadLocal(allocator) orelse return null;
        defer loaded.deinit();
        return if (matrix.isAllowed(&loaded, options.version, version)) null else version;
    }

    /// Applies a matrix result to its original navigation and reports a title change.
    pub fn apply(self: *ManualCompat, generation: u64, source: ?Source, version: ?[]const u8) bool {
        if (!self.accepts(generation, source)) return false;
        const raw = version orelse {
            if (self.warning == null) return false;
            self.clear();
            return true;
        };
        const text = i18n._("This dsh version is not verified with this app version and may be incompatible");
        const copy = std.fmt.allocPrintSentinel(allocator, "{s} ({s})", .{ text, raw }, 0) catch return false;
        self.clear();
        self.warning = copy;
        return true;
    }

    /// Only an undismissed manual navigation can receive its own probe result.
    pub fn accepts(self: *const ManualCompat, generation: u64, source: ?Source) bool {
        return generation == self.generation and source == .manual and !self.dismissed;
    }

    /// Borrows the current title until the next state change.
    pub fn title(self: *const ManualCompat) ?[:0]const u8 {
        return self.warning;
    }
};

test "ManualCompat ignores old results and keeps dismissal until the next navigation" {
    var page: ManualCompat = .{};
    defer page.reset();
    const old = page.generation;
    page.reset();
    const current = page.generation;
    var version = "9.8.7".*;
    try std.testing.expect(page.apply(current, .manual, &version));
    version[0] = '0';
    try std.testing.expect(!page.apply(old, .manual, "8.0.0"));
    try std.testing.expect(std.mem.endsWith(u8, page.title() orelse return error.MissingWarning, " (9.8.7)"));
    page.dismiss();
    try std.testing.expect(page.title() == null);
    try std.testing.expect(!page.apply(current, .manual, "9.8.6"));
    try std.testing.expect(page.title() == null);
    page.reset();
    try std.testing.expect(page.apply(page.generation, .manual, "9.8.5"));
    try std.testing.expect(page.title() != null);
    try std.testing.expect(page.apply(page.generation, .manual, null));
    try std.testing.expect(page.title() == null);
    try std.testing.expect(page.apply(page.generation, .manual, "9.8.4"));
    try std.testing.expect(page.title() != null);
    page.reset();
    try std.testing.expect(page.title() == null);
}

test "ManualCompat rejects a result after unbinding or changing source" {
    var page: ManualCompat = .{};
    defer page.reset();
    try std.testing.expect(!page.apply(page.generation, null, "9.8.7"));
    try std.testing.expect(page.title() == null);
    try std.testing.expect(!page.apply(page.generation, .builtin, "9.8.7"));
    try std.testing.expect(page.title() == null);
}
