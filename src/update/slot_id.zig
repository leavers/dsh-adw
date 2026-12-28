//! Persistent identity of a versioned dsh installation.
const std = @import("std");
const catalog = @import("../npm/catalog.zig");
const Id = @This();

/// Generation assigned when the slot is published.
serial: u64,
/// Zero-padded version stored inline in state.json.
text: [96]u8,

/// Apply the catalog rules to both staged and persisted versions.
pub fn init(serial: u64, value: []const u8) !Id {
    var id: Id = .{ .serial = serial, .text = @splat(0) };
    if (value.len > id.text.len or !catalog.validVersion(value)) return error.InvalidVersion;
    @memcpy(id.text[0..value.len], value);
    return id;
}

/// Directory name shared by the slot and its ownership marker.
pub fn name(self: Id) [21]u8 {
    return "slot-".* ++ std.fmt.hex(self.serial);
}

/// Borrows the version from this snapshot.
pub fn version(self: *const Id) []const u8 {
    return std.mem.sliceTo(&self.text, 0);
}

/// Only nonzero generations can identify a published directory.
pub fn slotName(value: []const u8) bool {
    if (value.len != 21 or !std.mem.startsWith(u8, value, "slot-")) return false;
    for (value[5..]) |ch| if (!std.ascii.isHex(ch) or std.ascii.isUpper(ch)) return false;
    return !std.mem.eql(u8, value, "slot-0000000000000000");
}

test "Id.init accepts only canonical catalog versions" {
    for ([_][]const u8{ "0.0.0", "1.2.3-rc.0", "1.2.3-rc.18446744073709551615" }) |value| {
        const id = try init(1, value);
        try std.testing.expectEqualStrings(value, id.version());
        try std.testing.expect(slotName(&id.name()));
    }
    for ([_][]const u8{
        "1_2.0.0",     "1.2.3-rc.",                     "1.2.3-rc.01",
        "1.2.3-rc.1x", "1.2.3-rc.18446744073709551616", "18446744073709551616.0.0",
    }) |value| {
        try std.testing.expectError(error.InvalidVersion, init(1, value));
    }
}
