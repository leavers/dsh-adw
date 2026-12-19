//! Mints the browser-session cookie that `dsh web` accepts. The launch token is
//! per process, but the HMAC secret is shared through the data directory, so a
//! signed cookie can replace the token for an already running instance.
const std = @import("std");

/// Decoded 32-byte HMAC secret read from `dsh` browser-session credentials.
const Secret = struct {
    /// Raw HMAC-SHA256 signing key bytes.
    bytes: [32]u8,
};

const name_prefix = "dsh-auth-";

/// Returns the base64url encoding of `data` without padding.
fn base64Url(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const output = try allocator.alloc(u8, encoder.calcSize(data.len));
    return @constCast(encoder.encode(output, data));
}

/// Decodes base64url text without padding.
fn decodeBase64Url(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const output = try allocator.alloc(u8, try decoder.calcSizeForSlice(text));
    errdefer allocator.free(output);
    try decoder.decode(output, text);
    return output;
}

/// Reads the `client-connection/browser-session` secret from credentials text.
fn readSecret(allocator: std.mem.Allocator, text: []const u8) !Secret {
    const encoded = findRecordValue(text) orelse return error.CredentialsIncomplete;
    const decoded = try decodeBase64Url(allocator, encoded);
    defer allocator.free(decoded);
    if (decoded.len != 32) return error.CredentialsIncomplete;
    var secret: Secret = undefined;
    @memcpy(&secret.bytes, decoded);
    return secret;
}

/// Returns the trimmed value of `secret:` inside the browser-session record.
fn findRecordValue(text: []const u8) ?[]const u8 {
    var inside = false;
    var record_indent: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        const indent = line.len - std.mem.trimStart(u8, line, " ").len;
        const body = line[indent..];
        if (body.len == 0) continue;
        if (!inside) {
            if (!std.mem.startsWith(u8, body, "client-connection/browser-session:")) continue;
            inside = true;
            record_indent = indent;
            continue;
        }
        if (indent <= record_indent) return null;
        if (std.mem.startsWith(u8, body, "secret:")) {
            const value = std.mem.trim(u8, body["secret:".len..], " \t'\"");
            return if (value.len == 0) null else value;
        }
    }
    return null;
}

/// Encodes the fixed session-cookie body that `dsh web` signs and verifies.
fn encodeBody(allocator: std.mem.Allocator, authority: []const u8, issued_at: i64, expires_at: i64) ![]u8 {
    return std.fmt.allocPrint(
        allocator,
        "{{\"version\":1,\"authority\":\"{s}\",\"issuedAt\":{d},\"expiresAt\":{d}}}",
        .{ authority, issued_at, expires_at },
    );
}

/// Signs `body` with HMAC-SHA256 and encodes the signature as base64url.
fn sign(allocator: std.mem.Allocator, secret: Secret, body: []const u8) ![]u8 {
    var digest: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&digest, body, &secret.bytes);
    return base64Url(allocator, &digest);
}

/// Builds the cookie name that `dsh web` binds to `authority`.
pub fn cookieName(allocator: std.mem.Allocator, authority: []const u8) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(authority, &digest, .{});
    const encoded = try base64Url(allocator, &digest);
    defer allocator.free(encoded);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ name_prefix, encoded });
}

/// Result of minting: the cookie pair and its expiry in milliseconds.
pub const Minted = struct {
    /// Cookie name bound to the target authority hash.
    name: [:0]u8,
    /// Base64url-encoded payload and HMAC-SHA256 signature (`body.sig`).
    value: [:0]u8,
    /// Cookie expiration timestamp in milliseconds since Unix epoch.
    expires_at_ms: i64,

    /// Frees both cookie halves.
    pub fn deinit(self: Minted, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
    }
};

/// Days the minted cookie stays valid; the server default is 30.
const max_age_days = 30;

/// Mints a session cookie for `authority` from the contents of `.credentials.yaml`.
pub fn mint(allocator: std.mem.Allocator, credentials: []const u8, authority: []const u8, now_ms: i64) !Minted {
    const secret = try readSecret(allocator, credentials);
    const expires_at = now_ms + max_age_days * 24 * 60 * 60 * 1000;
    const body_json = try encodeBody(allocator, authority, now_ms, expires_at);
    defer allocator.free(body_json);
    const body = try base64Url(allocator, body_json);
    defer allocator.free(body);
    const signature = try sign(allocator, secret, body);
    defer allocator.free(signature);
    const name = try cookieName(allocator, authority);
    defer allocator.free(name);
    return .{
        .name = try std.fmt.allocPrintSentinel(allocator, "{s}", .{name}, 0),
        .value = try std.fmt.allocPrintSentinel(allocator, "v1.{s}.{s}", .{ body, signature }, 0),
        .expires_at_ms = expires_at,
    };
}

/// Credentials text with a known secret, matching the format `dsh` writes.
pub const credentials_sample =
    \\version: 1
    \\records:
    \\  client-connection/browser-session:
    \\    kind: grant
    \\    payload:
    \\      version: 1
    \\      secret: iN9XYagRAzC8FK_a07qFH_htLbydZmM6r1JiBbGcs1U
    \\refs: {}
    \\
;

test "base64url matches the RFC 4648 alphabet" {
    const encoded = try base64Url(std.testing.allocator, "any carnal pleasure?");
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("YW55IGNhcm5hbCBwbGVhc3VyZT8", encoded);
}

test "findRecordValue reads the browser-session secret" {
    try std.testing.expectEqualStrings(
        "iN9XYagRAzC8FK_a07qFH_htLbydZmM6r1JiBbGcs1U",
        findRecordValue(credentials_sample).?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), findRecordValue("version: 1\nrecords: {}\n"));
}

test "mint reproduces the server cookie format" {
    const minted = try mint(std.testing.allocator, credentials_sample, "127.0.0.1:3081", 1765000000000);
    defer minted.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("dsh-auth-w3iJaA6qw3qDSBs2Itl-h4S-Y-ZeYCC-N_iZO-eI_qw", minted.name);
    try std.testing.expectEqualStrings(
        "v1.eyJ2ZXJzaW9uIjoxLCJhdXRob3JpdHkiOiIxMjcuMC4wLjE6MzA4MSIsImlzc3VlZEF0IjoxNzY1MDAwMDAwMDAwLCJleHBpcmVzQXQiOjE3Njc1OTIwMDAwMDB9.xh7kGH5jsEjUOzMRhCOjDwKWvBMDN2mtOQunxAqVkW8",
        minted.value,
    );
    try std.testing.expectEqual(@as(i64, 1765000000000 + 30 * 24 * 60 * 60 * 1000), minted.expires_at_ms);
}

test "mint rejects an unusable credentials file" {
    try std.testing.expectError(error.CredentialsIncomplete, mint(std.testing.allocator, "version: 1\n", "a:1", 0));
}
