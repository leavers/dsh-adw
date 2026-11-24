const std = @import("std");

/// Returns true when the value uses the HTTP or HTTPS scheme.
pub fn isHttp(value: []const u8) bool {
    return std.mem.startsWith(u8, value, "http://") or
        std.mem.startsWith(u8, value, "https://");
}

test "isHttp accepts only http and https" {
    try std.testing.expect(isHttp("http://127.0.0.1:3081/"));
    try std.testing.expect(isHttp("https://example.com/"));
    try std.testing.expect(!isHttp("file:///tmp/x"));
    try std.testing.expect(!isHttp("javascript:alert(1)"));
    try std.testing.expect(!isHttp(""));
}
