//! Pure verification, schema validation, and selection helpers for the compatibility matrix.
const std = @import("std");
const build_options = @import("build_options");
const catalog = @import("../npm/catalog.zig");

/// Embedded trusted Ed25519 public key (standard base64 of 32 raw bytes).
pub const public_key_b64: [:0]const u8 = "LcMn1iKGzngZs4G3Fm0jhMq8R1aYM5khqf9Mzyyr+TY=";

/// Maximum accepted matrix document size in bytes.
pub const max_file_bytes: usize = 1024 * 1024;

/// Maximum number of rows or columns in a matrix document.
const max_rows: usize = 512;

/// Compatibility row for one client release version.
pub const ClientRow = struct {
    /// Client semantic version string.
    client: []const u8,
    /// Verified dsh version strings sorted strictly by semver.
    dsh: [][]const u8,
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
    for (row.dsh) |candidate| {
        if (std.mem.eql(u8, candidate, version)) return true;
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
    for (row.dsh) |candidate| {
        if (!catalog.channelAllows(channel, candidate)) continue;
        const ver = catalog.parseVersion(candidate) orelse continue;
        if (current_version.len > 0) {
            const cur = catalog.parseVersion(current_version) orelse return null;
            const ord = ver.order(cur);
            if (allow_downgrade and ord == .eq) continue;
            if (!allow_downgrade and ord != .gt) continue;
        }
        if (best == null or ver.order(best.?) == .gt) {
            best = ver;
            best_text = candidate;
        }
    }
    return best_text;
}

/// One parsed selector token evaluated strictly against an enumerated column list.
const SelectorToken = struct {
    /// Whether matches exclude the version instead of including it.
    negated: bool,
    /// Exact version match when the token has no `..` separator.
    exact: ?std.SemanticVersion = null,
    /// Inclusive lower bound for a half-open `[start, end)` range.
    start: ?std.SemanticVersion = null,
    /// Exclusive upper bound for a half-open `[start, end)` range.
    end: ?std.SemanticVersion = null,
};

/// One row mapping a semver key to its resolved boolean mask over `columns`.
const MaskedRow = struct {
    /// Original version string key from the JSON map.
    key: []const u8,
    /// Parsed SemVer value used for strict ascending sorting.
    sem: std.SemanticVersion,
    /// Resolved inclusion mask aligned with the enumerated column list.
    mask: []bool,
};

/// Validates and normalizes a matrix JSON document into `arena`.
pub fn parseDocument(arena: std.mem.Allocator, json_bytes: []const u8) ?Document {
    if (json_bytes.len == 0 or json_bytes.len > max_file_bytes) return null;
    var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, json_bytes, .{
        .duplicate_field_behavior = .@"error",
    }) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const root = parsed.value.object;
    if (root.count() != 5) return null;
    const schema = root.get("schema") orelse return null;
    if (schema != .integer or schema.integer != 1) return null;
    const updated = root.get("updated_at") orelse return null;
    if (updated != .string or !validTimestamp(updated.string)) return null;
    const transpose_val = root.get("transpose") orelse return null;
    if (transpose_val != .bool) return null;
    const clients_val = root.get("clients") orelse return null;
    const dsh_val = root.get("dsh") orelse return null;

    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const rows = if (transpose_val.bool)
        buildTransposedRows(arena, scratch, dsh_val, clients_val)
    else
        buildNormalRows(arena, scratch, clients_val, dsh_val);
    const normalized = rows orelse return null;
    if (normalized.len == 0) return null;
    return .{
        .updated_at = arena.dupe(u8, updated.string) catch return null,
        .rows = normalized,
    };
}

/// Parses `transpose: true` (`dsh` array + `clients` selector map) into normalized rows.
fn buildTransposedRows(arena: std.mem.Allocator, scratch: std.mem.Allocator, dsh_val: std.json.Value, clients_val: std.json.Value) ?[]ClientRow {
    const columns = parseVersionList(scratch, dsh_val) orelse return null;
    const masked = parseSelectorMap(scratch, clients_val, columns) orelse return null;
    const rows = arena.alloc(ClientRow, masked.len) catch return null;
    for (masked, 0..) |entry, idx| {
        const picked = collectMasked(arena, columns, entry.mask) orelse return null;
        rows[idx] = .{
            .client = arena.dupe(u8, entry.key) catch return null,
            .dsh = picked,
        };
    }
    return rows;
}

/// Parses `transpose: false` (`clients` array + `dsh` selector map) and inverts into normalized rows.
fn buildNormalRows(arena: std.mem.Allocator, scratch: std.mem.Allocator, clients_val: std.json.Value, dsh_val: std.json.Value) ?[]ClientRow {
    const columns = parseVersionList(scratch, clients_val) orelse return null;
    const masked = parseSelectorMap(scratch, dsh_val, columns) orelse return null;
    var count: usize = 0;
    for (columns, 0..) |_, col_idx| {
        if (countColumnMatches(masked, col_idx) > 0) count += 1;
    }
    if (count == 0) return null;
    const rows = arena.alloc(ClientRow, count) catch return null;
    var out_idx: usize = 0;
    for (columns, 0..) |client_ver, col_idx| {
        const dsh_list = collectColumnKeys(arena, masked, col_idx) orelse return null;
        if (dsh_list.len == 0) continue;
        rows[out_idx] = .{
            .client = arena.dupe(u8, client_ver) catch return null,
            .dsh = dsh_list,
        };
        out_idx += 1;
    }
    return rows;
}

/// Counts how many rows include the column at `col_idx`.
fn countColumnMatches(masked: []const MaskedRow, col_idx: usize) usize {
    var count: usize = 0;
    for (masked) |entry| {
        if (entry.mask[col_idx]) count += 1;
    }
    return count;
}

/// Collects the keys of rows whose mask enables `col_idx`.
fn collectColumnKeys(arena: std.mem.Allocator, masked: []const MaskedRow, col_idx: usize) ?[][]const u8 {
    const count = countColumnMatches(masked, col_idx);
    const out = arena.alloc([]const u8, count) catch return null;
    var w: usize = 0;
    for (masked) |entry| {
        if (!entry.mask[col_idx]) continue;
        out[w] = arena.dupe(u8, entry.key) catch return null;
        w += 1;
    }
    return out;
}

/// Parses a strictly ascending, duplicate-free array of valid SemVer strings.
fn parseVersionList(scratch: std.mem.Allocator, value: std.json.Value) ?[][]const u8 {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_rows) return null;
    const out = scratch.alloc([]const u8, value.array.items.len) catch return null;
    var prev: ?std.SemanticVersion = null;
    for (value.array.items, 0..) |item, idx| {
        if (item != .string or item.string.len == 0) return null;
        const ver = catalog.parseVersion(item.string) orelse return null;
        if (prev) |p| {
            if (p.order(ver) != .lt) return null;
        }
        prev = ver;
        out[idx] = item.string;
    }
    return out;
}

/// Parses a row-keyed selector object, evaluates masks against `columns`, and sorts rows by SemVer.
fn parseSelectorMap(scratch: std.mem.Allocator, value: std.json.Value, columns: [][]const u8) ?[]MaskedRow {
    if (value != .object or value.object.count() == 0 or value.object.count() > max_rows) return null;
    const col_vers = scratch.alloc(std.SemanticVersion, columns.len) catch return null;
    for (columns, 0..) |c, idx| col_vers[idx] = catalog.parseVersion(c) orelse return null;

    const out = scratch.alloc(MaskedRow, value.object.count()) catch return null;
    var it = value.object.iterator();
    var idx: usize = 0;
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const sem = catalog.parseVersion(key) orelse return null;
        const mask = parseSelectorMask(scratch, kv.value_ptr.*, columns, col_vers) orelse return null;
        out[idx] = .{ .key = key, .sem = sem, .mask = mask };
        idx += 1;
    }
    std.mem.sort(MaskedRow, out, {}, lessMaskedRow);
    // Reject duplicate semantic versions spelled differently (e.g. build metadata or leading zeros).
    for (out[1..], 1..) |entry, i| {
        if (out[i - 1].sem.order(entry.sem) != .lt) return null;
    }
    return out;
}

/// Orders `MaskedRow` values by strict SemVer 2.0.0 precedence.
fn lessMaskedRow(_: void, a: MaskedRow, b: MaskedRow) bool {
    return a.sem.order(b.sem) == .lt;
}

/// Evaluates a selector array against `columns`; negative tokens always win and empty results fail.
fn parseSelectorMask(scratch: std.mem.Allocator, value: std.json.Value, columns: [][]const u8, col_vers: []const std.SemanticVersion) ?[]bool {
    if (value != .array or value.array.items.len == 0 or value.array.items.len > max_rows * 2) return null;
    const tokens = scratch.alloc(SelectorToken, value.array.items.len) catch return null;
    for (value.array.items, 0..) |item, idx| {
        if (item != .string) return null;
        tokens[idx] = parseToken(item.string, columns) orelse return null;
    }
    const mask = scratch.alloc(bool, columns.len) catch return null;
    var any_selected = false;
    for (col_vers, 0..) |ver, idx| {
        const selected = versionSelected(tokens, ver);
        mask[idx] = selected;
        if (selected) any_selected = true;
    }
    if (!any_selected) return null;
    return mask;
}

/// Reports whether `ver` matches at least one positive token and no negative token.
fn versionSelected(tokens: []const SelectorToken, ver: std.SemanticVersion) bool {
    var pos = false;
    for (tokens) |tok| {
        if (!tokenMatches(tok, ver)) continue;
        if (tok.negated) return false;
        pos = true;
    }
    return pos;
}

/// Parses one selector token (exact version or half-open `start..end`, optional `!` prefix).
fn parseToken(raw: []const u8, columns: [][]const u8) ?SelectorToken {
    if (raw.len == 0) return null;
    const negated = raw[0] == '!';
    const body = if (negated) raw[1..] else raw;
    if (body.len == 0) return null;
    if (std.mem.indexOf(u8, body, "..")) |sep| {
        const left = body[0..sep];
        const right = body[sep + 2 ..];
        if (std.mem.indexOf(u8, right, "..") != null) return null;
        const start = if (left.len > 0) (catalog.parseVersion(left) orelse return null) else null;
        const end = if (right.len > 0) (catalog.parseVersion(right) orelse return null) else null;
        if (start != null and end != null and start.?.order(end.?) != .lt) return null;
        return .{ .negated = negated, .start = start, .end = end };
    }
    const exact = catalog.parseVersion(body) orelse return null;
    var found = false;
    for (columns) |c| {
        if (std.mem.eql(u8, c, body)) {
            found = true;
            break;
        }
    }
    if (!found) return null;
    return .{ .negated = negated, .exact = exact };
}

/// Reports whether `tok` matches `ver` under strict SemVer 2.0.0 half-open `[start, end)` order.
fn tokenMatches(tok: SelectorToken, ver: std.SemanticVersion) bool {
    if (tok.exact) |exact| return ver.order(exact) == .eq;
    if (tok.start) |start| {
        if (ver.order(start) == .lt) return false;
    }
    if (tok.end) |end| {
        if (ver.order(end) != .lt) return false;
    }
    return true;
}

/// Copies all versions selected by `mask` into `arena` preserving `columns` order.
fn collectMasked(arena: std.mem.Allocator, columns: [][]const u8, mask: []const bool) ?[][]const u8 {
    var count: usize = 0;
    for (mask) |flag| {
        if (flag) count += 1;
    }
    const out = arena.alloc([]const u8, count) catch return null;
    var w: usize = 0;
    for (columns, 0..) |col, idx| {
        if (mask[idx]) {
            out[w] = arena.dupe(u8, col) catch return null;
            w += 1;
        }
    }
    return out;
}

/// Checks basic ISO-8601 UTC shape (`YYYY-MM-DDTHH:MM:SSZ`).
fn validTimestamp(text: []const u8) bool {
    if (text.len < 20 or text.len > 32) return false;
    return text[4] == '-' and text[7] == '-' and text[10] == 'T' and text[text.len - 1] == 'Z';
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
    // transpose: true (dsh is enumerated list, clients maps client -> selector[])
    const transposed =
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,
        \\ "dsh":["0.2.0-rc.1","0.3.0","0.4.0-alpha.1","0.4.0-rc.1","0.4.0"],
        \\ "clients":{
        \\  "0.0.10":["0.3.0..0.4.0","!0.4.0-rc.1"],
        \\  "0.0.9":["..","!0.4.0"]
        \\ }}
    ;
    const doc = parseDocument(arena.allocator(), transposed).?;
    // Normalized rows are sorted strictly by client semver ascending.
    try std.testing.expectEqual(@as(usize, 2), doc.rows.len);
    try std.testing.expectEqualStrings("0.0.9", doc.rows[0].client);
    try std.testing.expectEqualStrings("0.0.10", doc.rows[1].client);
    // 0.0.9 excludes only 0.4.0.
    try std.testing.expect(rowHasVersion(doc.rows[0], "0.2.0-rc.1"));
    try std.testing.expect(rowHasVersion(doc.rows[0], "0.4.0-rc.1"));
    try std.testing.expect(!rowHasVersion(doc.rows[0], "0.4.0"));
    // 0.0.10 uses strict SemVer 2.0.0 half-open [0.3.0, 0.4.0) minus !0.4.0-rc.1:
    // includes 0.3.0 and 0.4.0-alpha.1, excludes 0.2.0-rc.1, 0.4.0-rc.1, and 0.4.0.
    try std.testing.expect(!rowHasVersion(doc.rows[1], "0.2.0-rc.1"));
    try std.testing.expect(rowHasVersion(doc.rows[1], "0.3.0"));
    try std.testing.expect(rowHasVersion(doc.rows[1], "0.4.0-alpha.1"));
    try std.testing.expect(!rowHasVersion(doc.rows[1], "0.4.0-rc.1"));
    try std.testing.expect(!rowHasVersion(doc.rows[1], "0.4.0"));
    // pickVersion and rowAllows stay aligned with channel filtering and baseline exemption.
    try std.testing.expectEqualStrings("0.4.0-rc.1", pickVersion(doc.rows[0], "rc", "0.2.0-rc.1", false).?);
    try std.testing.expectEqualStrings("0.3.0", pickVersion(doc.rows[0], "stable", "0.2.0-rc.1", false).?);
    try std.testing.expectEqualStrings("0.4.0-alpha.1", pickVersion(doc.rows[1], "development", "0.3.0", false).?);
    try std.testing.expect(pickVersion(doc.rows[1], "development", "0.4.0-alpha.1", false) == null);
    try std.testing.expectEqualStrings("0.3.0", pickVersion(doc.rows[1], "rc", "0.4.0-alpha.1", true).?);
    try std.testing.expect(rowAllows(doc.rows[1], "0.2.2-rc.5", "0.2.2-rc.5"));
    try std.testing.expect(!rowAllows(doc.rows[1], "0.2.2-rc.5", "0.5.0"));
    try std.testing.expect(rowAllows(null, "0.2.2-rc.5", "0.5.0"));
}

test "transpose false, half-open omitted bounds, negation precedence, and invalid inputs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const normal =
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":false,
        \\ "clients":["0.0.7","0.0.8","0.0.9","0.0.10"],
        \\ "dsh":{
        \\  "0.2.2-rc.1":[".."],
        \\  "0.2.3-alpha.2":["0.0.8.."],
        \\  "0.2.3-alpha.3":["..0.0.9"],
        \\  "0.3.0-rc.1":["!0.0.8","0.0.7..0.0.10"]
        \\ }}
    ;
    const doc = parseDocument(arena.allocator(), normal).?;
    try std.testing.expectEqual(@as(usize, 4), doc.rows.len);
    // 0.0.7: 0.2.2-rc.1, 0.2.3-alpha.3, 0.3.0-rc.1
    try std.testing.expect(rowHasVersion(doc.rows[0], "0.2.2-rc.1"));
    try std.testing.expect(!rowHasVersion(doc.rows[0], "0.2.3-alpha.2"));
    try std.testing.expect(rowHasVersion(doc.rows[0], "0.2.3-alpha.3"));
    try std.testing.expect(rowHasVersion(doc.rows[0], "0.3.0-rc.1"));
    // 0.0.8: negative !0.0.8 beats 0.0.7..0.0.10 regardless of order.
    try std.testing.expect(!rowHasVersion(doc.rows[1], "0.3.0-rc.1"));
    try std.testing.expect(rowHasVersion(doc.rows[1], "0.2.3-alpha.2"));
    try std.testing.expect(rowHasVersion(doc.rows[1], "0.2.3-alpha.3"));
    // 0.0.9: half-open ..0.0.9 excludes 0.0.9.
    try std.testing.expect(!rowHasVersion(doc.rows[2], "0.2.3-alpha.3"));
    try std.testing.expect(rowHasVersion(doc.rows[2], "0.3.0-rc.1"));
    // 0.0.10: half-open 0.0.7..0.0.10 excludes 0.0.10.
    try std.testing.expect(!rowHasVersion(doc.rows[3], "0.3.0-rc.1"));
    try std.testing.expect(rowHasVersion(doc.rows[3], "0.2.3-alpha.2"));

    const invalids = [_][]const u8{
        // Legacy format rejected
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","clients":[{"client":"0.0.9","recommended":"0.3.0","dsh":[{"version":"0.3.0","channel":"stable","tested_at":"2026-12-24T00:00:00Z"}]}]}
        ,
        // Extra top-level key
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"extra":1,"dsh":["0.3.0"],"clients":{"0.0.9":[".."]}}
        ,
        // Unsorted column array
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.4.0","0.3.0"],"clients":{"0.0.9":[".."]}}
        ,
        // Empty selector
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.3.0"],"clients":{"0.0.9":[]}}
        ,
        // Unknown exact version
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.3.0"],"clients":{"0.0.9":["0.9.9"]}}
        ,
        // Reversed range
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.3.0","0.4.0"],"clients":{"0.0.9":["0.4.0..0.3.0"]}}
        ,
        // Empty resolved set (excluded everything)
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.3.0"],"clients":{"0.0.9":["0.3.0","!0.3.0"]}}
        ,
        // Extra range separator
        \\{"schema":1,"updated_at":"2026-12-24T00:00:00Z","transpose":true,"dsh":["0.3.0"],"clients":{"0.0.9":["0.3.0..0.4.0..0.5.0"]}}
        ,
    };
    for (invalids) |bad| {
        var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer tmp.deinit();
        try std.testing.expect(parseDocument(tmp.allocator(), bad) == null);
    }

    // Selector token count cap: max_rows * 2 passes, max_rows * 2 + 1 fails.
    for ([_]usize{ max_rows * 2, max_rows * 2 + 1 }) |count| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, "{\"schema\":1,\"updated_at\":\"2026-12-24T00:00:00Z\",\"transpose\":true,\"dsh\":[\"0.3.0\"],\"clients\":{\"0.0.9\":[");
        for (0..count) |i| {
            if (i > 0) try buf.append(std.testing.allocator, ',');
            try buf.appendSlice(std.testing.allocator, "\"..\"");
        }
        try buf.appendSlice(std.testing.allocator, "]}}");
        var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer tmp.deinit();
        try std.testing.expect((parseDocument(tmp.allocator(), buf.items) != null) == (count <= max_rows * 2));
    }
}
