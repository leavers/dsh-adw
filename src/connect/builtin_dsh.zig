//! Downloads and runs a private Node.js + `dsh` runtime inside the dsh-adw data
//! directory, so the client works without a system-wide install.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const soup = @import("soup_abi");
const user_dsh = @import("user_dsh.zig");

/// Pinned runtime versions. Bump them together with the checksums they name.
const node_version = "v26.13.1";
const dsh_version = "0.2.2-rc.5";
const first_port: u16 = 13080;

/// Marks a runtime whose download and install both finished.
const complete_marker = ".complete";

/// Runtime that the Flatpak image ships, read-only and already installed.
const packaged_runtime = "/app/lib/dsh-adw/runtime";

/// Progress reported while preparing the runtime.
pub const Progress = struct {
    /// Stages in the order they run.
    pub const Stage = enum {
        /// Resolving the runtime manifest or package metadata.
        resolve,
        /// Downloading the runtime archive.
        download,
        /// Extracting the downloaded archive.
        extract,
        /// Installing packages into the private runtime.
        install,
        /// Finalizing installation and writing the completion marker.
        finish,
    };
    /// Current installation stage.
    stage: Stage,
    /// Fraction of the current stage, or null while it cannot be measured.
    fraction: ?f64,
};

/// Callback for progress and log lines; runs on the worker thread.
pub const Reporter = struct {
    /// Caller-owned opaque pointer passed to `report`.
    context: ?*anyopaque,
    /// C-ABI callback invoked with each progress update.
    report: *const fn (?*anyopaque, *const Progress) callconv(.c) void,

    /// Forwards a progress update when a reporter is configured.
    pub fn send(self: Reporter, progress: Progress) void {
        self.report(self.context, &progress);
    }
};

/// Files of an installed runtime.
pub const Runtime = struct {
    /// `node` executable.
    node: [:0]u8,
    /// `@deepseek-ai/dsh` entry script.
    dsh: [:0]u8,
    /// Private `DSH_HOME`, created on first start.
    home: [:0]u8,

    /// Frees the paths.
    pub fn deinit(self: Runtime, allocator: std.mem.Allocator) void {
        allocator.free(self.node);
        allocator.free(self.dsh);
        allocator.free(self.home);
    }
};

/// A private `dsh web` process owned by this application.
pub const Server = struct {
    /// Child `gio.Subprocess` running the managed `dsh web` server.
    process: *gio.Subprocess,
    /// Launch URL including the token, so the WebView can set the cookie.
    url: [:0]u8,

    /// Kills the process and releases the handles.
    pub fn deinit(self: Server, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        gio.Subprocess.forceExit(self.process);
        gobject.Object.unref(@ptrCast(@alignCast(self.process)));
    }
};

/// Returns `<data>/dsh-adw`.
fn dataDir(allocator: std.mem.Allocator) ![:0]u8 {
    const base = std.mem.span(glib.getUserDataDir());
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw", .{base}, 0);
    errdefer allocator.free(path);
    if (glib.mkdirWithParents(path, 0o700) != 0) return error.DirectoryCreateFailed;
    return path;
}

/// Returns the runtime layout: the image copy when there is one, else the one
/// installed in the data directory. The image pins `dsh`, so a data directory
/// copy never shadows it; upgrading means a new release of the application.
pub fn runtime(allocator: std.mem.Allocator) !Runtime {
    const base = try dataDir(allocator);
    defer allocator.free(base);
    const root = if (user_dsh.flatpak) packaged_runtime else try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/runtime",
        .{base},
        0,
    );
    defer if (!user_dsh.flatpak) allocator.free(root);
    return .{
        .node = try std.fmt.allocPrintSentinel(allocator, "{s}/node/bin/node", .{root}, 0),
        .dsh = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js", .{root}, 0),
        .home = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh-home", .{base}, 0),
    };
}

/// Returns whether the runtime has been fully installed before.
pub fn isInstalled(allocator: std.mem.Allocator) bool {
    if (user_dsh.flatpak) return true;
    const runtime_paths = runtime(allocator) catch return false;
    defer runtime_paths.deinit(allocator);
    const base = dataDir(allocator) catch return false;
    defer allocator.free(base);
    const marker = std.fmt.allocPrintSentinel(allocator, "{s}/runtime/{s}", .{ base, complete_marker }, 0) catch
        return false;
    defer allocator.free(marker);
    return glib.fileTest(marker, .{ .exists = true }) != 0 and
        glib.fileTest(runtime_paths.dsh, .{ .is_regular = true }) != 0;
}

/// Downloads Node.js and installs `dsh` into the data directory. Blocking, and
/// safe to repeat after an interrupted run. The image ships both, so it has
/// nothing to install: the release that carries it fixes the `dsh` version.
pub fn install(allocator: std.mem.Allocator, reporter: Reporter) !void {
    if (user_dsh.flatpak) return error.NotInstallable;
    const base = try dataDir(allocator);
    defer allocator.free(base);
    const runtime_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/runtime", .{base}, 0);
    defer allocator.free(runtime_dir);
    const node_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/node", .{runtime_dir}, 0);
    defer allocator.free(node_dir);
    const dsh_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh", .{runtime_dir}, 0);
    defer allocator.free(dsh_dir);
    for ([_][:0]const u8{ runtime_dir, node_dir, dsh_dir }) |path| {
        if (glib.mkdirWithParents(path, 0o700) != 0) return error.DirectoryCreateFailed;
    }

    reporter.send(.{ .stage = .resolve, .fraction = null });
    const archive = try archiveName(allocator);
    defer allocator.free(archive);
    const expected = try fetchChecksum(allocator, archive);
    defer allocator.free(expected);

    reporter.send(.{ .stage = .download, .fraction = null });
    const tarball = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime_dir, archive }, 0);
    defer allocator.free(tarball);
    try download(allocator, archive, tarball, expected);

    reporter.send(.{ .stage = .extract, .fraction = null });
    try run(allocator, &.{ "tar", "-xJf", tarball, "--strip-components=1", "-C", node_dir });
    _ = glib.unlink(tarball);

    reporter.send(.{ .stage = .install, .fraction = null });
    try runNpm(allocator, node_dir, dsh_dir);

    reporter.send(.{ .stage = .finish, .fraction = null });
    const marker = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime_dir, complete_marker }, 0);
    defer allocator.free(marker);
    if (glib.fileSetContents(marker, dsh_version.ptr, dsh_version.len, null) == 0) {
        return error.WriteFailed;
    }
}

/// Returns the Node.js archive name for the host architecture.
fn archiveName(allocator: std.mem.Allocator) ![:0]u8 {
    const arch: []const u8 = switch (@import("builtin").cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => return error.UnsupportedArchitecture,
    };
    return std.fmt.allocPrintSentinel(allocator, "node-{s}-linux-{s}.tar.xz", .{ node_version, arch }, 0);
}

/// Reads the expected SHA-256 of `archive` from the Node.js checksum list.
fn fetchChecksum(allocator: std.mem.Allocator, archive: []const u8) ![:0]u8 {
    const url = try std.fmt.allocPrintSentinel(allocator, "https://nodejs.org/dist/{s}/SHASUMS256.txt", .{node_version}, 0);
    defer allocator.free(url);
    const body = try fetch(allocator, url);
    defer allocator.free(body);
    const digest = findChecksum(body, archive) orelse return error.ChecksumMissing;
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{digest}, 0);
}

/// Returns the digest that a checksum list associates with a file name.
fn findChecksum(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[space + 1 ..], " "), name)) continue;
        const digest = std.mem.trim(u8, line[0..space], " ");
        return if (digest.len == 64) digest else null;
    }
    return null;
}

test "findChecksum matches the exact file name" {
    const list =
        \\89e1853138db51e8b82d3e98ba9c0d3f2956a28e5e55ea1b7e12d25aae92d5dd  node-v26.13.1-linux-arm64.tar.xz
        \\5c063e46bab0fbc1c17cc445d7ff129cbdcd0471be6ed83b6ab864f8143bc864  node-v26.13.1-linux-x64.tar.xz
        \\
    ;
    try std.testing.expectEqualStrings(
        "5c063e46bab0fbc1c17cc445d7ff129cbdcd0471be6ed83b6ab864f8143bc864",
        findChecksum(list, "node-v26.13.1-linux-x64.tar.xz").?,
    );
    try std.testing.expectEqual(@as(?[]const u8, null), findChecksum(list, "node-v26.13.1-linux-riscv64.tar.xz"));
}

/// Fetches a URL body into memory.
fn fetch(allocator: std.mem.Allocator, url: [:0]const u8) ![]u8 {
    const session = soup.soup_session_new();
    defer soup.g_object_unref(@ptrCast(session));
    soup.soup_session_set_timeout(session, 60);
    const message = soup.soup_message_new("GET", url) orelse return error.RequestFailed;
    defer soup.g_object_unref(@ptrCast(message));
    const bytes = soup.soup_session_send_and_read(session, message, null, null) orelse
        return error.NetworkFailed;
    defer soup.g_bytes_unref(bytes);
    if (soup.soup_message_get_status(message) != 200) return error.NetworkFailed;
    var size: usize = 0;
    const data = soup.g_bytes_get_data(bytes, &size) orelse return error.NetworkFailed;
    return allocator.dupe(u8, data[0..size]);
}

/// Downloads a Node.js archive and verifies its SHA-256 before writing it.
fn download(allocator: std.mem.Allocator, archive: []const u8, path: [:0]const u8, expected: []const u8) !void {
    const url = try std.fmt.allocPrintSentinel(allocator, "https://nodejs.org/dist/{s}/{s}", .{ node_version, archive }, 0);
    defer allocator.free(url);
    const body = try fetch(allocator, url);
    defer allocator.free(body);
    const digest = glib.computeChecksumForData(.sha256, body.ptr, body.len) orelse return error.NetworkFailed;
    defer glib.free(digest);
    if (!std.mem.eql(u8, std.mem.span(digest), expected)) return error.ChecksumMismatch;
    if (glib.fileSetContents(path, body.ptr, @intCast(body.len), null) == 0) return error.WriteFailed;
}

/// Runs a command and fails when it exits non-zero.
fn run(allocator: std.mem.Allocator, argv: []const [*:0]const u8) !void {
    const list = try allocator.allocSentinel(?[*:0]u8, argv.len, null);
    defer allocator.free(list);
    for (argv, 0..) |arg, index| list[index] = @constCast(arg);
    var status: c_int = -1;
    if (glib.spawnSync(null, list.ptr, null, .{ .search_path = true }, null, null, null, null, &status, null) == 0) {
        return error.SpawnFailed;
    }
    if (status != 0) return error.CommandFailed;
}

/// Runs the bundled npm client to install `dsh` into `prefix`.
fn runNpm(allocator: std.mem.Allocator, node_dir: []const u8, prefix: [:0]const u8) !void {
    const npm = try std.fmt.allocPrintSentinel(allocator, "{s}/lib/node_modules/npm/bin/npm-cli.js", .{node_dir}, 0);
    defer allocator.free(npm);
    const node = try std.fmt.allocPrintSentinel(allocator, "{s}/bin/node", .{node_dir}, 0);
    defer allocator.free(node);
    const bin_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/bin", .{node_dir}, 0);
    defer allocator.free(bin_dir);

    const launcher = gio.SubprocessLauncher.new(.{});
    defer gobject.Object.unref(@ptrCast(@alignCast(launcher)));
    // npm needs the platform binaries, so keep the inherited stdio.
    gio.SubprocessLauncher.setFlags(launcher, .{});
    setEnv(allocator, launcher, bin_dir);
    const package = try std.fmt.allocPrintSentinel(allocator, "@deepseek-ai/dsh@{s}", .{dsh_version}, 0);
    defer allocator.free(package);
    const argv = [_]?[*:0]const u8{
        node,
        npm,
        "install",
        "--prefix",
        prefix,
        "--no-audit",
        "--no-fund",
        package,
        null,
    };
    const process = gio.SubprocessLauncher.spawnv(launcher, @ptrCast(&argv), null) orelse return error.SpawnFailed;
    defer gobject.Object.unref(@ptrCast(@alignCast(process)));
    if (gio.Subprocess.waitCheck(process, null, null) == 0) return error.CommandFailed;
}

/// Exports the bundled Node.js, a writable npm cache, and the system proxy.
fn setEnv(allocator: std.mem.Allocator, launcher: *gio.SubprocessLauncher, bin_dir: []const u8) void {
    const inherited = validate: {
        const current = glib.getenv("PATH");
        const prefix = if (current) |value| std.mem.span(value) else "";
        break :validate std.fmt.allocPrintSentinel(allocator, "{s}:{s}", .{ bin_dir, prefix }, 0) catch return;
    };
    defer allocator.free(inherited);
    gio.SubprocessLauncher.setenv(launcher, "PATH", inherited, 1);
    // The sandbox makes $HOME read-only, so npm cannot use its default ~/.npm.
    const cache = std.fmt.allocPrintSentinel(
        allocator,
        "{s}/dsh-adw/npm",
        .{std.mem.span(glib.getUserCacheDir())},
        0,
    ) catch return;
    defer allocator.free(cache);
    if (glib.mkdirWithParents(cache, 0o700) == 0) {
        gio.SubprocessLauncher.setenv(launcher, "npm_config_cache", cache, 1);
    }
    const proxy = proxyUri(allocator) orelse return;
    defer allocator.free(proxy);
    for ([_][*:0]const u8{ "HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy" }) |name| {
        gio.SubprocessLauncher.setenv(launcher, name, proxy, 1);
    }
}

/// Resolves the system proxy for the npm registry, or null when direct.
fn proxyUri(allocator: std.mem.Allocator) ?[:0]u8 {
    const entries = gio.ProxyResolver.lookup(
        gio.ProxyResolver.getDefault(),
        "https://registry.npmjs.org/",
        null,
        null,
    ) orelse return null;
    defer glib.strfreev(@ptrCast(entries));
    const first = entries[0] orelse return null;
    const value = std.mem.span(first);
    if (std.mem.eql(u8, value, "direct://") or value.len == 0) return null;
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{value}, 0) catch null;
}

/// Returns the first loopback port from `first_port` upward that the OS accepts.
pub fn pickPort() ?u16 {
    return findFreePort(first_port, {}, struct {
        /// Probes `candidate` with `isFree`.
        fn check(_: void, candidate: u16) bool {
            return isFree(candidate);
        }
    }.check);
}

/// Finds the first port at or above `from` accepted by `is_free`.
fn findFreePort(from: u16, context: anytype, comptime is_free: fn (@TypeOf(context), u16) bool) ?u16 {
    var port: u32 = from;
    while (port <= std.math.maxInt(u16)) : (port += 1) {
        const candidate: u16 = @intCast(port);
        if (is_free(context, candidate)) return candidate;
    }
    return null;
}

/// Returns whether a loopback port can still be bound.
fn isFree(port: u16) bool {
    const socket = gio.Socket.new(.ipv4, .stream, .tcp, null) orelse return false;
    defer gobject.Object.unref(@ptrCast(@alignCast(socket)));
    const address = gio.InetSocketAddress.newFromString("127.0.0.1", port) orelse return false;
    defer gobject.Object.unref(@ptrCast(@alignCast(address)));
    return gio.Socket.bind(socket, gobject.ext.as(gio.SocketAddress, address), 0, null) != 0;
}

/// Starts the private `dsh web` and waits for its launch URL. Blocking: run it
/// on a worker thread.
pub fn start(allocator: std.mem.Allocator, runtime_paths: Runtime, port: u16) !Server {
    if (glib.mkdirWithParents(runtime_paths.home, 0o700) != 0) return error.DirectoryCreateFailed;
    const launcher = gio.SubprocessLauncher.new(.{});
    defer gobject.Object.unref(@ptrCast(@alignCast(launcher)));
    gio.SubprocessLauncher.setFlags(launcher, .{ .stdout_pipe = true, .stderr_silence = true });
    gio.SubprocessLauncher.setenv(launcher, "DSH_HOME", runtime_paths.home, 1);
    const port_text = std.fmt.allocPrintSentinel(allocator, "{d}", .{port}, 0) catch return error.OutOfMemory;
    defer allocator.free(port_text);
    const argv = [_]?[*:0]const u8{
        runtime_paths.node,
        runtime_paths.dsh,
        "web",
        "--no-open",
        "--port",
        port_text,
        null,
    };
    const process = gio.SubprocessLauncher.spawnv(launcher, @ptrCast(&argv), null) orelse return error.SpawnFailed;
    errdefer {
        gio.Subprocess.forceExit(process);
        gobject.Object.unref(@ptrCast(@alignCast(process)));
    }
    const url = try readUrl(allocator, process);
    return .{ .process = process, .url = url };
}

/// Reads the launch URL from the server's stdout.
fn readUrl(allocator: std.mem.Allocator, process: *gio.Subprocess) ![:0]u8 {
    const stream = gio.Subprocess.getStdoutPipe(process) orelse return error.NoStdout;
    defer gobject.Object.unref(@ptrCast(@alignCast(stream)));
    var buffer: [4096]u8 = undefined;
    var collected: std.ArrayListUnmanaged(u8) = .empty;
    defer collected.deinit(allocator);
    while (true) {
        const size = gio.InputStream.read(stream, &buffer, buffer.len, null, null);
        if (size <= 0) return error.ServerExited;
        try collected.appendSlice(allocator, buffer[0..@intCast(size)]);
        const url = user_dsh.findUrl(collected.items) orelse continue;
        return std.fmt.allocPrintSentinel(allocator, "{s}", .{url}, 0);
    }
}

/// Stub port probe controlled by a minimum free port threshold for unit tests.
const FakePortProbe = struct {
    /// Minimum port number treated as free by the stub.
    min_free: u32,

    /// Reports ports at or above `min_free` as free.
    fn check(self: @This(), candidate: u16) bool {
        return candidate >= self.min_free;
    }
};

test "findFreePort starts at 13080, has no 13179 cap, and returns null at 65535" {
    try std.testing.expectEqual(@as(?u16, 13080), findFreePort(first_port, FakePortProbe{ .min_free = 0 }, FakePortProbe.check));
    try std.testing.expectEqual(@as(?u16, 13200), findFreePort(first_port, FakePortProbe{ .min_free = 13200 }, FakePortProbe.check));
    try std.testing.expectEqual(@as(?u16, 65535), findFreePort(65534, FakePortProbe{ .min_free = 65535 }, FakePortProbe.check));
    try std.testing.expectEqual(@as(?u16, null), findFreePort(65534, FakePortProbe{ .min_free = 65536 }, FakePortProbe.check));
}

test "isFree rejects a bound loopback port and accepts it after closing" {
    const rc = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0);
    if (std.posix.errno(rc) != .SUCCESS) return error.SkipZigTest;
    const listener: std.posix.socket_t = @intCast(rc);
    var closed = false;
    errdefer if (!closed) {
        _ = std.posix.system.close(listener);
    };

    var addr = std.posix.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (std.posix.errno(std.posix.system.bind(listener, @ptrCast(&addr), @sizeOf(@TypeOf(addr)))) != .SUCCESS) {
        return error.SkipZigTest;
    }
    var length: std.posix.socklen_t = @sizeOf(@TypeOf(addr));
    if (std.posix.errno(std.posix.system.getsockname(listener, @ptrCast(&addr), &length)) != .SUCCESS) {
        return error.SkipZigTest;
    }
    const bound_port = std.mem.bigToNative(u16, addr.port);
    try std.testing.expect(!isFree(bound_port));

    _ = std.posix.system.close(listener);
    closed = true;
    try std.testing.expect(isFree(bound_port));
}

test "live install" {
    const value = glib.getenv("DSH_TEST_INSTALL") orelse return error.SkipZigTest;
    _ = value;
    const reporter = Reporter{ .context = null, .report = &printProgress };
    install(std.testing.allocator, reporter) catch |err| {
        std.debug.print("install failed: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("install ok\n", .{});
}

/// Prints install progress from the live test below.
fn printProgress(_: ?*anyopaque, progress: *const Progress) callconv(.c) void {
    std.debug.print("stage {s} {?d}\n", .{ @tagName(progress.stage), progress.fraction });
}
