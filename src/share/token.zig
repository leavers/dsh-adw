//! Bearer tokens that the relay hands out in share URLs, plus the URL that
//! carries one.
const std = @import("std");

/// Length of the base64url text standing in for 16 random bytes.
pub const length = 22;

/// A share token. Compared in constant time because it is the only secret a
/// visiting device presents.
pub const Token = [length]u8;

/// Returns a token built from fresh randomness.
pub fn rotate() Token {
    var raw: [16]u8 = undefined;
    fillRandom(&raw);
    var token: Token = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&token, &raw);
    return token;
}

/// Fills `buffer` from the kernel CSPRNG. Panics only if the kernel cannot
/// provide entropy, which leaves no safe way to mint a share secret.
fn fillRandom(buffer: []u8) void {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const rc = std.posix.system.getrandom(buffer.ptr + filled, buffer.len - filled, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => filled += @intCast(rc),
            .INTR => continue,
            else => @panic("getrandom failed"),
        }
    }
}

/// Returns whether two tokens are equal, in constant time.
pub fn matches(left: Token, right: Token) bool {
    return std.crypto.timing_safe.eql(Token, left, right);
}

/// Returns whether `text` repeats `token`; used for cookie values, which
/// arrive as slices.
pub fn matchesText(stored: Token, text: []const u8) bool {
    if (text.len != length) return false;
    return std.crypto.timing_safe.eql(Token, stored, text[0..length].*);
}

/// Formats the URL a visitor opens, e.g. `http://192.168.1.20:13180/?token=…`.
pub fn url(allocator: std.mem.Allocator, host: []const u8, port: u16, token: Token) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "http://{s}:{d}/?token={s}", .{ host, port, token }, 0);
}

test "rotate returns url-safe text of a fixed length" {
    const token = rotate();
    for (token) |byte| {
        try std.testing.expect(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_');
    }
    const other = rotate();
    try std.testing.expect(!matches(token, other));
    try std.testing.expect(matches(token, token));
    try std.testing.expect(matchesText(token, &token));
    try std.testing.expect(!matchesText(token, "short"));
    try std.testing.expect(!matchesText(token, &other));
}

test "url carries the authority and the token" {
    const token: Token = "abcdefghijklmnopqrstuv".*;
    const text = try url(std.testing.allocator, "192.168.1.20", 13180, token);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("http://192.168.1.20:13180/?token=abcdefghijklmnopqrstuv", text);
    // A share URL is well under the 74-byte symbol capacity.
    try std.testing.expect(text.len <= 74);
}
