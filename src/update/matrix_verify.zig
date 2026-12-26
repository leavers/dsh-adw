//! Pure verification, schema validation, and selection helpers for the compatibility matrix.
const std = @import("std");
const build_options = @import("build_options");
const catalog = @import("catalog.zig");

/// Embedded trusted Ed25519 public key (standard base64 of 32 raw bytes).
pub const public_key_b64: [:0]const u8 = "LcMn1iKGzngZs4G3Fm0jhMq8R1aYM5khqf9Mzyyr+TY=";

/// Maximum accepted matrix document size in bytes.
pub const max_file_bytes: usize = 1024 * 1024;

/// Maximum number of client rows in a matrix document.
const max_rows: usize = 512;

/// One verified dsh version listed for a client version.
pub const DshEntry = struct {
    /// Semantic version string owned by the caller's arena.
    version: []const u8,
    /// Release channel label matching `catalog.channelOf`.
    channel: []const u8,
    /// ISO-8601 UTC timestamp for audit purposes.
    tested_at: []const u8,
};

/// Compatibility row for one client release version.
pub const ClientRow = struct {
    /// Client semantic version string.
    client: []const u8,
    /// Recommended version present in `dsh`.
    recommended: []const u8,
    /// Verified dsh versions sorted strictly by semver.
    dsh: []DshEntry,
};

/// Parsed and validated matrix document allocated inside a caller-owned arena.
pub const Document = struct {
    /// Matrix generation timestamp.
    updated_at: []const u8,
    /// Client rows sorted strictly by semver.
    rows: []ClientRow,
};

/// Returns the compile-time trusted public key, or the test override in E2E builds.
pub fn activePublicKeyB64() [:0]const u8 {
    if (comptime build_options.e2e) {
        if (std.c.getenv("DSH_ADW_MATRIX_PUBKEY")) |raw| return std.mem.span(raw);
    }
    return public_key_b64;
}

/// Verifies a base64 Ed25519 detached signature over `json_bytes`.
pub fn verifyDetached(json_bytes: []const u8, sig_text: []const u8, pubkey_b64: []const u8) bool {
    if (json_bytes.len == 0 or json_bytes.len > max_file_bytes) return false;
    const decoder = std.base64.standard.Decoder;
    const pk_len = decoder.calcSizeForSlice(pubkey_b64) catch return false;
    if (pk_len != 32) return false;
    var pk_buf: [32]u8 = undefined;
    decoder.decode(&pk_buf, pubkey_b64) catch return false;
    const trimmed = std.mem.trim(u8, sig_text, " \t\r\n");
    const sig_len = decoder.calcSizeForSlice(trimmed) catch return false;
    if (sig_len != 64) return false;
    var sig_buf: [64]u8 = undefined;
    decoder.decode(&sig_buf, trimmed) catch return false;
    const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(pk_buf) catch return false;
    const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_buf);
    sig.verify(json_bytes, pk) catch return false;
    return true;
}

/// Reports whether `version` is listed in `row.dsh`.
pub fn rowHasVersion(row: ClientRow, version: []const u8) bool {
    for (row.dsh) |entry| {
        if (std.mem.eql(u8, entry.version, version)) return true;
    }
    return false;
}

/// Returns whether a dsh version is allowed for warning prompts (`row == null` fails open).
pub fn rowAllows(row: ?ClientRow, baseline: []const u8, version: []const u8) bool {
    const r = row orelse return true;
    return rowHasVersion(r, version) or std.mem.eql(u8, version, baseline);
}

/// Picks the highest semver in `row` allowed by `channel` and the downgrade policy.
pub fn pickVersion(row: ClientRow, channel: []const u8, current_version: []const u8, allow_downgrade: bool) ?[]const u8 {
    var best: ?std.SemanticVersion = null;
    var best_text: ?[]const u8 = null;
    for (row.dsh) |entry| {
        if (!catalog.channelAllows(channel, entry.version)) continue;
        const ver = catalog.parseVersion(entry.version) orelse continue;
        if (current_version.len > 0) {
            const cur = catalog.parseVersion(current_version) orelse return null;
            const ord = ver.order(cur);
            if (allow_downgrade and ord == .eq) continue;
            if (!allow_downgrade and ord != .gt) continue;
        }
        if (best == null or ver.order(best.?) == .gt) {
            best = ver;
            best_text = entry.version;
        }
    }
    return best_text;
}

/// Validates and deep-copies a matrix JSON document into `arena`.
pub fn parseDocument(arena: std.mem.Allocator, json_bytes: []const u8) ?Document {
    if (json_bytes.len == 0 or json_bytes.len > max_file_bytes) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, json_bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    const schema = root.get("schema") orelse return null;
    if (schema != .integer or schema.integer != 1) return null;
    const updated = root.get("updated_at") orelse return null;
    if (updated != .string or !validTimestamp(updated.string)) return null;
    const clients_val = root.get("clients") orelse return null;
    if (clients_val != .array or clients_val.array.items.len == 0 or clients_val.array.items.len > max_rows) return null;
    const rows = arena.alloc(ClientRow, clients_val.array.items.len) catch return null;
    for (clients_val.array.items, 0..) |item, idx| {
        rows[idx] = parseRow(arena, item) orelse return null;
        if (idx > 0 and !lessSemver(rows[idx - 1].client, rows[idx].client)) return null;
    }
    return .{
        .updated_at = arena.dupe(u8, updated.string) catch return null,
        .rows = rows,
    };
}

/// Parses one client row object and validates internal consistency.
fn parseRow(arena: std.mem.Allocator, item: std.json.Value) ?ClientRow {
    if (item != .object) return null;
    const obj = item.object;
    const client = stringField(obj, "client") orelse return null;
    if (catalog.parseVersion(client) == null) return null;
    const recommended = stringField(obj, "recommended") orelse return null;
    const dsh_val = obj.get("dsh") orelse return null;
    if (dsh_val != .array or dsh_val.array.items.len == 0 or dsh_val.array.items.len > max_rows) return null;
    const dsh = arena.alloc(DshEntry, dsh_val.array.items.len) catch return null;
    for (dsh_val.array.items, 0..) |entry_val, idx| {
        dsh[idx] = parseEntry(arena, entry_val) orelse return null;
        if (idx > 0 and !lessSemver(dsh[idx - 1].version, dsh[idx].version)) return null;
    }
    var found = false;
    for (dsh) |entry| {
        if (std.mem.eql(u8, entry.version, recommended)) found = true;
    }
    if (!found) return null;
    return .{
        .client = arena.dupe(u8, client) catch return null,
        .recommended = arena.dupe(u8, recommended) catch return null,
        .dsh = dsh,
    };
}

/// Parses one dsh entry and checks its declared channel against `channelOf`.
fn parseEntry(arena: std.mem.Allocator, value: std.json.Value) ?DshEntry {
    if (value != .object) return null;
    const obj = value.object;
    const version = stringField(obj, "version") orelse return null;
    const channel = stringField(obj, "channel") orelse return null;
    const tested_at = stringField(obj, "tested_at") orelse return null;
    if (catalog.parseVersion(version) == null or !validTimestamp(tested_at)) return null;
    if (!std.mem.eql(u8, catalog.channelOf(version), channel)) return null;
    return .{
        .version = arena.dupe(u8, version) catch return null,
        .channel = arena.dupe(u8, channel) catch return null,
        .tested_at = arena.dupe(u8, tested_at) catch return null,
    };
}

/// Extracts a non-empty string field from a JSON object.
fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    if (v != .string or v.string.len == 0) return null;
    return v.string;
}

/// Checks basic ISO-8601 UTC shape (`YYYY-MM-DDTHH:MM:SSZ`).
fn validTimestamp(text: []const u8) bool {
    if (text.len < 20 or text.len > 32) return false;
    return text[4] == '-' and text[7] == '-' and text[10] == 'T' and text[text.len - 1] == 'Z';
}

/// Compares two semver strings known to parse cleanly.
fn lessSemver(a: []const u8, b: []const u8) bool {
    const va = catalog.parseVersion(a) orelse return false;
    const vb = catalog.parseVersion(b) orelse return false;
    return va.order(vb) == .lt;
}

test "verifyDetached verifies Ed25519 detached signatures and rejects tampering" {
    // Fixed test-only keypair (never used to sign a repo matrix) so key rotation keeps tests green.
    const pk_b64 = "DwGRHam8mI+pY+EGBVhSfgjYoEews/xZ+dk7DI9jtV8=";
    const sig_b64 = "SBauyT3ADm7WtBiRYx5ebbUcUG0WV/PjKlu3rav/ZprV54CWSTiHXUCWU/5nBshCKgCnqn0BdPSfOtKn6zbwDw==";
    try std.testing.expect(verifyDetached("{\"test\":1}", sig_b64, pk_b64));
    try std.testing.expect(!verifyDetached("{\"test\":2}", sig_b64, pk_b64));
    try std.testing.expect(!verifyDetached("{\"test\":1}", "short", pk_b64));
    try std.testing.expect(!verifyDetached("{\"test\":1}", sig_b64, "bad"));
}

test "schema validation, rowAllows, and pickVersion follow the matrix contract" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const valid =
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","clients":[
        \\ {"client":"0.0.9","recommended":"0.3.0","dsh":[
        \\  {"version":"0.2.0-rc.1","channel":"rc","tested_at":"2026-12-24T00:00:00Z"},
        \\  {"version":"0.3.0","channel":"stable","tested_at":"2026-12-24T00:00:00Z"},
        \\  {"version":"0.4.0-alpha.1","channel":"alpha","tested_at":"2026-12-24T00:00:00Z"}]}
        \\]}
    ;
    const doc = parseDocument(arena.allocator(), valid).?;
    try std.testing.expectEqual(@as(usize, 1), doc.rows.len);
    try std.testing.expectEqualStrings("0.3.0", pickVersion(doc.rows[0], "rc", "0.2.2-rc.5", false).?);
    try std.testing.expectEqualStrings("0.4.0-alpha.1", pickVersion(doc.rows[0], "development", "0.3.0", false).?);
    try std.testing.expect(pickVersion(doc.rows[0], "development", "0.4.0-alpha.1", false) == null);
    try std.testing.expectEqualStrings("0.3.0", pickVersion(doc.rows[0], "rc", "0.4.0-alpha.1", true).?);
    try std.testing.expect(rowAllows(doc.rows[0], "0.2.2-rc.5", "0.2.2-rc.5"));
    try std.testing.expect(!rowAllows(doc.rows[0], "0.2.2-rc.5", "0.5.0"));
    try std.testing.expect(rowAllows(null, "0.2.2-rc.5", "0.5.0"));
    const bad_rec = try std.mem.replaceOwned(u8, std.testing.allocator, valid, "\"recommended\":\"0.3.0\"", "\"recommended\":\"0.9.0\"");
    defer std.testing.allocator.free(bad_rec);
    var arena2 = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena2.deinit();
    try std.testing.expect(parseDocument(arena2.allocator(), bad_rec) == null);
}
