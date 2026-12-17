//! Host `dsh` executable discovery, interactive shell detection, and
//! child-process `PATH` construction for non-Flatpak builds.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");

/// Default system-wide directories checked after user-local and JS toolchain paths.
const default_system_dirs = [_][]const u8{
    "/home/linuxbrew/.linuxbrew/bin",
    "/usr/local/bin",
    "/usr/bin",
};

/// Known interactive shell executable names.
const shell_names = [_][]const u8{
    "bash",   "zsh",   "fish", "sh",   "dash", "ash", "ksh",
    "mksh",   "pdksh", "oksh", "lksh", "tcsh", "csh", "nu",
    "elvish", "xonsh", "yash", "ion",  "oil",  "osh",
};

/// Environment directories and overrides inspected when locating host `dsh`.
const SearchContext = struct {
    /// Inherited `PATH` environment variable value.
    path_env: ?[]const u8 = null,
    /// Current user's home directory.
    home: []const u8,
    /// Current user's XDG data directory.
    data_dir: []const u8,
    /// Current user's XDG config directory.
    config_dir: []const u8,
    /// Optional `PNPM_HOME` override.
    pnpm_home: ?[]const u8 = null,
    /// Optional `NPM_CONFIG_PREFIX` / `npm_config_prefix` override.
    npm_prefix: ?[]const u8 = null,
    /// Optional `NVM_DIR` override.
    nvm_dir: ?[]const u8 = null,
    /// Optional `FNM_DIR` override.
    fnm_dir: ?[]const u8 = null,
    /// Optional `VOLTA_HOME` override.
    volta_home: ?[]const u8 = null,
    /// Optional `MISE_DATA_DIR` override.
    mise_data_dir: ?[]const u8 = null,
    /// Optional `ASDF_DATA_DIR` override.
    asdf_data_dir: ?[]const u8 = null,
    /// Optional `PROTO_HOME` override.
    proto_home: ?[]const u8 = null,
    /// Optional `N_PREFIX` override.
    n_prefix: ?[]const u8 = null,
    /// Optional `BUN_INSTALL` override.
    bun_install: ?[]const u8 = null,
    /// System directories checked after user-local and JS toolchain paths.
    system_dirs: []const []const u8 = &default_system_dirs,
};

/// Reads a `/proc/<pid>/<name>` file, returning null when unreadable.
pub fn readProcessFile(allocator: std.mem.Allocator, pid: []const u8, name: []const u8) !?[]u8 {
    const path = try std.fmt.allocPrintSentinel(allocator, "/proc/{s}/{s}", .{ pid, name }, 0);
    defer allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
    defer glib.free(contents);
    return try allocator.dupe(u8, contents[0..length]);
}

/// Reads a non-empty environment variable slice from GLib.
fn envSlice(name: [*:0]const u8) ?[]const u8 {
    const raw = glib.getenv(name) orelse return null;
    const value = std.mem.span(raw);
    return if (value.len == 0) null else value;
}

/// Captures the current user's GLib and toolchain environment for `dsh` lookup.
fn currentSearchContext() SearchContext {
    return .{
        .path_env = envSlice("PATH"),
        .home = std.mem.span(glib.getHomeDir()),
        .data_dir = std.mem.span(glib.getUserDataDir()),
        .config_dir = std.mem.span(glib.getUserConfigDir()),
        .pnpm_home = envSlice("PNPM_HOME"),
        .npm_prefix = envSlice("NPM_CONFIG_PREFIX") orelse envSlice("npm_config_prefix"),
        .nvm_dir = envSlice("NVM_DIR"),
        .fnm_dir = envSlice("FNM_DIR"),
        .volta_home = envSlice("VOLTA_HOME"),
        .mise_data_dir = envSlice("MISE_DATA_DIR"),
        .asdf_data_dir = envSlice("ASDF_DATA_DIR"),
        .proto_home = envSlice("PROTO_HOME"),
        .n_prefix = envSlice("N_PREFIX"),
        .bun_install = envSlice("BUN_INSTALL"),
    };
}

/// Frees a list of owned sentinel-terminated directory paths.
fn freeDirList(allocator: std.mem.Allocator, dirs: *std.ArrayList([:0]u8)) void {
    for (dirs.items) |dir| allocator.free(dir);
    dirs.deinit(allocator);
}

/// Appends `raw` to `dirs` if non-empty, unique, and (when requested) an existing directory.
fn appendUniqueDir(
    allocator: std.mem.Allocator,
    dirs: *std.ArrayList([:0]u8),
    raw: []const u8,
    require_existing: bool,
) !void {
    const trimmed = if (raw.len > 1) std.mem.trimEnd(u8, raw, "/") else raw;
    if (trimmed.len == 0) return;
    for (dirs.items) |existing| {
        if (std.mem.eql(u8, existing, trimmed)) return;
    }
    const copy = try allocator.dupeSentinel(u8, trimmed, 0);
    errdefer allocator.free(copy);
    if (require_existing and glib.fileTest(copy, .{ .is_dir = true }) == 0) {
        allocator.free(copy);
        return;
    }
    try dirs.append(allocator, copy);
}

/// Formats `{base}/{suffix}` and appends it when the directory exists.
fn appendSubdir(
    allocator: std.mem.Allocator,
    dirs: *std.ArrayList([:0]u8),
    base: []const u8,
    suffix: []const u8,
) !void {
    const clean = std.mem.trimEnd(u8, base, "/");
    if (clean.len == 0) return;
    const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ clean, suffix });
    defer allocator.free(joined);
    try appendUniqueDir(allocator, dirs, joined, true);
}

/// Parses up to three numeric semver components from a version directory name.
fn parseSemver(name: []const u8) ?[3]u64 {
    const trimmed = if (std.mem.startsWith(u8, name, "v")) name[1..] else name;
    var parts = std.mem.splitScalar(u8, trimmed, '.');
    const major = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null;
    const minor = std.fmt.parseInt(u64, parts.next() orelse "0", 10) catch return null;
    const patch_raw = parts.next() orelse "0";
    const patch_end = std.mem.indexOfAny(u8, patch_raw, "-+") orelse patch_raw.len;
    const patch = std.fmt.parseInt(u64, patch_raw[0..patch_end], 10) catch return null;
    return .{ major, minor, patch };
}

/// Sorts version directory names newest-first so newer Node installs come first.
fn versionDesc(_: void, lhs: []const u8, rhs: []const u8) bool {
    const a = parseSemver(lhs);
    const b = parseSemver(rhs);
    if (a != null and b != null) {
        for (a.?, b.?) |va, vb| {
            if (va != vb) return va > vb;
        }
        return std.mem.order(u8, lhs, rhs) == .gt;
    }
    if (a != null) return true;
    if (b != null) return false;
    return std.mem.order(u8, lhs, rhs) == .gt;
}

/// Appends `<versions_root>/<entry>/<bin_suffix>` for each subdirectory, newest first.
fn appendVersionedBins(
    allocator: std.mem.Allocator,
    dirs: *std.ArrayList([:0]u8),
    versions_root: [:0]const u8,
    bin_suffix: []const u8,
) !void {
    const dir = glib.Dir.open(versions_root, 0, null) orelse return;
    defer glib.Dir.close(dir);

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    while (true) {
        const entry = glib.Dir.readName(dir);
        if (@intFromPtr(entry) == 0) break;
        const name = std.mem.span(entry);
        if (name.len == 0 or name[0] == '.') continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try allocator.dupe(u8, name));
    }
    std.mem.sort([]u8, names.items, {}, versionDesc);

    for (names.items) |name| {
        const joined = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}", .{ versions_root, name, bin_suffix });
        defer allocator.free(joined);
        try appendUniqueDir(allocator, dirs, joined, true);
    }
}

/// Appends nvm's default alias (when direct) followed by all installed Node versions.
fn appendNvmBins(allocator: std.mem.Allocator, dirs: *std.ArrayList([:0]u8), nvm_root: []const u8) !void {
    const alias_path = try std.fmt.allocPrintSentinel(allocator, "{s}/alias/default", .{nvm_root}, 0);
    defer allocator.free(alias_path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(alias_path, &contents, &length, null) != 0) {
        defer glib.free(contents);
        const alias = std.mem.trim(u8, contents[0..length], " \t\r\n");
        if (alias.len > 0 and std.mem.indexOfScalar(u8, alias, '/') == null) {
            const direct = try std.fmt.allocPrint(allocator, "{s}/versions/node/{s}/bin", .{ nvm_root, alias });
            defer allocator.free(direct);
            try appendUniqueDir(allocator, dirs, direct, true);
            if (alias[0] != 'v') {
                const prefixed = try std.fmt.allocPrint(allocator, "{s}/versions/node/v{s}/bin", .{ nvm_root, alias });
                defer allocator.free(prefixed);
                try appendUniqueDir(allocator, dirs, prefixed, true);
            }
        }
    }
    const versions_root = try std.fmt.allocPrintSentinel(allocator, "{s}/versions/node", .{nvm_root}, 0);
    defer allocator.free(versions_root);
    try appendVersionedBins(allocator, dirs, versions_root, "bin");
}

/// Appends fnm's default alias and installed Node versions under `fnm_root`.
fn appendFnmBins(allocator: std.mem.Allocator, dirs: *std.ArrayList([:0]u8), fnm_root: []const u8) !void {
    try appendSubdir(allocator, dirs, fnm_root, "aliases/default/bin");
    const versions_root = try std.fmt.allocPrintSentinel(allocator, "{s}/node-versions", .{fnm_root}, 0);
    defer allocator.free(versions_root);
    try appendVersionedBins(allocator, dirs, versions_root, "installation/bin");
}

/// Appends `{override}/{suffix}` when `override` is set, else `{fallback_base}/{fallback_sub}`.
fn appendOptionalToolDir(
    allocator: std.mem.Allocator,
    dirs: *std.ArrayList([:0]u8),
    override: ?[]const u8,
    override_sub: []const u8,
    fallback_base: []const u8,
    fallback_sub: []const u8,
) !void {
    if (override) |base| {
        try appendSubdir(allocator, dirs, base, override_sub);
    } else {
        try appendSubdir(allocator, dirs, fallback_base, fallback_sub);
    }
}

/// Returns whether `dir` equals `base` or is a subdirectory of `base`.
fn isUnderDir(dir: []const u8, base: []const u8) bool {
    const clean = if (base.len > 1) std.mem.trimEnd(u8, base, "/") else base;
    if (clean.len == 0) return false;
    if (std.mem.eql(u8, dir, clean)) return true;
    return dir.len > clean.len and std.mem.startsWith(u8, dir, clean) and dir[clean.len] == '/';
}

/// Returns whether `dir` is a system-wide directory rather than a user-owned path.
fn isSystemDir(dir: []const u8, ctx: SearchContext) bool {
    if (isUnderDir(dir, ctx.home) or isUnderDir(dir, ctx.data_dir) or isUnderDir(dir, ctx.config_dir)) {
        return false;
    }
    for (ctx.system_dirs) |sys_dir| {
        const clean = if (sys_dir.len > 1) std.mem.trimEnd(u8, sys_dir, "/") else sys_dir;
        if (std.mem.eql(u8, dir, clean)) return true;
    }
    if (std.mem.eql(u8, dir, "/usr") or std.mem.eql(u8, dir, "/bin") or std.mem.eql(u8, dir, "/sbin")) return true;
    for ([_][]const u8{ "/usr/", "/opt/", "/snap/", "/run/current-system/", "/home/linuxbrew/.linuxbrew" }) |prefix| {
        if (std.mem.startsWith(u8, dir, prefix)) return true;
    }
    return false;
}

/// Appends entries from `path_env` matching `want_system` in order.
fn appendPathEnv(
    allocator: std.mem.Allocator,
    dirs: *std.ArrayList([:0]u8),
    ctx: SearchContext,
    want_system: bool,
) !void {
    const value = ctx.path_env orelse return;
    var entries = std.mem.splitScalar(u8, value, ':');
    while (entries.next()) |entry| {
        const trimmed = if (entry.len > 1) std.mem.trimEnd(u8, entry, "/") else entry;
        if (trimmed.len == 0) continue;
        if (isSystemDir(trimmed, ctx) == want_system) {
            try appendUniqueDir(allocator, dirs, trimmed, false);
        }
    }
}

/// Appends existing user-local and JS toolchain bin directories.
fn appendUserToolchainDirs(allocator: std.mem.Allocator, dirs: *std.ArrayList([:0]u8), ctx: SearchContext) !void {
    for ([_][]const u8{ ".local/bin", "bin" }) |sub| try appendSubdir(allocator, dirs, ctx.home, sub);

    // pnpm (both PNPM_HOME/bin for newer pnpm and PNPM_HOME for legacy layouts).
    if (ctx.pnpm_home) |pnpm_home| {
        try appendSubdir(allocator, dirs, pnpm_home, "bin");
        try appendUniqueDir(allocator, dirs, pnpm_home, true);
    }
    try appendSubdir(allocator, dirs, ctx.data_dir, "pnpm/bin");
    try appendSubdir(allocator, dirs, ctx.data_dir, "pnpm");

    // npm global user prefixes.
    if (ctx.npm_prefix) |npm_prefix| try appendSubdir(allocator, dirs, npm_prefix, "bin");
    for ([_][]const u8{ ".npm-global/bin", ".npm/bin" }) |sub| try appendSubdir(allocator, dirs, ctx.home, sub);
    try appendSubdir(allocator, dirs, ctx.data_dir, "npm/bin");

    // Node version managers and JS runtimes.
    try appendOptionalToolDir(allocator, dirs, ctx.volta_home, "bin", ctx.home, ".volta/bin");
    if (ctx.fnm_dir) |fnm| {
        try appendFnmBins(allocator, dirs, fnm);
    } else {
        for ([_][]const u8{ ctx.data_dir, ctx.home }, [_][]const u8{ "fnm", ".fnm" }) |base, sub| {
            const root = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), sub });
            defer allocator.free(root);
            try appendFnmBins(allocator, dirs, root);
        }
    }

    const nvm_root = ctx.nvm_dir orelse try std.fmt.allocPrint(allocator, "{s}/.nvm", .{std.mem.trimEnd(u8, ctx.home, "/")});
    defer if (ctx.nvm_dir == null) allocator.free(nvm_root);
    try appendNvmBins(allocator, dirs, nvm_root);

    try appendOptionalToolDir(allocator, dirs, ctx.mise_data_dir, "shims", ctx.data_dir, "mise/shims");
    try appendOptionalToolDir(allocator, dirs, ctx.asdf_data_dir, "shims", ctx.home, ".asdf/shims");
    try appendOptionalToolDir(allocator, dirs, ctx.proto_home, "shims", ctx.home, ".proto/shims");
    try appendOptionalToolDir(allocator, dirs, ctx.proto_home, "bin", ctx.home, ".proto/bin");
    try appendOptionalToolDir(allocator, dirs, ctx.n_prefix, "bin", ctx.home, "n/bin");
    try appendSubdir(allocator, dirs, ctx.home, ".yarn/bin");
    try appendSubdir(allocator, dirs, ctx.config_dir, "yarn/global/node_modules/.bin");
    try appendOptionalToolDir(allocator, dirs, ctx.bun_install, "bin", ctx.home, ".bun/bin");
    try appendSubdir(allocator, dirs, ctx.home, ".linuxbrew/bin");
}

/// Collects user paths first (non-system `PATH` entries, optional `priority_dir`,
/// and user toolchains), followed by system `PATH` entries and system fallbacks.
fn collectSearchDirs(
    allocator: std.mem.Allocator,
    ctx: SearchContext,
    priority_dir: ?[]const u8,
) !std.ArrayList([:0]u8) {
    var dirs: std.ArrayList([:0]u8) = .empty;
    errdefer freeDirList(allocator, &dirs);

    try appendPathEnv(allocator, &dirs, ctx, false);
    // Keep the resolved `dsh` directory ahead of fallback toolchains so a version-manager
    // `node` sitting beside `dsh` wins over another manager's version.
    if (priority_dir) |dir| try appendUniqueDir(allocator, &dirs, dir, false);
    try appendUserToolchainDirs(allocator, &dirs, ctx);
    try appendPathEnv(allocator, &dirs, ctx, true);
    for (ctx.system_dirs) |sys_dir| {
        try appendUniqueDir(allocator, &dirs, sys_dir, true);
    }
    return dirs;
}

/// Returns whether `path` points to an executable non-directory file.
fn isExecutableFile(path: [:0]const u8) bool {
    return glib.fileTest(path, .{ .is_executable = true }) != 0 and
        glib.fileTest(path, .{ .is_dir = true }) == 0;
}

/// Returns `{dir}/dsh` when that path is an executable file, else `null`.
fn executableInDir(allocator: std.mem.Allocator, dir: []const u8) !?[:0]u8 {
    const candidate = if (std.mem.eql(u8, dir, "/"))
        try std.fmt.allocPrintSentinel(allocator, "/dsh", .{}, 0)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}/dsh", .{dir}, 0);
    if (isExecutableFile(candidate)) return candidate;
    allocator.free(candidate);
    return null;
}

/// Searches `ctx` directories in fallback priority order and returns the first `dsh`.
fn findFallbackCommand(allocator: std.mem.Allocator, ctx: SearchContext) !?[:0]u8 {
    var dirs = try collectSearchDirs(allocator, ctx, null);
    defer freeDirList(allocator, &dirs);

    for (dirs.items) |dir| {
        if (try executableInDir(allocator, dir)) |found| return found;
    }
    return null;
}

/// Searches strictly across `path_env` entries in exact order without fallbacks.
fn findInPathEnv(allocator: std.mem.Allocator, path_env: ?[]const u8) !?[:0]u8 {
    const raw = path_env orelse return null;
    var entries = std.mem.splitScalar(u8, raw, ':');
    while (entries.next()) |entry| {
        const dir = if (entry.len > 1) std.mem.trimEnd(u8, entry, "/") else entry;
        if (dir.len == 0) continue;
        if (try executableInDir(allocator, dir)) |found| return found;
    }
    return null;
}

/// Returns whether a `/proc/<pid>/comm` or `argv[0]` name identifies a known shell.
fn isShellName(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const base = std.fs.path.basename(trimmed);
    const name = if (std.mem.startsWith(u8, base, "-")) base[1..] else base;
    for (shell_names) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

/// Returns whether a `/proc/<pid>/stat` line reports a controlling TTY (`tty_nr != 0`).
fn statHasTty(stat: []const u8) bool {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    var fields = std.mem.tokenizeAny(u8, stat[close + 1 ..], " ");
    inline for (0..4) |_| _ = fields.next(); // state, ppid, pgrp, session
    const tty_nr = std.fmt.parseInt(i64, fields.next() orelse return false, 10) catch return false;
    return tty_nr != 0;
}

/// Returns whether `/proc/<pid>/fd/0` or `fd/1` points to a terminal device.
fn procFdIsTty(allocator: std.mem.Allocator, pid_text: []const u8) bool {
    for ([_][]const u8{ "0", "1" }) |fd| {
        const link_path = std.fmt.allocPrintSentinel(allocator, "/proc/{s}/fd/{s}", .{ pid_text, fd }, 0) catch continue;
        defer allocator.free(link_path);
        const target = glib.fileReadLink(link_path, null) orelse continue;
        defer glib.free(target);
        const span = std.mem.span(target);
        if (std.mem.startsWith(u8, span, "/dev/pts/") or std.mem.startsWith(u8, span, "/dev/tty")) return true;
    }
    return false;
}

/// Returns whether the current process was started from an interactive shell.
pub fn isInteractiveShellLaunch() bool {
    if (std.c.isatty(std.posix.STDIN_FILENO) != 0 or std.c.isatty(std.posix.STDOUT_FILENO) != 0) return true;

    const allocator = std.heap.page_allocator;
    if (readProcessFile(allocator, "self", "stat") catch null) |self_stat| {
        defer allocator.free(self_stat);
        if (statHasTty(self_stat)) return true;
    }

    const ppid = std.os.linux.getppid();
    if (ppid <= 1) return false;
    const pid_text = std.fmt.allocPrint(allocator, "{d}", .{ppid}) catch return false;
    defer allocator.free(pid_text);

    const comm = (readProcessFile(allocator, pid_text, "comm") catch null) orelse return false;
    defer allocator.free(comm);
    if (!isShellName(comm)) return false;

    if (readProcessFile(allocator, pid_text, "stat") catch null) |parent_stat| {
        defer allocator.free(parent_stat);
        if (statHasTty(parent_stat)) return true;
    }
    return procFdIsTty(allocator, pid_text);
}

/// Persisted `dsh` executable path keys stored in GSettings.
pub const PathKey = enum {
    /// User-configured override (`user-dsh-path`).
    user,
    /// Last path sniffed from an interactive shell (`detected-dsh-path`).
    detected,
};

/// Abstraction over reading/writing `user-dsh-path` and `detected-dsh-path`.
pub const PathStore = struct {
    /// Caller-supplied backing pointer.
    context: ?*anyopaque = null,
    /// Reads `key`, returning an owned slice or null when unavailable.
    read: *const fn (?*anyopaque, std.mem.Allocator, PathKey) ?[:0]u8,
    /// Persists `value` for `key`.
    write: *const fn (?*anyopaque, PathKey, [:0]const u8) void,
};

/// No-op read callback for `empty_store`.
fn emptyRead(_: ?*anyopaque, _: std.mem.Allocator, _: PathKey) ?[:0]u8 {
    return null;
}

/// No-op write callback for `empty_store`.
fn emptyWrite(_: ?*anyopaque, _: PathKey, _: [:0]const u8) void {}

/// Store implementation used when persistence is unavailable or unused.
pub const empty_store: PathStore = .{
    .read = &emptyRead,
    .write = &emptyWrite,
};

/// Expands a leading `~/` against `home` and returns the path if it is an absolute executable file.
fn validateExecutablePath(allocator: std.mem.Allocator, home: []const u8, raw: []const u8) !?[:0]u8 {
    const candidate = if (std.mem.startsWith(u8, raw, "~/"))
        try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, home, "/"), raw[2..] }, 0)
    else
        try allocator.dupeSentinel(u8, raw, 0);
    if (std.fs.path.isAbsolute(candidate) and isExecutableFile(candidate)) return candidate;
    allocator.free(candidate);
    return null;
}

/// Validates a stored `PathKey` value, clearing it in `store` when empty-whitespace or invalid.
fn readValidStoredPath(
    allocator: std.mem.Allocator,
    home: []const u8,
    store: PathStore,
    key: PathKey,
) !?[:0]u8 {
    const raw = store.read(store.context, allocator, key) orelse return null;
    defer allocator.free(raw);
    if (raw.len == 0) return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 0) {
        if (try validateExecutablePath(allocator, home, trimmed)) |valid| return valid;
    }
    store.write(store.context, key, "");
    return null;
}

/// Resolves the host `dsh` executable according to `user-dsh-path`, interactive shell
/// sniffing (`detected-dsh-path`), and desktop fallback directory scanning.
fn resolveCommandWithDeps(
    allocator: std.mem.Allocator,
    ctx: SearchContext,
    interactive: bool,
    store: PathStore,
) !?[:0]u8 {
    if (try readValidStoredPath(allocator, ctx.home, store, .user)) |user_exe| {
        return user_exe;
    }
    if (interactive) {
        const found = try findInPathEnv(allocator, ctx.path_env);
        if (found) |exe| {
            store.write(store.context, .detected, exe);
            return exe;
        }
        store.write(store.context, .detected, "");
        return null;
    }
    if (try readValidStoredPath(allocator, ctx.home, store, .detected)) |detected_exe| {
        return detected_exe;
    }
    return try findFallbackCommand(allocator, ctx);
}

/// Locates the host `dsh` executable using `store` overrides and shell detection.
pub fn findCommand(allocator: std.mem.Allocator, store: PathStore) !?[:0]u8 {
    return resolveCommandWithDeps(
        allocator,
        currentSearchContext(),
        isInteractiveShellLaunch(),
        store,
    );
}

/// Joins `ctx` search directories (plus an optional `priority_dir`) into a `PATH` string.
fn buildSearchPath(allocator: std.mem.Allocator, ctx: SearchContext, priority_dir: ?[]const u8) ![:0]u8 {
    var dirs = try collectSearchDirs(allocator, ctx, priority_dir);
    defer freeDirList(allocator, &dirs);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (dirs.items, 0..) |dir, idx| {
        if (idx > 0) try out.append(allocator, ':');
        try out.appendSlice(allocator, dir);
    }
    return try out.toOwnedSliceSentinel(allocator, 0);
}

/// Returns a `PATH` string with `priority_dir` prepended when not already present,
/// or `null` when the existing `path_env` already contains it.
fn prependDirIfMissing(allocator: std.mem.Allocator, path_env: ?[]const u8, priority_dir: ?[]const u8) !?[:0]u8 {
    const raw_dir = priority_dir orelse return null;
    const dir = if (raw_dir.len > 1) std.mem.trimEnd(u8, raw_dir, "/") else raw_dir;
    if (dir.len == 0) return null;
    const current = path_env orelse return try allocator.dupeSentinel(u8, dir, 0);
    var entries = std.mem.splitScalar(u8, current, ':');
    while (entries.next()) |entry| {
        const trimmed = if (entry.len > 1) std.mem.trimEnd(u8, entry, "/") else entry;
        if (std.mem.eql(u8, trimmed, dir)) return null;
    }
    return try std.fmt.allocPrintSentinel(allocator, "{s}:{s}", .{ dir, current }, 0);
}

/// Builds the `PATH` exported to a spawned host `dsh web` child process for a given
/// context and launch mode, returning `null` when inherited `PATH` needs no change.
fn buildSpawnPathWithDeps(
    allocator: std.mem.Allocator,
    ctx: SearchContext,
    interactive: bool,
    exe: ?[:0]const u8,
) !?[:0]u8 {
    const priority_dir: ?[]const u8 = if (exe) |path| std.fs.path.dirname(path) else null;
    if (interactive) {
        return try prependDirIfMissing(allocator, ctx.path_env, priority_dir);
    }
    return try buildSearchPath(allocator, ctx, priority_dir);
}

/// Builds the `PATH` exported to a spawned host `dsh web` child process, or `null`
/// when the inherited `PATH` should be kept as-is.
pub fn buildSpawnPath(allocator: std.mem.Allocator, exe: ?[:0]const u8) !?[:0]u8 {
    return buildSpawnPathWithDeps(allocator, currentSearchContext(), isInteractiveShellLaunch(), exe);
}

/// Owns temporary home/XDG paths for host `dsh` path discovery tests.
const TestPaths = struct {
    /// Absolute path to the temporary test root.
    root: [:0]u8,
    /// Simulated `$HOME` directory.
    home: []u8,
    /// Simulated `$XDG_DATA_HOME` directory.
    data_dir: []u8,
    /// Simulated `$XDG_CONFIG_HOME` directory.
    config_dir: []u8,

    /// Allocates isolated user directories inside `tmp_dir`.
    fn init(tmp_dir: std.Io.Dir) !TestPaths {
        const root = try tmp_dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        errdefer std.testing.allocator.free(root);
        const home = try std.fmt.allocPrint(std.testing.allocator, "{s}/home", .{root});
        errdefer std.testing.allocator.free(home);
        const data_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/.local/share", .{home});
        errdefer std.testing.allocator.free(data_dir);
        const config_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/.config", .{home});
        return .{ .root = root, .home = home, .data_dir = data_dir, .config_dir = config_dir };
    }

    /// Builds a `SearchContext` scoped to this temporary sandbox.
    fn context(self: TestPaths, path_env: []const u8) SearchContext {
        return .{
            .path_env = path_env,
            .home = self.home,
            .data_dir = self.data_dir,
            .config_dir = self.config_dir,
            .system_dirs = &.{},
        };
    }

    /// Frees the allocated directory strings.
    fn deinit(self: TestPaths) void {
        std.testing.allocator.free(self.config_dir);
        std.testing.allocator.free(self.data_dir);
        std.testing.allocator.free(self.home);
        std.testing.allocator.free(self.root);
    }
};

/// Creates an executable placeholder file at `subpath` inside `dir`.
fn writeTestExecutable(dir: std.Io.Dir, io: std.Io, subpath: []const u8) !void {
    if (std.fs.path.dirname(subpath)) |parent| {
        try dir.createDirPath(io, parent);
    }
    try dir.writeFile(io, .{
        .sub_path = subpath,
        .data = "#!/bin/sh\n",
        .flags = .{ .permissions = .executable_file },
    });
}

/// In-memory `PathStore` fake for testing `resolveCommandWithDeps`.
const MemoryPathStore = struct {
    /// Stored `user-dsh-path` value.
    user: ?[:0]u8 = null,
    /// Stored `detected-dsh-path` value.
    detected: ?[:0]u8 = null,
    /// Number of write calls made for `.user`.
    user_writes: usize = 0,
    /// Number of write calls made for `.detected`.
    detected_writes: usize = 0,
    /// Allocator owning stored slices.
    allocator: std.mem.Allocator,

    /// Frees stored strings.
    fn deinit(self: *MemoryPathStore) void {
        if (self.user) |v| self.allocator.free(v);
        if (self.detected) |v| self.allocator.free(v);
    }

    /// Reads the current value for `key`.
    fn readFn(ctx: ?*anyopaque, allocator: std.mem.Allocator, key: PathKey) ?[:0]u8 {
        const self: *MemoryPathStore = @ptrCast(@alignCast(ctx.?));
        const src = switch (key) {
            .user => self.user,
            .detected => self.detected,
        } orelse return null;
        return allocator.dupeSentinel(u8, src, 0) catch null;
    }

    /// Updates `key` and counts writes when value changes.
    fn writeFn(ctx: ?*anyopaque, key: PathKey, value: [:0]const u8) void {
        const self: *MemoryPathStore = @ptrCast(@alignCast(ctx.?));
        const slot = switch (key) {
            .user => &self.user,
            .detected => &self.detected,
        };
        if (slot.*) |prev| {
            if (std.mem.eql(u8, prev, value)) return;
            self.allocator.free(prev);
        } else if (value.len == 0) {
            return;
        }
        slot.* = self.allocator.dupeSentinel(u8, value, 0) catch null;
        switch (key) {
            .user => self.user_writes += 1,
            .detected => self.detected_writes += 1,
        }
    }

    /// Returns a `PathStore` interface bound to this fake.
    fn interface(self: *MemoryPathStore) PathStore {
        return .{ .context = self, .read = &readFn, .write = &writeFn };
    }
};

test "findFallbackCommand locates pnpm and nvm installs outside PATH" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    try tmp.dir.createDirPath(io, "empty-path");
    const empty_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/empty-path", .{paths.root});
    defer std.testing.allocator.free(empty_path);
    const ctx = paths.context(empty_path);

    // Non-executable files and directories named `dsh` must be ignored.
    try tmp.dir.createDirPath(io, "home/.local/bin/dsh");
    try std.testing.expectEqual(@as(?[:0]u8, null), try findFallbackCommand(std.testing.allocator, ctx));

    // Finds pnpm global dsh when PATH lacks it.
    try writeTestExecutable(tmp.dir, io, "home/.local/share/pnpm/bin/dsh");
    const found_pnpm = (try findFallbackCommand(std.testing.allocator, ctx)).?;
    defer std.testing.allocator.free(found_pnpm);
    try std.testing.expect(std.mem.endsWith(u8, found_pnpm, "/home/.local/share/pnpm/bin/dsh"));

    // Explicit PATH entry still takes priority over fallback directories.
    try writeTestExecutable(tmp.dir, io, "empty-path/dsh");
    const found_path = (try findFallbackCommand(std.testing.allocator, ctx)).?;
    defer std.testing.allocator.free(found_path);
    try std.testing.expect(std.mem.endsWith(u8, found_path, "/empty-path/dsh"));
}

test "findFallbackCommand orders nvm versions newest-first and respects buildSearchPath" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    try writeTestExecutable(tmp.dir, io, "home/.nvm/versions/node/v9.0.0/bin/dsh");
    try writeTestExecutable(tmp.dir, io, "home/.nvm/versions/node/v26.13.1/bin/dsh");
    try tmp.dir.createDirPath(io, "home/.local/share/pnpm/bin");

    const ctx = paths.context("/nonexistent-first");
    const found_nvm = (try findFallbackCommand(std.testing.allocator, ctx)).?;
    defer std.testing.allocator.free(found_nvm);
    try std.testing.expect(std.mem.endsWith(u8, found_nvm, "/home/.nvm/versions/node/v26.13.1/bin/dsh"));

    const priority_dir = try std.fmt.allocPrint(std.testing.allocator, "{s}/.local/share/pnpm/bin", .{paths.home});
    defer std.testing.allocator.free(priority_dir);
    const search_path = try buildSearchPath(std.testing.allocator, ctx, priority_dir);
    defer std.testing.allocator.free(search_path);

    try std.testing.expect(std.mem.startsWith(u8, search_path, "/nonexistent-first:"));
    const pnpm_idx = std.mem.indexOf(u8, search_path, priority_dir).?;
    const nvm_idx = std.mem.indexOf(u8, search_path, "v26.13.1/bin").?;
    try std.testing.expect(pnpm_idx < nvm_idx);
}

test "user-installed dsh takes priority over system PATH dsh in fallback scan" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    try writeTestExecutable(tmp.dir, io, "sys-bin/dsh");
    const sys_bin = try std.fmt.allocPrint(std.testing.allocator, "{s}/sys-bin", .{paths.root});
    defer std.testing.allocator.free(sys_bin);

    const sys_dirs = [_][]const u8{sys_bin};
    var ctx = paths.context(sys_bin);
    ctx.system_dirs = &sys_dirs;

    const found_sys = (try findFallbackCommand(std.testing.allocator, ctx)).?;
    defer std.testing.allocator.free(found_sys);
    try std.testing.expect(std.mem.endsWith(u8, found_sys, "/sys-bin/dsh"));

    try writeTestExecutable(tmp.dir, io, "home/.npm-global/bin/dsh");
    const found_user = (try findFallbackCommand(std.testing.allocator, ctx)).?;
    defer std.testing.allocator.free(found_user);
    try std.testing.expect(std.mem.endsWith(u8, found_user, "/home/.npm-global/bin/dsh"));

    const search_path = try buildSearchPath(std.testing.allocator, ctx, null);
    defer std.testing.allocator.free(search_path);
    const user_idx = std.mem.indexOf(u8, search_path, "/home/.npm-global/bin").?;
    const sys_idx = std.mem.indexOf(u8, search_path, sys_bin).?;
    try std.testing.expect(user_idx < sys_idx);
}

test "isShellName and statHasTty identify interactive shells" {
    try std.testing.expect(isShellName("zsh"));
    try std.testing.expect(isShellName("-bash"));
    try std.testing.expect(isShellName("/usr/bin/fish"));
    try std.testing.expect(!isShellName("gnome-shell"));
    try std.testing.expect(!isShellName("systemd"));

    try std.testing.expect(statHasTty("36 (zsh) S 35 35 35 34819 35 4194304"));
    try std.testing.expect(!statHasTty("102 (gnome-shell) S 1 100 100 0 -1 4194304"));
}

test "resolveCommandWithDeps honours user-dsh-path and clears invalid override" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    try writeTestExecutable(tmp.dir, io, "home/custom/dsh");
    try writeTestExecutable(tmp.dir, io, "shell-bin/dsh");
    const shell_bin = try std.fmt.allocPrint(std.testing.allocator, "{s}/shell-bin", .{paths.root});
    defer std.testing.allocator.free(shell_bin);
    const ctx = paths.context(shell_bin);

    // Valid user-dsh-path (with ~/ expansion) bypasses interactive shell sniffing.
    var fake = MemoryPathStore{
        .allocator = std.testing.allocator,
        .user = try std.testing.allocator.dupeSentinel(u8, "~/custom/dsh", 0),
    };
    defer fake.deinit();

    const chosen = (try resolveCommandWithDeps(std.testing.allocator, ctx, true, fake.interface())).?;
    defer std.testing.allocator.free(chosen);
    try std.testing.expect(std.mem.endsWith(u8, chosen, "/home/custom/dsh"));
    try std.testing.expectEqual(@as(usize, 0), fake.detected_writes);

    // Relative or bare filenames (without /) must be rejected and cleared.
    std.testing.allocator.free(fake.user.?);
    fake.user = try std.testing.allocator.dupeSentinel(u8, "dsh", 0);
    const after_rel = (try resolveCommandWithDeps(std.testing.allocator, ctx, true, fake.interface())).?;
    defer std.testing.allocator.free(after_rel);
    try std.testing.expect(std.mem.endsWith(u8, after_rel, "/shell-bin/dsh"));
    try std.testing.expectEqualStrings("", fake.user.?);

    // Invalid user-dsh-path gets cleared to "" and falls through to formal flow.
    std.testing.allocator.free(fake.user.?);
    fake.user = try std.testing.allocator.dupeSentinel(u8, "~/missing/dsh", 0);
    const after_clear = (try resolveCommandWithDeps(std.testing.allocator, ctx, true, fake.interface())).?;
    defer std.testing.allocator.free(after_clear);
    try std.testing.expect(std.mem.endsWith(u8, after_clear, "/shell-bin/dsh"));
    try std.testing.expectEqualStrings("", fake.user.?);
    try std.testing.expectEqualStrings(after_clear, fake.detected.?);
}

test "buildSpawnPathWithDeps preserves shell PATH unless priority_dir is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    try tmp.dir.createDirPath(io, "home/.local/share/pnpm/bin");
    const pnpm_bin = try std.fmt.allocPrint(std.testing.allocator, "{s}/home/.local/share/pnpm/bin", .{paths.root});
    defer std.testing.allocator.free(pnpm_bin);
    const custom_exe = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/home/custom/dsh", .{paths.root}, 0);
    defer std.testing.allocator.free(custom_exe);
    const pnpm_exe = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/dsh", .{pnpm_bin}, 0);
    defer std.testing.allocator.free(pnpm_exe);

    // Interactive shell whose PATH already contains exe's dir leaves PATH unchanged.
    try std.testing.expectEqual(
        @as(?[:0]u8, null),
        try buildSpawnPathWithDeps(std.testing.allocator, paths.context(pnpm_bin), true, pnpm_exe),
    );

    // Interactive shell with custom user-dsh-path outside PATH prepends its directory.
    const with_custom = (try buildSpawnPathWithDeps(std.testing.allocator, paths.context(pnpm_bin), true, custom_exe)).?;
    defer std.testing.allocator.free(with_custom);
    const expected_prefix = try std.fmt.allocPrint(std.testing.allocator, "{s}/home/custom:{s}", .{ paths.root, pnpm_bin });
    defer std.testing.allocator.free(expected_prefix);
    try std.testing.expectEqualStrings(expected_prefix, with_custom);

    // Desktop (non-interactive) launch augments PATH with priority_dir and user toolchains.
    const desktop_path = (try buildSpawnPathWithDeps(std.testing.allocator, paths.context("/usr/bin"), false, custom_exe)).?;
    defer std.testing.allocator.free(desktop_path);
    const custom_idx = std.mem.indexOf(u8, desktop_path, "/home/custom").?;
    const pnpm_idx = std.mem.indexOf(u8, desktop_path, pnpm_bin).?;
    const sys_idx = std.mem.indexOf(u8, desktop_path, "/usr/bin").?;
    try std.testing.expect(custom_idx < pnpm_idx and pnpm_idx < sys_idx);
}

test "resolveCommandWithDeps follows interactive shell PATH strictly and caches for desktop launches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const paths = try TestPaths.init(tmp.dir);
    defer paths.deinit();

    // User has pnpm installed on disk, but it is NOT in shell PATH initially.
    try writeTestExecutable(tmp.dir, io, "home/.local/share/pnpm/bin/dsh");
    try tmp.dir.createDirPath(io, "empty-path");
    const empty_path = try std.fmt.allocPrint(std.testing.allocator, "{s}/empty-path", .{paths.root});
    defer std.testing.allocator.free(empty_path);

    var fake = MemoryPathStore{
        .allocator = std.testing.allocator,
        .detected = try std.testing.allocator.dupeSentinel(u8, "/stale/dsh", 0),
    };
    defer fake.deinit();

    // Interactive shell with no dsh in PATH must return null (no fallback) and clear stale detected path.
    const miss = try resolveCommandWithDeps(std.testing.allocator, paths.context(empty_path), true, fake.interface());
    try std.testing.expectEqual(@as(?[:0]u8, null), miss);
    try std.testing.expectEqualStrings("", fake.detected.?);

    // Non-interactive launch with empty detected-dsh-path falls back without writing GSettings.
    const fallback = (try resolveCommandWithDeps(std.testing.allocator, paths.context(empty_path), false, fake.interface())).?;
    defer std.testing.allocator.free(fallback);
    try std.testing.expect(std.mem.endsWith(u8, fallback, "/home/.local/share/pnpm/bin/dsh"));
    try std.testing.expectEqualStrings("", fake.detected.?);

    // Interactive shell that finds dsh in PATH records it, then desktop launch reuses it.
    try writeTestExecutable(tmp.dir, io, "home/.nvm/versions/node/v26.13.1/bin/dsh");
    const nvm_bin = try std.fmt.allocPrint(std.testing.allocator, "{s}/home/.nvm/versions/node/v26.13.1/bin", .{paths.root});
    defer std.testing.allocator.free(nvm_bin);

    const from_shell = (try resolveCommandWithDeps(std.testing.allocator, paths.context(nvm_bin), true, fake.interface())).?;
    defer std.testing.allocator.free(from_shell);
    try std.testing.expect(std.mem.endsWith(u8, from_shell, "/v26.13.1/bin/dsh"));
    try std.testing.expectEqualStrings(from_shell, fake.detected.?);

    const writes_before = fake.detected_writes;
    const from_desktop = (try resolveCommandWithDeps(std.testing.allocator, paths.context(empty_path), false, fake.interface())).?;
    defer std.testing.allocator.free(from_desktop);
    try std.testing.expectEqualStrings(from_shell, from_desktop);
    try std.testing.expectEqual(writes_before, fake.detected_writes);
}
