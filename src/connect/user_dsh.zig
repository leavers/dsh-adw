//! Detection and control of a `dsh web` instance that uses the default data
//! directory. The process is found through `/proc`, so an instance started in
//! another terminal is picked up without a registry file.
const std = @import("std");
const IpAddress = std.Io.net.IpAddress;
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

/// Linux renders each 32-bit address word in native byte order, including tcp6.
fn addressFromLocal(local: []const u8, family: IpAddress.Family) ?IpAddress {
    const len: usize = if (family == .ip4) 8 else 32;
    if (local.len != len + 5 or local[len] != ':') return null;
    var bytes: [16]u8 = undefined;
    const address = std.fmt.hexToBytes(&bytes, local[0..len]) catch return null;
    if (@import("builtin").cpu.arch.endian() == .little) {
        for (0..address.len / 4) |i| std.mem.reverse(u8, address[4 * i ..][0..4]);
    }
    var digits: [2]u8 = undefined;
    _ = std.fmt.hexToBytes(&digits, local[len + 1 ..]) catch return null;
    const port = std.mem.readInt(u16, &digits, .big);
    if (port == 0) return null;
    return switch (family) {
        .ip4 => .{ .ip4 = .{ .bytes = bytes[0..4].*, .port = port } },
        .ip6 => .{ .ip6 = .{ .bytes = bytes, .port = port } },
    };
}

/// Only a numeric loopback destination identifies the family used by the client.
fn isLoopback(address: IpAddress) bool {
    return switch (address) {
        .ip4 => |ip| ip.bytes[0] == 127,
        .ip6 => |ip| ip.eql(.loopback(ip.port)),
    };
}

/// Keep the bind address intact until discovery needs a connectable destination.
const Socket = struct {
    /// Original local address from tcp or tcp6.
    address: IpAddress,
    /// Socket identity shared with /proc/<pid>/fd.
    inode: u64,

    /// Does the listener bind all interfaces of its family?
    fn wildcard(self: Socket) bool {
        return switch (self.address) {
            inline else => |ip| ip.eql(.unspecified(ip.port)),
        };
    }

    /// URL endpoint for default discovery, including wildcard binds.
    fn destination(self: Socket) IpAddress {
        if (!self.wildcard()) return self.address;
        return switch (self.address) {
            .ip4 => |ip| .{ .ip4 = .loopback(ip.port) },
            .ip6 => |ip| .{ .ip6 = .loopback(ip.port) },
        };
    }
};

/// A wildcard proves coverage only in its own family. procfs omits IPV6_V6ONLY.
fn matchingSocket(sockets: []const Socket, target: IpAddress) ?Socket {
    var match: ?Socket = null;
    for (sockets) |socket| {
        if (std.meta.activeTag(socket.address) != std.meta.activeTag(target)) continue;
        if (socket.address.getPort() != target.getPort()) continue;
        if (!socket.wildcard() and !socket.address.eql(&target)) continue;
        if (match != null) return null; // Multiple listeners can share an endpoint.
        match = socket;
    }
    return match;
}

/// Collect only TCP listeners reachable through loopback in our network namespace.
fn listeningSockets(allocator: std.mem.Allocator) ![]Socket {
    var sockets: std.ArrayList(Socket) = .empty;
    errdefer sockets.deinit(allocator);
    for ([_]IpAddress.Family{ .ip4, .ip6 }) |family| {
        const name = if (family == .ip4) "net/tcp" else "net/tcp6";
        const table = try readProcessFile(allocator, "self", name) orelse continue;
        defer allocator.free(table);
        try parseListeners(allocator, &sockets, table, family);
    }
    return sockets.toOwnedSlice(allocator);
}

/// Parse the local endpoint and inode from TCP_LISTEN rows.
fn parseListeners(allocator: std.mem.Allocator, sockets: *std.ArrayList(Socket), table: []const u8, family: IpAddress.Family) !void {
    var lines = std.mem.splitScalar(u8, table, '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        _ = fields.next() orelse continue; // slot number
        const local = fields.next() orelse continue;
        _ = fields.next() orelse continue; // remote address
        if (!std.mem.eql(u8, fields.next() orelse continue, "0A")) continue;
        inline for (0..5) |_| _ = fields.next(); // tx, timers, retransmits, uid, timeout
        const inode = std.fmt.parseInt(u64, fields.next() orelse continue, 10) catch continue;
        const socket = Socket{ .address = addressFromLocal(local, family) orelse continue, .inode = inode };
        if (isLoopback(socket.destination())) try sockets.append(allocator, socket);
    }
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

test "same-port listeners are matched by family, address and inode" {
    const tcp =
        \\  sl  local_address rem_address st tx_queue tr retrnsmt uid timeout inode
        \\  0: 0200007F:0C08 00000000:0000 0A 0:0 0:0 0 1000 0 222
        \\  1: 0100007F:0C08 00000000:0000 0A 0:0 0:0 0 1000 0 111
        \\  2: 0100007F:0C08 00000000:0000 01 0:0 0:0 0 1000 0 333
        \\  3: 0100000A:0C08 00000000:0000 0A 0:0 0:0 0 1000 0 444
    ;
    const tcp6 =
        \\  sl  local_address rem_address st tx_queue tr retrnsmt uid timeout inode
        \\  0: 00000000000000000000000001000000:0C08 00000000:0000 0A 0:0 0:0 0 1000 0 666
    ;
    const allocator = std.testing.allocator;
    var sockets: std.ArrayList(Socket) = .empty;
    defer sockets.deinit(allocator);
    try parseListeners(allocator, &sockets, tcp, .ip4);
    try parseListeners(allocator, &sockets, tcp6, .ip6);
    try std.testing.expectEqual(3, sockets.items.len);
    const one = try IpAddress.parseLiteral("127.0.0.1:3080");
    const two = try IpAddress.parseLiteral("127.0.0.2:3080");
    const six = try IpAddress.parseLiteral("[::1]:3080");
    try std.testing.expect(matchingSocket(sockets.items[0..1], one) == null);
    try std.testing.expectEqual(111, matchingSocket(sockets.items, one).?.inode);
    try std.testing.expectEqual(222, matchingSocket(sockets.items, two).?.inode);
    try std.testing.expectEqual(666, matchingSocket(sockets.items, six).?.inode);
    try std.testing.expect(matchingSocket(sockets.items, try IpAddress.parseLiteral("127.0.0.1:3081")) == null);
    try std.testing.expect(matchingSocket(sockets.items, try IpAddress.parseLiteral("127.0.0.3:3080")) == null);
}

test "wildcards discover a same-family loopback URL and ambiguous ownership grants nothing" {
    const v4 = Socket{ .address = addressFromLocal("00000000:0C08", .ip4).?, .inode = 4 };
    const v6 = Socket{ .address = addressFromLocal("00000000000000000000000000000000:0C08", .ip6).?, .inode = 6 };
    const two = try IpAddress.parseLiteral("127.0.0.2:3080");
    const six = try IpAddress.parseLiteral("[::1]:3080");
    try std.testing.expectEqual(4, matchingSocket(&.{ v4, v6 }, two).?.inode);
    try std.testing.expectEqual(6, matchingSocket(&.{ v4, v6 }, six).?.inode);
    try std.testing.expect(matchingSocket(&.{v6}, two) == null);
    try std.testing.expect(matchingSocket(&.{v4}, six) == null);
    const other = Socket{ .address = two, .inode = 2 };
    try std.testing.expect(matchingSocket(&.{ v4, other }, two) == null);
    try std.testing.expect(matchingSocket(&.{ other, .{ .address = two, .inode = 3 } }, two) == null);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("http://127.0.0.1:3080/", try std.fmt.bufPrint(&buffer, "http://{f}/", .{v4.destination()}));
    try std.testing.expectEqualStrings("http://[::1]:3080/", try std.fmt.bufPrint(&buffer, "http://{f}/", .{v6.destination()}));
}

test "addressFromLocal rejects malformed or wrong-family endpoints" {
    try std.testing.expectEqual(13099, addressFromLocal("0100007F:332B", .ip4).?.getPort());
    try std.testing.expect(addressFromLocal("0100007F:332B", .ip6) == null);
    for ([_][]const u8{ "garbage", "ZZ00007F:332B", "0100007F:Z32B", "0100007F:0000" }) |bad| {
        try std.testing.expect(addressFromLocal(bad, .ip4) == null);
    }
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

/// One observable Linux listening socket. Neither a PID nor a port alone identifies it.
pub const Listener = struct {
    /// Process owning the original socket.
    pid: u32 = 0,
    /// Descriptor in that process, never opened by this client.
    fd: u32 = 0,
    /// Kernel socket identity. Zero means process discovery was unavailable.
    inode: u64 = 0,

    /// A single procfs link lookup also detects descriptor reuse by the same PID.
    pub fn replaced(self: Listener) bool {
        if (self.inode == 0) return false;
        var buffer: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buffer, "/proc/{d}/fd/{d}", .{ self.pid, self.fd }, 0) catch unreachable;
        const link = glib.fileReadLink(path, null) orelse return true;
        defer glib.free(link);
        return parseSocketInode(std.mem.span(link)) != self.inode;
    }
};

/// Publish a home and listener together only for a unique local endpoint.
pub fn dshHomeForLoopback(allocator: std.mem.Allocator, target: IpAddress, cancel: *gio.Cancellable, identity: *Listener) !?[:0]u8 {
    if (flatpak or !isLoopback(target) or target.getPort() == 0) return null;
    const sockets = try listeningSockets(allocator);
    defer allocator.free(sockets);
    const socket = matchingSocket(sockets, target) orelse return null;
    const proc = glib.Dir.open("/proc", 0, null) orelse return null;
    defer glib.Dir.close(proc);

    var owner: ?Listener = null;
    while (try nextDshWebPid(allocator, proc, cancel)) |pid| {
        const matched = try findListeningSocket(allocator, pid, &.{socket}, cancel) orelse continue;
        if (owner != null) return null; // Two processes can inherit the same descriptor.
        owner = matched.listener;
    }
    const listener = owner orelse return null;
    if (cancel.isCancelled() != 0) return null;
    var buffer: [10]u8 = undefined;
    const pid = std.fmt.bufPrint(&buffer, "{d}", .{listener.pid}) catch unreachable;
    const environ = try readProcessFile(allocator, pid, "environ") orelse return null;
    defer allocator.free(environ);
    if (listener.replaced()) return null;
    const home = if (dshHomeFrom(environ)) |custom_home|
        try allocator.dupeSentinel(u8, std.mem.trimEnd(u8, custom_home, "/"), 0)
    else blk: {
        const default_home = defaultHomePath();
        defer freePath(default_home);
        break :blk try allocator.dupeSentinel(u8, default_home, 0);
    };
    identity.* = listener;
    return home;
}

/// Advances `proc` to the next numeric PID belonging to a `dsh web` process.
fn nextDshWebPid(allocator: std.mem.Allocator, proc: *glib.Dir, cancel: *gio.Cancellable) !?[]const u8 {
    while (cancel.isCancelled() == 0) {
        const entry = glib.Dir.readName(proc);
        if (@intFromPtr(entry) == 0) return null;
        const pid = std.mem.span(entry);
        if (std.fmt.parseInt(i32, pid, 10) catch null == null) continue;
        const cmdline = try readProcessFile(allocator, pid, "cmdline") orelse continue;
        defer allocator.free(cmdline);
        if (isDshWeb(cmdline)) return pid;
    }
    return null;
}

/// The descriptor is proof of ownership only for the endpoint with this inode.
const Binding = struct {
    /// Owner of the matched descriptor.
    listener: Listener,
    /// Loopback destination for default discovery.
    address: IpAddress,
};

/// Finds a descriptor owned by this process in the supplied listening sockets.
fn findListeningSocket(allocator: std.mem.Allocator, pid: []const u8, sockets: []const Socket, cancel: *gio.Cancellable) !?Binding {
    const directory = try std.fmt.allocPrintSentinel(allocator, "/proc/{s}/fd", .{pid}, 0);
    defer allocator.free(directory);
    const dir = glib.Dir.open(directory, 0, null) orelse return null;
    defer glib.Dir.close(dir);

    while (cancel.isCancelled() == 0) {
        const entry = glib.Dir.readName(dir);
        if (@intFromPtr(entry) == 0) break;
        const link_path = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, std.mem.span(entry) }, 0);
        defer allocator.free(link_path);
        const target = glib.fileReadLink(link_path, null) orelse continue;
        defer glib.free(target);
        const inode = parseSocketInode(std.mem.span(target)) orelse continue;
        for (sockets) |socket| {
            if (socket.inode != inode or inode == 0) continue;
            const address = socket.destination();
            if (matchingSocket(sockets, address) == null) continue;
            return .{ .address = address, .listener = .{
                .pid = std.fmt.parseInt(u32, pid, 10) catch unreachable,
                .fd = std.fmt.parseInt(u32, std.mem.span(entry), 10) catch unreachable,
                .inode = inode,
            } };
        }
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
pub fn findInstance(allocator: std.mem.Allocator, cancel: *gio.Cancellable) !?Instance {
    const default_home = defaultHomePath();
    defer freePath(default_home);
    const proc = glib.Dir.open("/proc", 0, null) orelse return null;
    defer glib.Dir.close(proc);

    const sockets = try listeningSockets(allocator);
    defer allocator.free(sockets);
    var best: ?Instance = null;
    errdefer if (best) |instance| instance.deinit(allocator);
    while (try nextDshWebPid(allocator, proc, cancel)) |pid| {
        const environ = try readProcessFile(allocator, pid, "environ") orelse continue;
        defer allocator.free(environ);
        if (!usesDefaultHome(dshHomeFrom(environ), default_home) or hasDeletedCwd(pid)) continue;
        const matched = try findListeningSocket(allocator, pid, sockets, cancel) orelse continue;
        const port = matched.address.getPort();
        const started = try startedAt(allocator, pid);
        if (!preferred(port, started, best)) continue;
        const url = try std.fmt.allocPrintSentinel(allocator, "http://{f}/", .{matched.address}, 0);
        if (best) |previous| previous.deinit(allocator);
        best = .{ .pid = std.fmt.parseInt(i32, pid, 10) catch 0, .url = url, .port = port, .started = started };
    }
    return best;
}

/// Returns the port of a `http://host:port/` URL.
pub fn portOf(url: []const u8) u16 {
    const trimmed = std.mem.trimEnd(u8, url, "/");
    const colon = std.mem.lastIndexOfScalar(u8, trimmed, ':') orelse return 0;
    return std.fmt.parseInt(u16, trimmed[colon + 1 ..], 10) catch 0;
}

/// Wait for a complete URL even if the pipe splits the token across reads.
pub fn findUrl(text: []const u8) ?[]const u8 {
    const marker = "dsh web: ";
    const start = std.mem.indexOf(u8, text, marker) orelse return null;
    const rest = text[start + marker.len ..];
    const end = std.mem.indexOfAny(u8, rest, " \r\n") orelse return null;
    const url = rest[0..end];
    return if (std.mem.startsWith(u8, url, "http")) url else null;
}

test "a split launch line never yields a partial token" {
    try std.testing.expectEqual(@as(?[]const u8, null), findUrl("dsh web: http://127.0.0.1:13080/?token=a"));
}

test "findUrl reads the printed line" {
    try std.testing.expectEqualStrings(
        "http://127.0.0.1:13080/?token=abc",
        findUrl("booting\n\tdsh web: http://127.0.0.1:13080/?token=abc\n").?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), findUrl("nothing here\n"));
}

/// Flatpak cannot inspect host processes. Reuse the old record location for a port only.
fn recordPath(allocator: std.mem.Allocator) ![:0]u8 {
    const base = std.mem.span(glib.getUserCacheDir());
    const directory = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw", .{base}, 0);
    defer allocator.free(directory);
    if (glib.mkdirWithParents(directory, 0o700) != 0) return error.DirectoryCreateFailed;
    return std.fmt.allocPrintSentinel(allocator, "{s}/default-dsh.log", .{directory}, 0);
}

/// Never send a probe to a host, path or query supplied by a previous launch log.
fn recordedPort(record: []const u8, builtin_port: ?u16) ?u16 {
    const digits = if (findUrl(record)) |uri| blk: {
        const base = "http://127.0.0.1:";
        if (!std.mem.startsWith(u8, uri, base)) return null;
        break :blk std.mem.sliceTo(uri[base.len..], '/');
    } else record;
    if (digits.len != 5) return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    const port = std.fmt.parseInt(u16, digits, 10) catch return null;
    return if (port >= 13080 and port != builtin_port) port else null;
}

/// The caller must verify the listener before treating it as an external attachment.
pub fn previousPort(allocator: std.mem.Allocator, builtin_port: ?u16) ?u16 {
    const path = recordPath(allocator) catch return null;
    defer allocator.free(path);
    var threaded: std.Io.Threaded = .init_single_threaded;
    var buffer: [65536]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(threaded.io(), path, &buffer) catch return null;
    return recordedPort(text, builtin_port);
}

/// Atomically replace any old launch log with the verified loopback port.
pub fn rememberPort(allocator: std.mem.Allocator, port: u16) void {
    const path = recordPath(allocator) catch return;
    defer allocator.free(path);
    var buffer: [5]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{port}) catch return;
    _ = glib.fileSetContents(path, digits.ptr, @intCast(digits.len), null);
}

test "Flatpak recovers only a loopback port from new and legacy launch records" {
    try std.testing.expectEqual(@as(?u16, 13081), recordedPort("13081", null));
    try std.testing.expectEqual(@as(?u16, 13082), recordedPort("dsh web: http://127.0.0.1:13082/?token=unused\n", null));
    for ([_][]const u8{ "3080", "65536", "1_234", "dsh web: http://example.org:13080/\n", "dsh web: http://127.0.0.1:13080@foreign/\n" }) |invalid| {
        try std.testing.expectEqual(@as(?u16, null), recordedPort(invalid, null));
    }
}

test "Flatpak skips a remembered port only when it belongs to the current built-in listener" {
    try std.testing.expectEqual(@as(?u16, null), recordedPort("13080", 13080));
    try std.testing.expectEqual(@as(?u16, null), recordedPort("dsh web: http://127.0.0.1:13080/?token=unused\n", 13080));
    try std.testing.expectEqual(@as(?u16, 13080), recordedPort("13080", 13081));
}

/// Captures the launch token in a private pipe, never in a persistent log.
pub fn spawnDetached(allocator: std.mem.Allocator, launch: Launch, cancel: *gio.Cancellable) !*gio.Subprocess {
    const launcher = gio.SubprocessLauncher.new(.{});
    defer gobject.Object.unref(@ptrCast(@alignCast(launcher)));
    // The server can outlive the worktree that launched the application.
    const home = glib.getHomeDir();
    gio.SubprocessLauncher.setCwd(launcher, home);
    gio.SubprocessLauncher.setenv(launcher, "PWD", home, 1);
    gio.SubprocessLauncher.setStdinFilePath(launcher, "/dev/null");
    gio.SubprocessLauncher.setFlags(launcher, .{ .stdout_pipe = true, .stderr_merge = true });
    gio.SubprocessLauncher.setChildSetup(launcher, @ptrCast(&detachSession), null, null);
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

    if (cancel.isCancelled() != 0) return error.Canceled;
    return gio.SubprocessLauncher.spawnv(launcher, @ptrCast(&argv), null) orelse error.SpawnFailed;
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

/// Releases an unpublished child on its worker thread, including startup failures.
pub fn discard(process: *gio.Subprocess) void {
    gio.Subprocess.forceExit(process);
    _ = gio.Subprocess.wait(process, null, null);
    gobject.Object.unref(@ptrCast(@alignCast(process)));
}
