//! Detection and control of a `dsh web` instance that uses the default data
//! directory. The process is found through `/proc`, so an instance started in
//! another terminal is picked up without a registry file.
const std = @import("std");
const build_options = @import("build_options");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const dsh_path = @import("dsh_path.zig");

/// Whether the Flatpak sandbox hides the host `dsh` command and `~/.dsh`.
pub const flatpak = build_options.flatpak;

/// Returns whether the machine is ready to run `dsh web` with the default directory.
pub const Prereq = enum {
    /// Both the `dsh` executable and `~/.dsh` directory exist.
    ready,
    /// `dsh` executable is not on `PATH`.
    missing_command,
    /// `~/.dsh` directory does not exist yet.
    missing_home,

    /// Checks for the `dsh` command and the `~/.dsh` data directory.
    pub fn check(store: dsh_path.PathStore) Prereq {
        // The image runs its own `node` against the host data directory, so
        // inside the sandbox only the directory has to be reachable.
        if (!flatpak) {
            const command = (dsh_path.findCommand(std.heap.page_allocator, store) catch null) orelse return .missing_command;
            std.heap.page_allocator.free(command);
        }
        const home = defaultHomePath();
        defer freePath(home);
        return if (glib.fileTest(home, .{ .is_dir = true }) != 0) .ready else .missing_home;
    }
};

/// Whether the default `dsh web` of this computer can be reached from here.
/// Inside the sandbox this needs the manifest's `~/.dsh` grant and a directory
/// the user has already created by running dsh here.
pub fn hostAvailable() bool {
    return Prereq.check(dsh_path.empty_store) == .ready;
}

/// Returns `~/.dsh`, allocated with the page allocator.
pub fn defaultHomePath() [:0]u8 {
    const home = std.mem.span(glib.getHomeDir());
    return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/.dsh", .{home}, 0) catch
        std.fmt.allocPrintSentinel(std.heap.page_allocator, "/.dsh", .{}, 0) catch unreachable;
}

/// Frees a path from `defaultHomePath`.
pub fn freePath(path: [:0]u8) void {
    std.heap.page_allocator.free(path[0 .. path.len + 1]);
}

/// Returns the path of the default credentials file.
pub fn credentialsPath(allocator: std.mem.Allocator) ![:0]u8 {
    const home = defaultHomePath();
    defer freePath(home);
    return std.fmt.allocPrintSentinel(allocator, "{s}/.credentials.yaml", .{home}, 0);
}

/// A running `dsh web` instance that serves the default data directory.
pub const Instance = struct {
    /// OS process ID of the running `dsh web` process.
    pid: i32,
    /// Loopback URL of the instance, without a launch token.
    url: [:0]u8,
    /// TCP port the instance is listening on.
    port: u16,
    /// Process start time, used to pick the newest instance.
    started: u64,

    /// Frees the URL.
    pub fn deinit(self: Instance, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
    }
};

/// A `dsh web` process started by this application.
pub const Spawned = struct {
    /// OS process ID of the spawned `dsh web` process.
    pid: i32,
    /// Path to the redirected log file for the spawned process.
    log_path: [:0]u8,

    /// Frees the log path.
    pub fn deinit(self: Spawned, allocator: std.mem.Allocator) void {
        allocator.free(self.log_path);
    }
};

/// How to start `dsh web` from this build.
pub const Launch = struct {
    /// What runs `dsh`.
    command: Command,
    /// Port to bind, picked from 13080 upward to avoid colliding with 3080.
    port: u16,

    /// The executable that carries the `dsh` command.
    pub const Command = union(enum) {
        /// Resolved host `dsh` executable path.
        executable: [:0]const u8,
        /// The runtime that ships in the image: `node` runs the dsh script.
        runtime: struct {
            /// `node` executable.
            node: [:0]const u8,
            /// `@deepseek-ai/dsh` entry script.
            script: [:0]const u8,
        },
    };

    /// Frees the paths of a resolved or runtime command.
    pub fn deinit(self: Launch, allocator: std.mem.Allocator) void {
        switch (self.command) {
            .executable => |exe| allocator.free(exe),
            .runtime => |runtime| {
                allocator.free(runtime.node);
                allocator.free(runtime.script);
            },
        }
    }
};

/// Resolves the host `dsh` launch command for non-Flatpak builds on `port`.
pub fn hostLaunch(allocator: std.mem.Allocator, store: dsh_path.PathStore, port: u16) !Launch {
    const exe = (try dsh_path.findCommand(allocator, store)) orelse return error.MissingCommand;
    return .{ .command = .{ .executable = exe }, .port = port };
}

/// Returns a `socket:[inode]` file descriptor target as an inode number.
fn parseSocketInode(link: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, link, "socket:[") or link.len < 10 or link[link.len - 1] != ']') return null;
    return std.fmt.parseInt(u64, link["socket:[".len .. link.len - 1], 10) catch null;
}

/// Returns the local address of a listening socket from a `/proc/.../net/tcp` table.
fn listenLocal(table: []const u8, inode: u64) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, table, '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue; // slot number
        const local = fields.next() orelse continue;
        _ = fields.next() orelse continue; // remote address
        if (!std.mem.eql(u8, fields.next() orelse continue, "0A")) continue; // TCP_LISTEN
        inline for (0..5) |_| _ = fields.next(); // tx, timers, retransmits, uid, timeout
        const candidate = fields.next() orelse continue;
        if ((std.fmt.parseInt(u64, candidate, 10) catch 0) == inode) return local;
    }
    return null;
}

/// Returns the port of a `hexaddr:hexport` local address column.
fn portFromLocal(local: []const u8) ?u16 {
    const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse return null;
    const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return null;
    return if (port == 0) null else port;
}

/// Returns the connectable host of a `hexaddr:hexport` column. Wildcard
/// listeners and unparsable columns fall back to loopback.
fn hostFromLocal(allocator: std.mem.Allocator, local: []const u8) ![:0]u8 {
    const colon = std.mem.lastIndexOfScalar(u8, local, ':');
    const hex = if (colon) |index| local[0..index] else local;
    const raw = if (hex.len == 8) std.fmt.parseInt(u32, hex, 16) catch 0 else 0;
    if (raw == 0) return std.fmt.allocPrintSentinel(allocator, "127.0.0.1", .{}, 0);
    return std.fmt.allocPrintSentinel(
        allocator,
        "{d}.{d}.{d}.{d}",
        .{ raw & 0xff, (raw >> 8) & 0xff, (raw >> 16) & 0xff, (raw >> 24) & 0xff },
        0,
    );
}

/// Returns whether a `/proc/<pid>/cmdline` belongs to a `dsh web` server.
fn isDshWeb(cmdline: []const u8) bool {
    var web = false;
    var dsh = false;
    var args = std.mem.splitScalar(u8, cmdline, 0);
    while (args.next()) |arg| {
        if (arg.len == 0) continue;
        if (std.mem.eql(u8, arg, "plugin") or std.mem.eql(u8, arg, "--help")) return false;
        if (std.mem.startsWith(u8, arg, "--dump-")) return false;
        if (std.mem.eql(u8, arg, "web") or std.mem.eql(u8, arg, "--profile=web")) web = true;
        if (std.mem.endsWith(u8, arg, "@deepseek-ai/dsh/lib/bin.js")) dsh = true;
        if (std.mem.eql(u8, std.fs.path.basename(arg), "dsh")) dsh = true;
    }
    return web and dsh;
}

/// Returns the `DSH_HOME` value from a `/proc/<pid>/environ` block.
fn dshHomeFrom(environ: []const u8) ?[]const u8 {
    var entries = std.mem.splitScalar(u8, environ, 0);
    while (entries.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, "DSH_HOME=")) continue;
        const value = entry["DSH_HOME=".len..];
        return if (value.len == 0) null else value;
    }
    return null;
}

/// Returns whether a `DSH_HOME` value resolves to the default data directory.
fn usesDefaultHome(home: ?[]const u8, default_home: []const u8) bool {
    const value = home orelse return true;
    return std.mem.eql(u8, std.mem.trimEnd(u8, value, "/"), std.mem.trimEnd(u8, default_home, "/"));
}

/// Returns whether a candidate outranks the current best instance.
fn preferred(port: u16, started: u64, best: ?Instance) bool {
    const current = best orelse return true;
    if (port == default_port or current.port == default_port) return port == default_port and current.port != default_port;
    return started > current.started;
}

/// Port that `dsh web` uses when the user does not pass `--port`.
const default_port = 3080;

test "parseSocketInode reads only socket links" {
    try std.testing.expectEqual(@as(?u64, 264104892), parseSocketInode("socket:[264104892]"));
    try std.testing.expectEqual(@as(?u64, null), parseSocketInode("/dev/null"));
    try std.testing.expectEqual(@as(?u64, null), parseSocketInode("socket:[abc]"));
}

test "listenLocal matches the listening socket by inode" {
    const table =
        \\  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
        \\   0: 0100007F:97EF 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 240955087 1
        \\  20: 0100007F:332B 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 264104892 1
        \\  21: 0100007F:0C08 00000000:0000 01 00000000:00000000 00:00000000 00000000  1000        0 111111111 1
        \\
    ;
    try std.testing.expectEqualStrings("0100007F:332B", listenLocal(table, 264104892).?);
    try std.testing.expectEqual(@as(?[]const u8, null), listenLocal(table, 111111111));
}

test "portFromLocal and hostFromLocal decode the columns" {
    try std.testing.expectEqual(@as(?u16, 13099), portFromLocal("0100007F:332B"));
    try std.testing.expectEqual(@as(?u16, null), portFromLocal("garbage"));

    const loopback = try hostFromLocal(std.testing.allocator, "0100007F:332B");
    defer std.testing.allocator.free(loopback);
    try std.testing.expectEqualStrings("127.0.0.1", loopback);

    const wildcard = try hostFromLocal(std.testing.allocator, "00000000:0C08");
    defer std.testing.allocator.free(wildcard);
    try std.testing.expectEqualStrings("127.0.0.1", wildcard);

    const other = try hostFromLocal(std.testing.allocator, "0100000A:1F90");
    defer std.testing.allocator.free(other);
    try std.testing.expectEqualStrings("10.0.0.1", other);
}

test "isDshWeb accepts the real command lines" {
    try std.testing.expect(isDshWeb("node\u{0}/usr/bin/dsh\u{0}web\u{0}--no-open\u{0}--port\u{0}13099\u{0}"));
    try std.testing.expect(isDshWeb("node\u{0}/usr/lib/node_modules/@deepseek-ai/dsh/lib/bin.js\u{0}web\u{0}--no-open\u{0}"));
    try std.testing.expect(!isDshWeb("node\u{0}/usr/bin/dsh\u{0}plugin\u{0}--profile\u{0}web\u{0}"));
    try std.testing.expect(!isDshWeb("node\u{0}/usr/bin/dsh\u{0}--dump-config\u{0}web\u{0}"));
    try std.testing.expect(!isDshWeb("node\u{0}/usr/bin/dsh\u{0}web\u{0}--help\u{0}"));
    try std.testing.expect(!isDshWeb("vim\u{0}web\u{0}"));
}

test "dshHomeFrom and usesDefaultHome keep the default directory only" {
    try std.testing.expectEqualStrings("/tmp/other", dshHomeFrom("HOME=/home/me\u{0}DSH_HOME=/tmp/other\u{0}").?);
    try std.testing.expectEqual(@as(?[]const u8, null), dshHomeFrom("HOME=/home/me\u{0}"));
    try std.testing.expect(usesDefaultHome(null, "/home/me/.dsh"));
    try std.testing.expect(usesDefaultHome("/home/me/.dsh/", "/home/me/.dsh"));
    try std.testing.expect(!usesDefaultHome("/tmp/other", "/home/me/.dsh"));
}

test "preferred keeps port 3080 first, then the newest process" {
    const newer = Instance{ .pid = 2, .url = @constCast("http://127.0.0.1:4000/"), .port = 4000, .started = 20 };
    const older = Instance{ .pid = 1, .url = @constCast("http://127.0.0.1:3080/"), .port = 3080, .started = 10 };
    const recent = Instance{ .pid = 3, .url = @constCast("http://127.0.0.1:5000/"), .port = 5000, .started = 30 };

    try std.testing.expect(preferred(3080, 10, newer));
    try std.testing.expect(!preferred(4000, 20, older));
    try std.testing.expect(preferred(5000, 30, newer));
    try std.testing.expect(!preferred(4000, 20, recent));
    try std.testing.expect(preferred(4000, 20, null));
}

/// Reads a process file, returning null when it is unreadable.
fn readProcessFile(allocator: std.mem.Allocator, pid: []const u8, name: []const u8) !?[]u8 {
    return dsh_path.readProcessFile(allocator, pid, name);
}

/// Returns whether `home` matches the user's default `~/.dsh` directory.
pub fn isDefaultHome(home: []const u8) bool {
    const default_home = defaultHomePath();
    defer freePath(default_home);
    return usesDefaultHome(home, default_home);
}

/// Scans `/proc` for a `dsh web` process listening on `port` and returns its
/// `DSH_HOME` (or `~/.dsh` when `DSH_HOME` is unset). Returns `null` under
/// Flatpak or when no matching `dsh web` listener is visible.
pub fn dshHomeForLoopbackPort(allocator: std.mem.Allocator, port: u16) !?[:0]u8 {
    if (flatpak or port == 0) return null;
    const proc = glib.Dir.open("/proc", 0, null) orelse return null;
    defer glib.Dir.close(proc);

    while (true) {
        const pid = nextDshWebPid(allocator, proc) orelse break;
        const matched = try findListeningSocket(allocator, pid, port) orelse continue;
        allocator.free(matched);
        const environ = try readProcessFile(allocator, pid, "environ") orelse continue;
        defer allocator.free(environ);
        if (dshHomeFrom(environ)) |custom_home| {
            return try allocator.dupeSentinel(u8, std.mem.trimEnd(u8, custom_home, "/"), 0);
        }
        const default_home = defaultHomePath();
        defer freePath(default_home);
        return try allocator.dupeSentinel(u8, default_home, 0);
    }
    return null;
}

/// Advances `proc` to the next numeric PID belonging to a `dsh web` process.
fn nextDshWebPid(allocator: std.mem.Allocator, proc: *glib.Dir) ?[]const u8 {
    while (true) {
        const entry = glib.Dir.readName(proc);
        if (@intFromPtr(entry) == 0) return null;
        const pid = std.mem.span(entry);
        if (std.fmt.parseInt(i32, pid, 10) catch null == null) continue;
        const cmdline = (readProcessFile(allocator, pid, "cmdline") catch return null) orelse continue;
        defer allocator.free(cmdline);
        if (isDshWeb(cmdline)) return pid;
    }
}

/// Returns the loopback URL of the first listening socket owned by a process.
fn listenUrl(allocator: std.mem.Allocator, pid: []const u8) !?[:0]u8 {
    return findListeningSocket(allocator, pid, null);
}

/// Returns the loopback URL of a listening socket owned by `pid`, optionally
/// matching `target_port`.
fn findListeningSocket(allocator: std.mem.Allocator, pid: []const u8, target_port: ?u16) !?[:0]u8 {
    const directory = try std.fmt.allocPrintSentinel(allocator, "/proc/{s}/fd", .{pid}, 0);
    defer allocator.free(directory);
    const dir = glib.Dir.open(directory, 0, null) orelse return null;
    defer glib.Dir.close(dir);

    var tables: [2]?[]u8 = .{ null, null };
    defer for (tables) |table| {
        if (table) |text| allocator.free(text);
    };

    while (true) {
        const entry = glib.Dir.readName(dir);
        if (@intFromPtr(entry) == 0) break;
        const link_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, std.mem.span(entry) }, 0);
        defer allocator.free(link_path);
        const target = glib.fileReadLink(link_path, null) orelse continue;
        defer glib.free(target);
        const inode = parseSocketInode(std.mem.span(target)) orelse continue;
        if (try matchSocketInTables(allocator, pid, inode, &tables, target_port)) |url| return url;
    }
    return null;
}

/// Checks `net/tcp` and `net/tcp6` of `pid` for a listening `inode` matching `target_port`.
fn matchSocketInTables(
    allocator: std.mem.Allocator,
    pid: []const u8,
    inode: u64,
    tables: *[2]?[]u8,
    target_port: ?u16,
) !?[:0]u8 {
    for ([_][]const u8{ "net/tcp", "net/tcp6" }, 0..) |name, index| {
        if (tables[index] == null) tables[index] = try readProcessFile(allocator, pid, name);
        const table = tables[index] orelse continue;
        const local = listenLocal(table, inode) orelse continue;
        const port = portFromLocal(local) orelse continue;
        if (target_port) |want| {
            if (port != want) continue;
        }
        const host = try hostFromLocal(allocator, local);
        defer allocator.free(host);
        return try std.fmt.allocPrintSentinel(allocator, "http://{s}:{d}/", .{ host, port }, 0);
    }
    return null;
}

/// Returns the process start time from `/proc/<pid>/stat`.
fn startedAt(allocator: std.mem.Allocator, pid: []const u8) !u64 {
    const stat = try readProcessFile(allocator, pid, "stat") orelse return 0;
    defer allocator.free(stat);
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return 0;
    var fields = std.mem.tokenizeAny(u8, stat[close + 1 ..], " ");
    inline for (0..19) |_| _ = fields.next();
    return std.fmt.parseInt(u64, fields.next() orelse return 0, 10) catch 0;
}

/// A server can keep listening after its cwd is removed, but Node tools fail in getcwd().
fn hasDeletedCwd(pid: []const u8) bool {
    const linux = std.os.linux;
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{s}/cwd", .{pid}, 0) catch return false;
    var stat: linux.Statx = undefined;
    if (linux.statx(linux.AT.FDCWD, path, linux.AT.STATX_DONT_SYNC, .{ .NLINK = true }, &stat) != 0) return false;
    return stat.mask.NLINK and stat.nlink == 0;
}

/// Scans `/proc` for a running `dsh web` instance on the default data directory.
pub fn findInstance(allocator: std.mem.Allocator) !?Instance {
    const default_home = defaultHomePath();
    defer freePath(default_home);
    const proc = glib.Dir.open("/proc", 0, null) orelse return null;
    defer glib.Dir.close(proc);

    var best: ?Instance = null;
    errdefer if (best) |instance| instance.deinit(allocator);
    // The binding types the NULL terminator as a valid pointer; /proc is
    // readable but pid entries are numbers, so stop on the first null.
    while (true) {
        const pid = nextDshWebPid(allocator, proc) orelse break;
        const environ = try readProcessFile(allocator, pid, "environ") orelse continue;
        defer allocator.free(environ);
        if (!usesDefaultHome(dshHomeFrom(environ), default_home) or hasDeletedCwd(pid)) continue;
        const url = try listenUrl(allocator, pid) orelse continue;
        const port = portOf(url);
        const started = try startedAt(allocator, pid);
        if (!preferred(port, started, best)) {
            allocator.free(url);
            continue;
        }
        if (best) |previous| previous.deinit(allocator);
        best = .{ .pid = std.fmt.parseInt(i32, pid, 10) catch 0, .url = url, .port = port, .started = started };
    }
    return best;
}

/// Returns the port of a `http://host:port/` URL.
fn portOf(url: []const u8) u16 {
    const trimmed = std.mem.trimEnd(u8, url, "/");
    const colon = std.mem.lastIndexOfScalar(u8, trimmed, ':') orelse return 0;
    return std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch 0;
}

/// Returns the log file that captures a daemon started by this application.
pub fn logPath(allocator: std.mem.Allocator) ![:0]u8 {
    const base = std.mem.span(glib.getUserCacheDir());
    const directory = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw", .{base}, 0);
    defer allocator.free(directory);
    if (glib.mkdirWithParents(directory, 0o700) != 0) return error.DirectoryCreateFailed;
    return std.fmt.allocPrintSentinel(allocator, "{s}/default-dsh.log", .{directory}, 0);
}

/// Finds the `dsh web` URL in a captured log file.
pub fn findUrl(text: []const u8) ?[]const u8 {
    const marker = "dsh web: ";
    const start = std.mem.indexOf(u8, text, marker) orelse return null;
    const rest = text[start + marker.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \r\n") orelse rest.len;
    const url = rest[0..end];
    return if (std.mem.startsWith(u8, url, "http")) url else null;
}

test "findUrl reads the printed line" {
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:13080/?token=abc",
        findUrl("booting\n\tdsh web: http://127.0.0.1:13080/?token=abc\n").?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), findUrl("nothing here\n"));
}

/// Returns the URL of a daemon that has finished booting, or null while it starts.
pub fn readDaemonUrl(allocator: std.mem.Allocator, path: [:0]const u8) !?[:0]u8 {
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
    defer glib.free(contents);
    const url = findUrl(contents[0..length]) orelse return null;
    return try std.fmt.allocPrintSentinel(allocator, "{s}", .{url}, 0);
}

/// Starts `dsh web --no-open` in its own session, logging to `path`.
pub fn spawnDetached(allocator: std.mem.Allocator, path: [:0]const u8, launch: Launch) !Spawned {
    const launcher = gio.SubprocessLauncher.new(.{});
    defer gobject.Object.unref(@ptrCast(@alignCast(launcher)));
    // The server can outlive the worktree that launched the application.
    const home = glib.getHomeDir();
    gio.SubprocessLauncher.setCwd(launcher, home);
    gio.SubprocessLauncher.setenv(launcher, "PWD", home, 1);
    gio.SubprocessLauncher.setStdinFilePath(launcher, "/dev/null");
    // stderr shares stdout's descriptor: two separate ones would each start at
    // offset 0 of the same file and overwrite each other's lines.
    gio.SubprocessLauncher.setFlags(launcher, .{ .stderr_merge = true });
    gio.SubprocessLauncher.setStdoutFilePath(launcher, path);
    gio.SubprocessLauncher.setChildSetup(launcher, @ptrCast(&detachSession), null, null);

    // The URL is read back out of this log, so a line left by an earlier run
    // would be reported as a successful start of a server that never ran.
    if (glib.fileSetContents(path, "", 0, null) == 0) return error.SpawnFailed;
    const port_text = std.fmt.allocPrintSentinel(allocator, "{d}", .{launch.port}, 0) catch return error.OutOfMemory;
    defer allocator.free(port_text);

    if (launch.command != .runtime) {
        const exe: ?[:0]const u8 = switch (launch.command) {
            .executable => |value| value,
            .runtime => null,
        };
        if (dsh_path.buildSpawnPath(allocator, exe) catch null) |path_env| {
            defer allocator.free(path_env);
            gio.SubprocessLauncher.setenv(launcher, "PATH", path_env, 1);
        }
    }

    var argv: [7]?[*:0]const u8 = @splat(null);
    _ = fillArgv(launch, port_text, &argv);

    const process = gio.SubprocessLauncher.spawnv(launcher, @ptrCast(&argv), null) orelse return error.SpawnFailed;
    defer gobject.Object.unref(@ptrCast(@alignCast(process)));
    const identifier = gio.Subprocess.getIdentifier(process) orelse return error.SpawnFailed;
    return .{
        .pid = std.fmt.parseInt(i32, std.mem.span(identifier), 10) catch return error.SpawnFailed,
        .log_path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{path}, 0),
    };
}

/// Fills the `dsh web` argument vector and returns the count before the null.
fn fillArgv(launch: Launch, port: [*:0]const u8, argv: *[7]?[*:0]const u8) usize {
    var index: usize = 0;
    switch (launch.command) {
        .executable => |exe| {
            argv[index] = exe.ptr;
            index += 1;
        },
        .runtime => |runtime| {
            argv[index] = runtime.node;
            argv[index + 1] = runtime.script;
            index += 2;
        },
    }
    argv[index] = "web";
    argv[index + 1] = "--no-open";
    argv[index + 2] = "--port";
    argv[index + 3] = port;
    argv[index + 4] = null;
    return index + 4;
}

test "fillArgv runs the host command or the image runtime" {
    var buffer: [7]?[*:0]const u8 = undefined;
    const resolved = fillArgv(
        .{ .command = .{ .executable = "/home/me/.local/share/pnpm/bin/dsh" }, .port = 13080 },
        "13080",
        &buffer,
    );
    try std.testing.expectEqual(@as(usize, 5), resolved);
    try std.testing.expectEqualStrings("/home/me/.local/share/pnpm/bin/dsh", std.mem.span(buffer[0].?));
    try std.testing.expectEqualStrings("--port", std.mem.span(buffer[3].?));
    try std.testing.expectEqualStrings("13080", std.mem.span(buffer[4].?));

    const runtime = fillArgv(
        .{ .command = .{ .runtime = .{ .node = "/app/node", .script = "/app/bin.js" } }, .port = 13080 },
        "13080",
        &buffer,
    );
    try std.testing.expectEqual(@as(usize, 6), runtime);
    try std.testing.expectEqualStrings("/app/node", std.mem.span(buffer[0].?));
    try std.testing.expectEqualStrings("/app/bin.js", std.mem.span(buffer[1].?));
    try std.testing.expectEqualStrings("--port", std.mem.span(buffer[4].?));
    try std.testing.expectEqualStrings("13080", std.mem.span(buffer[5].?));
}

/// Moves the daemon out of the terminal's session so it survives the client.
fn detachSession(_: ?*anyopaque) callconv(.c) void {
    _ = std.os.linux.setsid();
}

/// Sends `SIGTERM` to a daemon that this application started.
pub fn stop(pid: i32) void {
    std.posix.kill(pid, std.posix.SIG.TERM) catch {};
}

/// Returns whether the daemon is still running. Dropping the `GSubprocess`
/// reaps the child, so an exited process leaves no `/proc` entry behind.
/// shortcut: a reused pid reads as alive, which only costs the full timeout
/// before the `NoDaemonUrl` fallback discovers the real instance.
pub fn isRunning(pid: i32) bool {
    const path = std.fmt.allocPrintSentinel(std.heap.page_allocator, "/proc/{d}/stat", .{pid}, 0) catch return false;
    defer std.heap.page_allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return false;
    defer glib.free(contents);
    const close = std.mem.lastIndexOfScalar(u8, contents[0..length], ')') orelse return false;
    return close + 2 < length and contents[close + 2] != 'Z';
}

test "isRunning reads the process state" {
    try std.testing.expect(isRunning(@intCast(std.os.linux.getpid())));
    try std.testing.expect(!isRunning(-1));
}
