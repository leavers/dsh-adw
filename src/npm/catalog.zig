//! Selects and verifies the exact dsh release used by the built-in updater.
const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Maximum decompressed size of the abbreviated registry response.
pub const metadata_limit = 8 * 1024 * 1024;
const name = "@deepseek-ai/dsh";
const registry = "https://registry.npmjs.org/";
const package_path = "node_modules/" ++ name;
const json_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Owned selection. The registry tarball URL is derived from the exact version.
pub const Candidate = struct {
    /// Canonical version without a leading v or build suffix.
    version: [:0]const u8,
    /// SHA-512 SRI value pinned before npm resolves any dependencies.
    integrity: [:0]const u8,

    /// Releases both strings returned by findExact.
    pub fn deinit(self: Candidate, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.integrity);
    }
};

/// Parses a canonical semantic version without build metadata up to 95 bytes.
pub fn parseVersion(text: []const u8) ?std.SemanticVersion {
    if (text.len == 0 or text.len > 95 or std.mem.findScalar(u8, text, '_') != null) return null;
    const version = std.SemanticVersion.parse(text) catch return null;
    if (version.build != null) return null;
    if (version.pre) |pre| {
        if (std.mem.startsWith(u8, pre, "rc")) {
            if (!std.mem.startsWith(u8, pre, "rc.") or pre.len <= 3) return null;
            for (pre[3..]) |c| if (!std.ascii.isDigit(c)) return null;
        }
    }
    return version;
}

/// Classifies a version into the compatibility matrix release channel.
pub fn channelOf(version: []const u8) []const u8 {
    const parsed = parseVersion(version) orelse return "dev";
    const pre = parsed.pre orelse return "stable";
    const first = if (std.mem.indexOfScalar(u8, pre, '.')) |dot| pre[0..dot] else pre;
    if (std.mem.eql(u8, first, "rc")) return "rc";
    if (std.mem.eql(u8, first, "alpha")) return "alpha";
    if (std.mem.eql(u8, first, "beta")) return "beta";
    return "dev";
}

/// Reports whether the given update channel allows versions like `version`.
pub fn channelAllows(channel: []const u8, version: []const u8) bool {
    if (std.mem.eql(u8, channel, "development")) return true;
    const kind = channelOf(version);
    if (std.mem.eql(u8, kind, "stable")) return true;
    if (std.mem.eql(u8, channel, "stable")) return false;
    return std.mem.eql(u8, kind, "rc");
}

/// Validates a version read from disk before using it in an install request.
pub fn validVersion(text: []const u8) bool {
    return parseVersion(text) != null;
}

/// Finds the exact version entry in npm registry metadata and verifies its tarball and SRI.
pub fn findExact(allocator: Allocator, metadata: []const u8, version: []const u8) !?Candidate {
    if (metadata.len > metadata_limit) return error.MetadataTooLarge;
    _ = parseVersion(version) orelse return error.InvalidVersion;
    const document = std.json.parseFromSlice(Registry, allocator, metadata, json_options) catch return error.InvalidMetadata;
    defer document.deinit();
    if (!std.mem.eql(u8, name, document.value.name)) return error.InvalidMetadata;
    const versions = document.value.versions.map;
    const index = for (versions.keys(), 0..) |key, i| {
        if (std.mem.eql(u8, key, version)) break i;
    } else return null;
    const entry = versions.values()[index];
    if (!std.mem.eql(u8, versions.keys()[index], entry.version) or !std.mem.eql(u8, entry.name orelse name, name) or
        !validRelease(entry.version, entry.dist.tarball, entry.dist.integrity)) return error.InvalidMetadata;
    const owned_version = try allocator.dupeSentinel(u8, entry.version, 0);
    errdefer allocator.free(owned_version);
    return .{ .version = owned_version, .integrity = try allocator.dupeSentinel(u8, entry.dist.integrity, 0) };
}

/// Fields retained from the npm abbreviated metadata document.
const Registry = struct {
    /// Package requested from the official registry.
    name: []const u8,
    /// Release records keyed by canonical version.
    versions: std.json.ArrayHashMap(struct {
        name: ?[]const u8 = null,
        version: []const u8 = "",
        dist: struct { tarball: []const u8 = "", integrity: []const u8 = "" } = .{},
    }),
};

/// Checks the exact tarball path and a complete base64 SHA-512 digest.
fn validRelease(version: []const u8, url: []const u8, integrity: []const u8) bool {
    var buffer: [160]u8 = undefined;
    const expected = std.fmt.bufPrint(&buffer, registry ++ name ++ "/-/dsh-{s}.tgz", .{version}) catch return false;
    return std.mem.eql(u8, expected, url) and validIntegrity(integrity);
}

/// Rejects truncated or malformed Subresource Integrity strings.
fn validIntegrity(value: []const u8) bool {
    if (!std.mem.startsWith(u8, value, "sha512-")) return false;
    const encoded = value[7..];
    const decoder = std.base64.standard.Decoder;
    var digest: [64]u8 = undefined;
    if ((decoder.calcSizeForSlice(encoded) catch return false) != digest.len) return false;
    decoder.decode(&digest, encoded) catch return false;
    return true;
}

/// Identity fields from the installed package.json.
const Manifest = struct {
    /// Expected scoped package name.
    name: []const u8,
    /// Release reported by the installed package.
    version: []const u8,
};

/// Reads the manifest beneath a trusted install root without following package symlinks.
pub fn installedVersion(allocator: Allocator, root: []const u8) ![:0]u8 {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const dir = try std.Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false });
    defer dir.close(io);
    return installedVersionAt(allocator, io, dir);
}

/// Check the entry point and manifest relative to the same pinned installation.
pub fn installedVersionAt(allocator: Allocator, io: std.Io, root: std.Io.Dir) ![:0]u8 {
    var dir = try root.openDir(io, "node_modules", .{ .follow_symlinks = false });
    defer dir.close(io);
    for ([_][]const u8{ "@deepseek-ai", "dsh" }) |part| {
        const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    const lib = try dir.openDir(io, "lib", .{ .follow_symlinks = false });
    defer lib.close(io);
    const entry = try lib.statFile(io, "bin.js", .{ .follow_symlinks = false });
    if (entry.kind != .file or entry.nlink != 1) return error.InvalidFile;
    const data = try readDocument(allocator, io, dir, "package.json");
    defer allocator.free(data);
    const doc = std.json.parseFromSlice(Manifest, allocator, data, json_options) catch return error.InvalidPackage;
    defer doc.deinit();
    if (!std.mem.eql(u8, doc.value.name, name) or !validVersion(doc.value.version)) return error.InvalidPackage;
    return allocator.dupeSentinel(u8, doc.value.version, 0);
}

/// Reads only regular package files with a bounded size.
fn readDocument(allocator: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ![]u8 {
    const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidPackage;
    const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(allocator, .limited(metadata_limit));
}

const Dependencies = std.json.ArrayHashMap([]const u8);

/// Lockfile v3 records every concrete package under its installation path.
const LockedPackage = struct {
    /// Explicit identity when npm includes a name.
    name: ?[]const u8 = null,
    /// Version used to derive the registry tarball URL.
    version: []const u8 = "",
    /// SHA-512 digest checked by npm during extraction.
    integrity: []const u8 = "",
    /// Exact immutable tarball requested by ci.
    resolved: []const u8 = "",
    /// Local links cannot be published as a release.
    link: bool = false,
    /// Required package specifications.
    dependencies: Dependencies = .{},
    /// Optional package specifications, including platform-specific packages.
    optionalDependencies: Dependencies = .{},
    /// Peer package specifications used by npm resolution.
    peerDependencies: Dependencies = .{},

    /// Reject URL and path specifications in every dependency group.
    fn validDependencies(self: LockedPackage) bool {
        for ([_]Dependencies{ self.dependencies, self.optionalDependencies, self.peerDependencies }) |deps| {
            for (deps.map.values()) |spec| {
                if (std.mem.findAny(u8, spec, ":/\\") != null) return false;
            }
        }
        return true;
    }
};

/// Returns the final package name, rejecting traversal and non-npm paths.
fn packageName(path: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |modules| {
        if (!std.mem.eql(u8, modules, "node_modules")) return null;
        const start = parts.index orelse return null;
        const first = parts.next() orelse return null;
        if (first.len == 0 or first[0] == '.') return null;
        if (first[0] == '@') {
            const second = parts.next() orelse return null;
            if (first.len == 1 or second.len == 0 or second[0] == '.') return null;
        }
        if (parts.index == null) return path[start..];
    }
    return null;
}

/// Only normal registry tarballs may be fetched by ci, including nested dependencies.
fn officialPackage(path: []const u8, package: LockedPackage) bool {
    const dep = packageName(path) orelse return false;
    if (!std.mem.eql(u8, package.name orelse dep, dep)) return false;
    if (package.version.len == 0 or !validIntegrity(package.integrity)) return false;
    if (std.mem.findAny(u8, package.resolved, "\\%?#\x00\r\n\t ") != null or
        std.mem.findScalar(u8, package.version, '/') != null) return false;
    var buf: [1024]u8 = undefined;
    const expected = std.fmt.bufPrint(&buf, registry ++ "{s}/-/{s}-{s}.tgz", .{
        dep, std.fs.path.basename(dep), package.version,
    }) catch return false;
    return std.mem.eql(u8, package.resolved, expected);
}

/// npm lockfile fields needed to verify the resolved tree.
const Lock = struct {
    /// Only format 3 is supported.
    lockfileVersion: u32,
    /// Packages keyed by their relative installation paths.
    packages: std.json.ArrayHashMap(LockedPackage),
};

/// Checks the generated lock before handing the exact, digest-pinned tree to npm ci.
pub fn validateLock(allocator: Allocator, dir: std.Io.Dir, candidate: Candidate) !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const data = readDocument(allocator, threaded.io(), dir, "package-lock.json") catch return error.InvalidLock;
    defer allocator.free(data);
    const doc = std.json.parseFromSlice(Lock, allocator, data, json_options) catch return error.InvalidLock;
    defer doc.deinit();
    if (doc.value.lockfileVersion != 3) return error.InvalidLock;
    const packages = doc.value.packages.map;
    const root = packages.get("") orelse return error.InvalidLock;
    const dsh = packages.get(package_path) orelse return error.InvalidLock;
    if (root.resolved.len != 0 or root.dependencies.map.count() != 1) return error.InvalidLock;
    if (!std.mem.eql(u8, root.dependencies.map.get(name) orelse "", candidate.version) or
        !std.mem.eql(u8, dsh.version, candidate.version) or !std.mem.eql(u8, dsh.integrity, candidate.integrity)) return error.InvalidLock;
    for (packages.keys(), packages.values()) |path, package| {
        if (package.link or (path.len != 0 and !officialPackage(path, package))) return error.InvalidLock;
        if (!package.validDependencies()) return error.InvalidLock;
    }
}

const fixture_digest = "sha512-/eufudw+aFY1LKLolT6yFE6UMmYRl7fMJ/DEONSIyR6wI3slHWITBsANRGqXEY8FRzqUxwh7QEaGiZHcJPVThg==";

/// Abbreviated registry entry with the given version key.
fn release(comptime version: []const u8) []const u8 {
    return "\"" ++ version ++ "\":{\"version\":\"" ++ version ++ "\",\"dist\":{\"tarball\":\"https://registry.npmjs.org/@deepseek-ai/dsh/-/dsh-" ++ version ++ ".tgz\",\"integrity\":\"" ++ fixture_digest ++ "\"}}";
}

test "findExact rejects oversized responses, malformed JSON, foreign tarballs and malformed digests" {
    const oversized = try testing.allocator.alloc(u8, metadata_limit + 1);
    defer testing.allocator.free(oversized);
    try testing.expectError(error.MetadataTooLarge, findExact(testing.allocator, oversized, "0.1.0"));
    try testing.expectError(error.InvalidMetadata, findExact(testing.allocator, "{", "0.1.0"));
    try testing.expectError(error.InvalidVersion, findExact(testing.allocator, "{}", "bad_version"));
    const metadata = comptime "{\"name\":\"@deepseek-ai/dsh\",\"versions\":{" ++ release("2.0.0") ++ "}}";
    for ([_][]const u8{ "registry.npmjs.org", "sha512-", "dsh-2.0.0.tgz", fixture_digest }) |invalid| {
        const modified = try std.mem.replaceOwned(u8, testing.allocator, metadata, invalid, "bad");
        defer testing.allocator.free(modified);
        try testing.expectError(error.InvalidMetadata, findExact(testing.allocator, modified, "2.0.0"));
    }
}

test "validVersion rejects unsafe or noncanonical versions and accepts prereleases" {
    for ([_][]const u8{
        "01.0.0",                        "1_2.0.0",                  "1.2.3+abc",   "1.2.3-rc.",
        "1.2.3-rc.-1",                   "1.2.3-rc.01",              "1.2.3-rc.1a", "1.2.3-rc.1.0",
        "1.2.3-rc.18446744073709551616", "18446744073709551616.0.1", "1.2.3-..",    "123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890.0.0",
    }) |text| {
        try testing.expect(!validVersion(text));
    }
    try testing.expect(validVersion("0.4.0-alpha.1"));
    try testing.expect(validVersion("0.4.0-beta.2"));
    try testing.expectEqualStrings("alpha", channelOf("0.4.0-alpha.1"));
    try testing.expectEqualStrings("beta", channelOf("0.4.0-beta"));
    try testing.expectEqualStrings("rc", channelOf("0.3.0-rc.5"));
    try testing.expectEqualStrings("stable", channelOf("0.3.0"));
    try testing.expectEqualStrings("dev", channelOf("0.3.0-nightly.1"));
    try testing.expectEqualStrings("dev", channelOf("bad"));
    try testing.expect(channelAllows("stable", "1.0.0"));
    try testing.expect(!channelAllows("stable", "1.0.0-rc.1"));
    try testing.expect(channelAllows("rc", "1.0.0-rc.1"));
    try testing.expect(!channelAllows("rc", "1.0.0-alpha.1"));
    try testing.expect(channelAllows("development", "1.0.0-alpha.1"));
}

test "findExact returns only the requested verified release" {
    const metadata = comptime "{\"name\":\"@deepseek-ai/dsh\",\"versions\":{" ++
        release("1.2.4-rc.10") ++ "," ++ release("1.2.3") ++ "," ++ release("0.4.0-alpha.1") ++ "}}";
    const alpha = (try findExact(testing.allocator, metadata, "0.4.0-alpha.1")).?;
    defer alpha.deinit(testing.allocator);
    try testing.expectEqualStrings("0.4.0-alpha.1", alpha.version);
    try testing.expect(try findExact(testing.allocator, metadata, "9.9.9") == null);
    const bad = try std.mem.replaceOwned(u8, testing.allocator, metadata, fixture_digest, "sha512-bad");
    defer testing.allocator.free(bad);
    try testing.expectError(error.InvalidMetadata, findExact(testing.allocator, bad, "1.2.3"));
}

test "installedVersion verifies the package at the supplied installation root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    try tmp.dir.createDirPath(testing.io, package_path ++ "/lib");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = package_path ++ "/lib/bin.js", .data = "dsh" });
    const manifest = package_path ++ "/package.json";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = manifest, .data =
        \\{"name":"@deepseek-ai/dsh","version":"2.1.0-rc.3","other":true}
    });
    const version = try installedVersion(testing.allocator, root);
    defer testing.allocator.free(version);
    try testing.expectEqualStrings("2.1.0-rc.3", version);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = manifest, .data =
        \\{"name":"other","version":"2.1.0-rc.3"}
    });
    try testing.expectError(error.InvalidPackage, installedVersion(testing.allocator, root));
}

test "validateLock binds the exact dsh tarball and verifies all dependency sources and digests" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidate = Candidate{ .version = "1.2.3", .integrity = fixture_digest };
    const lock =
        \\{"lockfileVersion":3,"packages":{"":{"dependencies":{"@deepseek-ai/dsh":"1.2.3"}},
        \\"node_modules/@deepseek-ai/dsh":{"version":"1.2.3","resolved":"https://registry.npmjs.org/@deepseek-ai/dsh/-/dsh-1.2.3.tgz",
    ++ "\"integrity\":\"" ++ fixture_digest ++ "\"},\"node_modules/dep\":{\"version\":\"1.0.0\",\"integrity\":\"" ++ fixture_digest ++ "\",\"resolved\":\"https://registry.npmjs.org/dep/-/dep-1.0.0.tgz\"}}}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "package-lock.json", .data = lock });
    try validateLock(testing.allocator, tmp.dir, candidate);
    for ([_][2][]const u8{
        .{ "\"version\":\"1.2.3\"", "\"version\":\"1.2.4\"" },
        .{ "dsh-1.2.3.tgz", "dsh-1.2.4.tgz" },
        .{ "sha512-/euf", "sha512-Aeuf" },
        .{ "registry.npmjs.org/dep", "registry.npmjs.org@other.invalid/dep" },
        .{ "https://registry.npmjs.org/dep", "git+https://registry.npmjs.org/dep" },
        .{ "\"version\":\"1.0.0\"", "\"link\":true" },
        .{ "\"version\":\"1.0.0\",\"integrity\"", "\"version\":\"1.0.0\",\"other\"" },
        .{ "node_modules/dep", "node_modules/../dep" },
        .{ "\"dependencies\"", "\"resolved\":\"file:../dep\",\"dependencies\"" },
        .{ "\"version\":\"1.2.3\"", "\"name\":\"other\",\"version\":\"1.2.3\"" },
        .{ "\"version\":\"1.0.0\"", "\"dependencies\":{\"bad\":\"file:../other\"},\"version\":\"1.0.0\"" },
    }) |change| {
        const modified = try std.mem.replaceOwned(u8, testing.allocator, lock, change[0], change[1]);
        defer testing.allocator.free(modified);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "package-lock.json", .data = modified });
        try testing.expectError(error.InvalidLock, validateLock(testing.allocator, tmp.dir, candidate));
    }
}
