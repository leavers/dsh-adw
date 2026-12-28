//! Local loading and background refresh of the signed compatibility matrix.
const std = @import("std");
const catalog = @import("../npm/catalog.zig");
const matrix_verify = @import("matrix_verify.zig");
const snapshot = @import("matrix_snapshot");
const options = @import("build_options");
const soup = @import("soup_abi");

/// Matrix download origin on `main`.
const remote_base: [:0]const u8 = "https://raw.githubusercontent.com/leavers/dsh-adw/main/data/compact/";

/// Maximum age of a fresh cache entry in seconds (24 hours).
const cache_ttl_seconds: i64 = 24 * 3600;

/// Loaded matrix document plus cache provenance metadata.
pub const Matrix = struct {
    /// Arena owning every row and string slice in `document`.
    arena: std.heap.ArenaAllocator,
    /// Validated rows parsed from JSON.
    rows: []matrix_verify.ClientRow,
    /// Document update timestamp.
    updated_at: []const u8,
    /// Whether a cache entry is younger than 24 hours.
    fresh: bool,
    /// Origin of this matrix copy.
    source: enum { cache, snapshot },

    /// Frees the backing arena.
    pub fn deinit(self: *Matrix) void {
        self.arena.deinit();
    }

    /// Finds the row matching `client_version` or returns null when unlisted.
    pub fn findRow(self: *const Matrix, client_version: []const u8) ?matrix_verify.ClientRow {
        const target = catalog.parseVersion(client_version) orelse return null;
        for (self.rows) |row| {
            const v = catalog.parseVersion(row.client) orelse continue;
            if (v.order(target) == .eq) return row;
        }
        return null;
    }
};

/// Returns whether `dsh_version` is allowed for `client_version` (fails open when unknown).
pub fn isAllowed(view: ?*const Matrix, client_version: []const u8, dsh_version: []const u8) bool {
    const m = view orelse return true;
    return matrix_verify.rowAllows(m.findRow(client_version), options.dsh_baseline, dsh_version);
}

/// Loads the verified cache or falls back to the embedded snapshot without network access.
pub fn loadLocal(allocator: std.mem.Allocator) ?Matrix {
    if (defaultCacheDir(allocator)) |dir| {
        defer allocator.free(dir);
        if (loadCacheFromDir(allocator, dir)) |cached| return cached;
    }
    return loadSnapshot(allocator);
}

/// Refreshes the local matrix cache from GitHub when stale; never deletes a valid cache on failure.
pub fn refreshIfStale(allocator: std.mem.Allocator) bool {
    if (loadLocalCacheOnly(allocator)) |cached| {
        var m = cached;
        defer m.deinit();
        if (m.fresh) return true;
    }
    const dir = defaultCacheDir(allocator) orelse return false;
    defer allocator.free(dir);
    return refreshFromRemote(allocator, dir);
}

/// Resolves `$XDG_CACHE_HOME/dsh-adw/compat-matrix` or `$HOME/.cache/dsh-adw/compat-matrix`.
fn defaultCacheDir(allocator: std.mem.Allocator) ?[]u8 {
    const base = blk: {
        if (std.c.getenv("XDG_CACHE_HOME")) |x| {
            const span = std.mem.span(x);
            if (span.len > 0) break :blk span;
        }
        if (std.c.getenv("HOME")) |h| {
            return std.fmt.allocPrint(allocator, "{s}/.cache/dsh-adw/compat-matrix", .{std.mem.span(h)}) catch null;
        }
        return null;
    };
    return std.fmt.allocPrint(allocator, "{s}/dsh-adw/compat-matrix", .{base}) catch null;
}

/// Loads only the verified disk cache (ignoring the embedded snapshot).
fn loadLocalCacheOnly(allocator: std.mem.Allocator) ?Matrix {
    const dir = defaultCacheDir(allocator) orelse return null;
    defer allocator.free(dir);
    return loadCacheFromDir(allocator, dir);
}

/// Reads and verifies the three cache files from `dir_path`.
fn loadCacheFromDir(allocator: std.mem.Allocator, dir_path: []const u8) ?Matrix {
    const json_bytes = readJoin(allocator, dir_path, "matrix.json", matrix_verify.max_file_bytes) orelse return null;
    defer allocator.free(json_bytes);
    const sig_text = readJoin(allocator, dir_path, "matrix.json.sig", 16 * 1024) orelse return null;
    defer allocator.free(sig_text);
    if (!matrix_verify.verifyDetached(json_bytes, sig_text, matrix_verify.activePublicKeyB64())) return null;
    const ts_text = readJoin(allocator, dir_path, "cached_at", 128) orelse return null;
    defer allocator.free(ts_text);
    const fresh = isFreshTimestamp(ts_text);
    return parseOwned(allocator, json_bytes, .cache, fresh);
}

/// Builds a `Matrix` from the embedded build-time snapshot.
fn loadSnapshot(allocator: std.mem.Allocator) ?Matrix {
    return parseOwned(allocator, snapshot.json, .snapshot, false);
}

/// Deep-copies validated JSON into a `Matrix` arena.
pub fn parseOwned(allocator: std.mem.Allocator, json_bytes: []const u8, source: @TypeOf(@as(Matrix, undefined).source), fresh: bool) ?Matrix {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const doc = matrix_verify.parseDocument(arena.allocator(), json_bytes) orelse return null;
    return .{
        .arena = arena,
        .rows = doc.rows,
        .updated_at = doc.updated_at,
        .fresh = fresh,
        .source = source,
    };
}

/// Reads `dir_path/name` into an allocated buffer.
fn readJoin(allocator: std.mem.Allocator, dir_path: []const u8, name: []const u8, max_bytes: usize) ?[]u8 {
    const full = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name }) catch return null;
    defer allocator.free(full);
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(max_bytes)) catch null;
}

/// Parses `cached_at` Unix seconds and checks the 24h TTL with 5-minute clock skew tolerance.
fn isFreshTimestamp(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const saved = std.fmt.parseInt(i64, trimmed, 10) catch return false;
    return freshAt(saved, nowUnix());
}

/// Pure freshness check separated for unit tests.
fn freshAt(saved: i64, now: i64) bool {
    return now - saved < cache_ttl_seconds and now >= saved - 300;
}

/// Current Unix time in seconds.
fn nowUnix() i64 {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const ts = std.Io.Clock.now(.real, threaded.io()).toNanoseconds();
    return @intCast(@divTrunc(ts, std.time.ns_per_s));
}

/// Resolves the matrix base URL, allowing a loopback fixture only in E2E builds.
fn matrixBaseUrl() [:0]const u8 {
    if (comptime options.e2e) {
        if (std.c.getenv("DSH_ADW_MATRIX_URL")) |raw| {
            const url = std.mem.span(raw);
            if (std.mem.startsWith(u8, url, "http://127.0.0.1:")) return url;
        }
    }
    return remote_base;
}

/// Downloads, verifies, and atomically writes the remote matrix into `dir_path`.
fn refreshFromRemote(allocator: std.mem.Allocator, dir_path: []const u8) bool {
    const base = matrixBaseUrl();
    const json_url = std.fmt.allocPrintSentinel(allocator, "{s}matrix.json", .{base}, 0) catch return false;
    defer allocator.free(json_url);
    const sig_url = std.fmt.allocPrintSentinel(allocator, "{s}matrix.json.sig", .{base}, 0) catch return false;
    defer allocator.free(sig_url);
    var json_resp = soup.get(allocator, json_url, .{ .timeout_ms = 10_000, .max_bytes = matrix_verify.max_file_bytes, .direct = options.e2e }) catch return false;
    defer json_resp.deinit(allocator);
    if (json_resp.status != 200) return false;
    var sig_resp = soup.get(allocator, sig_url, .{ .timeout_ms = 10_000, .max_bytes = 16 * 1024, .direct = options.e2e }) catch return false;
    defer sig_resp.deinit(allocator);
    if (sig_resp.status != 200) return false;
    if (!matrix_verify.verifyDetached(json_resp.body, sig_resp.body, matrix_verify.activePublicKeyB64())) return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    if (matrix_verify.parseDocument(arena.allocator(), json_resp.body) == null) return false;
    return writeCacheToDir(allocator, dir_path, json_resp.body, sig_resp.body, nowUnix());
}

/// Atomically writes `matrix.json`, `matrix.json.sig`, and `cached_at` into `dir_path`.
fn writeCacheToDir(allocator: std.mem.Allocator, dir_path: []const u8, json_bytes: []const u8, sig_text: []const u8, timestamp: i64) bool {
    var io_threaded: std.Io.Threaded = .init_single_threaded;
    defer io_threaded.deinit();
    std.Io.Dir.cwd().createDirPath(io_threaded.io(), dir_path) catch return false;
    const stamp = std.fmt.allocPrint(allocator, "{d}\n", .{timestamp}) catch return false;
    defer allocator.free(stamp);
    const files = [_][2][]const u8{
        .{ "matrix.json", json_bytes },
        .{ "matrix.json.sig", sig_text },
        .{ "cached_at", stamp },
    };
    for (files) |entry| {
        const dst = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry[0] }) catch return false;
        defer allocator.free(dst);
        const tmp = std.fmt.allocPrint(allocator, "{s}/{s}.tmp", .{ dir_path, entry[0] }) catch return false;
        defer allocator.free(tmp);
        var threaded: std.Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        const io = threaded.io();
        const cwd = std.Io.Dir.cwd();
        cwd.writeFile(io, .{ .sub_path = tmp, .data = entry[1] }) catch return false;
        std.Io.Dir.rename(cwd, tmp, cwd, dst, io) catch return false;
    }
    return true;
}

test "cache freshness, local verified cache, and snapshot fallback" {
    try std.testing.expect(freshAt(1000, 1000 + 3600));
    try std.testing.expect(!freshAt(1000, 1000 + 25 * 3600));
    try std.testing.expect(!freshAt(1000, 500));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    const base_real = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base_real);

    // Without valid cache files, loadCacheFromDir returns null and loadSnapshot succeeds.
    try std.testing.expect(loadCacheFromDir(std.testing.allocator, base_real) == null);
    var snap = loadSnapshot(std.testing.allocator) orelse return error.TestUnexpectedResult;
    defer snap.deinit();
    try std.testing.expect(snap.source == .snapshot);
    // Release gate decouples version bumps from pre-signed rows; CI backfills after merge.
    try std.testing.expect(snap.rows.len > 0);
    // An unlisted client version fails open for warnings while pausing auto-updates.
    try std.testing.expect(isAllowed(&snap, "99.99.99", "0.9.9"));
}
