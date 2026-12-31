//! Downloads and runs a private Node.js + `dsh` runtime inside the dsh-adw data
//! directory, so the client works without a system-wide install.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const soup = @import("soup_abi");
const probe = @import("probe.zig");
const user_dsh = @import("user_dsh.zig");
const installer = @import("../npm/installer.zig");

/// Pinned runtime versions. Bump them together with the checksums they name.
const node_version = "v26.13.1";
const dsh_version = "0.4.0-rc.1";
const dsh_integrity = "sha512-Z255EeeCHrUA7b/4Wp2nR0NvlpqN/rG2Yd3Axci4/7ddnvGd/gsjLcnGjVSIEDp07eav5ZRci3g16hSOmHbJfQ==";
const first_port: u16 = 13080;

/// Marks a runtime whose download and install both finished.
const complete_marker = ".complete";

/// Runtime that the Flatpak image ships, read-only and already installed.
const packaged_runtime = "/app/lib/dsh-adw/runtime";

/// Node.js release bases; DSH_ADW_CN_MIRROR=1 switches the official one to npmmirror.
const node_official_url = "https://nodejs.org/dist";
const node_mirror_url = "https://cdn.npmmirror.com/binaries/node";
/// npm registry for `@deepseek-ai/dsh`, always official even with DSH_ADW_CN_MIRROR.
const npm_registry_url = "https://registry.npmjs.org/";
/// Minimum interval between streaming download progress reports.
const report_interval_us: i64 = 500_000;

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
    /// Maximum URL length kept in a value snapshot.
    const url_capacity = 256;

    /// Current installation stage.
    stage: Stage,
    /// Fraction of the current stage, or null while it cannot be measured.
    fraction: ?f64 = null,
    /// Bytes received in the download stage, when known.
    downloaded: ?u64 = null,
    /// Expected bytes in the download stage, when the server supplied it.
    total: ?u64 = null,
    /// Time spent in the current stage on the monotonic clock.
    elapsed_ms: u64 = 0,
    /// Length of the current URL in `url_buf`.
    url_len: usize = 0,
    /// Embedded URL buffer so value copies delivered asynchronously stay valid.
    url_buf: [url_capacity]u8 = @splat(0),

    /// Copies `url` into the snapshot buffer, truncating it to the capacity.
    pub fn setUrl(self: *Progress, value: []const u8) void {
        const len = @min(value.len, url_capacity);
        @memcpy(self.url_buf[0..len], value[0..len]);
        self.url_len = len;
    }

    /// Returns the current URL slice.
    pub fn url(self: *const Progress) []const u8 {
        return self.url_buf[0..self.url_len];
    }
};

/// Callback for progress and log lines; runs on the worker thread.
pub const Reporter = struct {
    /// Caller-owned opaque pointer passed to `report`.
    context: ?*anyopaque,
    /// C-ABI callback invoked with each progress update.
    report: *const fn (?*anyopaque, *const Progress) callconv(.c) void,

    /// Cancels an in-flight npm install when the application exits.
    cancel: ?*gio.Cancellable = null,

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

/// Returns the Node.js release base URL for the given mirror setting.
fn nodeBaseUrl(cn_mirror: bool) []const u8 {
    return if (cn_mirror) node_mirror_url else node_official_url;
}

/// Returns whether DSH_ADW_CN_MIRROR opts into the mainland China mirror.
fn cnMirrorEnabled() bool {
    const raw = glib.getenv("DSH_ADW_CN_MIRROR") orelse return false;
    return std.mem.eql(u8, std.mem.span(raw), "1");
}

/// Converts received and total bytes to a fraction clamped to [0, 1].
fn downloadFraction(received: u64, total: ?u64) ?f64 {
    const whole = total orelse return null;
    if (whole == 0) return 0.0;
    const ratio = @as(f64, @floatFromInt(received)) / @as(f64, @floatFromInt(whole));
    return @min(ratio, 1.0);
}

/// Returns monotonic elapsed milliseconds, clamped at zero.
fn elapsedMs(started_us: i64, now_us: i64) u64 {
    if (now_us <= started_us) return 0;
    return @intCast(@divTrunc(now_us - started_us, 1000));
}

/// Builds and sends progress snapshots while tracking per-stage time and URL.
const Tracker = struct {
    /// Destination for emitted snapshots.
    reporter: Reporter,
    /// Current stage.
    stage: Progress.Stage = .resolve,
    /// Monotonic start of the current stage in microseconds.
    started_us: i64 = 0,
    /// Monotonic time of the last streaming report, when any.
    last_report_us: ?i64 = null,
    /// Borrowed URL of the current stage; copied into each snapshot.
    url: []const u8 = "",
    /// Bytes received in the download stage, when known.
    downloaded: ?u64 = null,
    /// Expected bytes in the download stage, when known.
    total: ?u64 = null,
    /// Current fraction, or null while unmeasured.
    fraction: ?f64 = null,

    /// Starts a stage and immediately reports what it is doing.
    fn begin(self: *Tracker, stage: Progress.Stage, url: []const u8) void {
        self.stage = stage;
        self.started_us = glib.getMonotonicTime();
        self.last_report_us = null;
        self.url = url;
        self.downloaded = null;
        self.total = null;
        self.fraction = null;
        self.emit();
    }

    /// Reports a finished stage at fraction 1.0 with its elapsed time.
    fn complete(self: *Tracker) void {
        self.fraction = 1.0;
        self.emit();
    }

    /// Sends a value snapshot with the URL embedded.
    fn emit(self: *const Tracker) void {
        var progress: Progress = .{
            .stage = self.stage,
            .fraction = self.fraction,
            .downloaded = self.downloaded,
            .total = self.total,
            .elapsed_ms = elapsedMs(self.started_us, glib.getMonotonicTime()),
        };
        progress.setUrl(self.url);
        self.reporter.send(progress);
    }
};

/// Throttles streaming download callbacks into reporter updates.
fn onDownloadBytes(context: ?*anyopaque, received: u64, total: ?u64) void {
    const tracker: *Tracker = @ptrCast(@alignCast(context orelse return));
    tracker.downloaded = received;
    tracker.total = total;
    const now = glib.getMonotonicTime();
    const due = if (tracker.last_report_us) |last| now - last >= report_interval_us else true;
    if (!due) return;
    tracker.last_report_us = now;
    tracker.fraction = downloadFraction(received, total);
    tracker.emit();
}

/// A private `dsh web` process owned by this application.
pub const Server = struct {
    /// Child `gio.Subprocess` running the managed `dsh web` server.
    process: *gio.Subprocess,
    /// Single-use URL kept only until the worker finishes the handshake.
    url: [:0]u8,

    /// Kills the process and releases the handles.
    pub fn deinit(self: Server, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        user_dsh.discard(self.process);
    }
};

/// Returns `<data>/dsh-adw`.
pub fn dataDir(allocator: std.mem.Allocator) ![:0]u8 {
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
    if (glib.fileTest(runtime_dir, .{ .is_symlink = true }) != 0) return error.InvalidPath;
    if (glib.mkdirWithParents(runtime_dir, 0o700) != 0) return error.DirectoryCreateFailed;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const parent = try lockRuntime(io, runtime_dir);
    defer parent.close(io);
    if (isInstalled(allocator)) return;
    if (glib.fileTest(node_dir, .{ .is_symlink = true }) != 0) return error.InvalidPath;
    if (glib.mkdirWithParents(node_dir, 0o700) != 0) return error.DirectoryCreateFailed;

    var tracker = Tracker{ .reporter = reporter };
    const base_url = nodeBaseUrl(cnMirrorEnabled());
    const archive = try archiveName(allocator);
    defer allocator.free(archive);
    const checksums_url = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}/SHASUMS256.txt", .{ base_url, node_version }, 0);
    defer allocator.free(checksums_url);
    tracker.begin(.resolve, checksums_url);
    const expected = try fetchChecksum(allocator, checksums_url, archive, reporter.cancel);
    defer allocator.free(expected);
    tracker.complete();

    const tarball = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime_dir, archive }, 0);
    defer allocator.free(tarball);
    defer _ = glib.unlink(tarball);
    const archive_url = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}/{s}", .{ base_url, node_version, archive }, 0);
    defer allocator.free(archive_url);
    tracker.begin(.download, archive_url);
    try download(allocator, archive_url, tarball, expected, reporter.cancel, &tracker);
    tracker.complete();

    tracker.begin(.extract, archive_url);
    const token = reporter.cancel orelse gio.Cancellable.new();
    defer if (reporter.cancel == null) token.unref();
    try installer.extract(tarball, node_dir, parent.handle, token);
    if (token.isCancelled() != 0) return error.Canceled;
    tracker.complete();

    tracker.begin(.install, npm_registry_url);
    try parent.deleteTree(io, "dsh");
    try parent.createDir(io, "dsh", .fromMode(0o700));
    const node = try std.fmt.allocPrintSentinel(allocator, "{s}/bin/node", .{node_dir}, 0);
    defer allocator.free(node);
    try installer.install(allocator, .{
        .version = dsh_version,
        .integrity = dsh_integrity,
    }, .{ .node = node, .staging = dsh_dir, .usage_fd = parent.handle, .cancellable = token });
    tracker.complete();

    tracker.begin(.finish, "");
    const marker = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ runtime_dir, complete_marker }, 0);
    defer allocator.free(marker);
    if (glib.fileSetContents(marker, dsh_version.ptr, dsh_version.len, null) == 0) {
        return error.WriteFailed;
    }
    tracker.complete();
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

/// Reads the expected SHA-256 of `archive` from the Node.js checksum list at `url`.
fn fetchChecksum(allocator: std.mem.Allocator, url: [:0]const u8, archive: []const u8, cancel: ?*gio.Cancellable) ![:0]u8 {
    const response = try soup.get(allocator, url, .{ .cancel = cancel, .timeout_ms = 60_000, .max_bytes = 1024 * 1024 });
    defer response.deinit(allocator);
    if (response.status != 200) return error.NetworkFailed;
    const digest = findChecksum(response.body, archive) orelse return error.ChecksumMissing;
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

test "Progress copies URLs into value snapshots" {
    const source = "https://cdn.npmmirror.com/binaries/node/v26.13.1/node-v26.13.1-linux-x64.tar.xz";
    var progress: Progress = .{ .stage = .download };
    progress.setUrl(source);
    const copy = progress;
    try std.testing.expectEqualStrings(source, copy.url());

    const long: [Progress.url_capacity + 16]u8 = @splat('a');
    progress.setUrl(&long);
    try std.testing.expectEqual(@as(usize, Progress.url_capacity), progress.url().len);
    try std.testing.expectEqualStrings(long[0..Progress.url_capacity], progress.url());
}

test "nodeBaseUrl selects the npmmirror mirror only when enabled" {
    try std.testing.expectEqualStrings("https://nodejs.org/dist", nodeBaseUrl(false));
    try std.testing.expectEqualStrings("https://cdn.npmmirror.com/binaries/node", nodeBaseUrl(true));
}

test "downloadFraction maps received bytes to a clamped fraction" {
    try std.testing.expectEqual(@as(?f64, null), downloadFraction(1, null));
    try std.testing.expectEqual(@as(?f64, 0.0), downloadFraction(0, 128));
    try std.testing.expectEqual(@as(?f64, 0.5), downloadFraction(64, 128));
    try std.testing.expectEqual(@as(?f64, 1.0), downloadFraction(200, 128));
}

test "elapsedMs clamps a backwards clock to zero" {
    try std.testing.expectEqual(@as(u64, 0), elapsedMs(1000, 900));
    try std.testing.expectEqual(@as(u64, 1), elapsedMs(1000, 2000));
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

/// A readable descriptor is required for flock on Linux.
fn lockRuntime(io: std.Io, path: []const u8) !std.Io.Dir {
    const dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    if (std.c.flock(dir.handle, std.c.LOCK.EX | std.c.LOCK.NB) != 0) return if (std.posix.errno(-1) == .AGAIN) error.Busy else error.LockFailed;
    return dir;
}

test "first install locks its runtime and excludes another installer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const lock = try lockRuntime(io, path);
    defer lock.close(io);
    try std.testing.expectError(error.Busy, lockRuntime(io, path));
}

/// Downloads a Node.js archive from `url` and verifies its SHA-256 before writing it.
fn download(allocator: std.mem.Allocator, url: [:0]const u8, path: [:0]const u8, expected: []const u8, cancel: ?*gio.Cancellable, tracker: *Tracker) !void {
    const response = try soup.get(allocator, url, .{
        .cancel = cancel,
        .timeout_ms = 900_000,
        .max_bytes = 128 * 1024 * 1024,
        .on_bytes = &onDownloadBytes,
        .bytes_context = tracker,
    });
    defer response.deinit(allocator);
    if (response.status != 200) return error.NetworkFailed;
    const body = response.body;
    const digest = glib.computeChecksumForData(.sha256, body.ptr, body.len) orelse return error.NetworkFailed;
    defer glib.free(digest);
    if (!std.mem.eql(u8, std.mem.span(digest), expected)) return error.ChecksumMismatch;
    if (glib.fileSetContents(path, body.ptr, @intCast(body.len), null) == 0) return error.WriteFailed;
    const size: u64 = @intCast(body.len);
    tracker.downloaded = size;
    tracker.total = size;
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
pub fn start(allocator: std.mem.Allocator, runtime_paths: Runtime, port: u16, launcher: *gio.SubprocessLauncher, limits: probe.Limits) !Server {
    if (glib.mkdirWithParents(runtime_paths.home, 0o700) != 0) return error.DirectoryCreateFailed;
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
    try limits.checkActive();
    const process = gio.SubprocessLauncher.spawnv(launcher, @ptrCast(&argv), null) orelse return error.SpawnFailed;
    errdefer user_dsh.discard(process);
    return readServer(allocator, process, port, limits);
}

/// Borrow the pipe descriptor for deadline-aware reads.
extern fn g_unix_input_stream_get_fd(stream: *gio.InputStream) c_int;

/// Check the same deadline between reads even when the child continuously writes.
fn readOutput(process: *gio.Subprocess, buffer: []u8, limits: probe.Limits) !usize {
    const stream = process.getStdoutPipe() orelse return error.NoStdout;
    var fd = std.os.linux.pollfd{ .fd = g_unix_input_stream_get_fd(stream), .events = std.os.linux.POLL.IN, .revents = 0 };
    while (true) {
        try limits.checkActive();
        const left = if (limits.deadline_us) |deadline| deadline - glib.getMonotonicTime() else 100_000;
        if (left <= 0) return error.StartTimeout;
        const ready = std.os.linux.poll(@ptrCast(&fd), 1, @intCast(@min(100, @divTrunc(left + 999, 1000))));
        if (ready == 1) break;
        if (std.os.linux.errno(ready) == .INTR) continue;
        if (ready != 0) return error.ReadFailed;
        if (process.getIdentifier() == null) return error.ServerExited;
    }
    const count = stream.read(buffer.ptr, buffer.len, limits.cancel, null);
    try limits.checkActive();
    if (count < 0) return error.ReadFailed;
    return @intCast(count);
}

/// Read bounded stdout to EOF and require a successful version command within 15 seconds.
pub fn checkVersion(process: *gio.Subprocess, version: []const u8, limits: probe.Limits) !void {
    var buffer: [256]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const n = try readOutput(process, buffer[used..], limits);
        if (n == 0) break;
        used += n;
    }
    if (used == buffer.len or !std.mem.eql(u8, std.mem.trim(u8, buffer[0..used], " \t\r\n"), version)) return error.InvalidVersion;
    while (process.getIdentifier() != null) {
        try limits.checkActive();
        glib.usleep(10_000);
    }
    try limits.checkActive();
    if (process.waitCheck(limits.cancel, null) == 0) return error.InvalidVersion;
}

/// Only accept a complete launch line for the endpoint requested from this child.
pub fn readServer(allocator: std.mem.Allocator, process: *gio.Subprocess, port: u16, limits: probe.Limits) !Server {
    var buffer: [65536]u8 = undefined;
    var used: usize = 0;
    while (used < buffer.len) {
        const size = try readOutput(process, buffer[used..], limits);
        if (size == 0) return error.ServerExited;
        used += size;
        const url = user_dsh.findUrl(buffer[0..used]) orelse continue;
        var expected: [64]u8 = undefined;
        const base = try std.fmt.bufPrint(&expected, "http://127.0.0.1:{d}/", .{port});
        if (!std.mem.startsWith(u8, url, base)) return error.WrongEndpoint;
        const rest = url[base.len..];
        if (rest.len != 0 and !std.mem.startsWith(u8, rest, "?token=")) return error.WrongEndpoint;
        _ = gobject.Object.ref(@ptrCast(@alignCast(process)));
        const reader = std.Thread.spawn(.{}, drain, .{process}) catch |err| {
            gobject.Object.unref(@ptrCast(@alignCast(process)));
            return err;
        };
        reader.detach();
        return .{ .process = process, .url = try allocator.dupeSentinel(u8, url, 0) };
    }
    return error.OutputLimit;
}

/// Keep the borrowed pipe open and discard subsequent diagnostics without retaining secrets.
fn drain(process: *gio.Subprocess) void {
    defer gobject.Object.unref(@ptrCast(@alignCast(process)));
    var buffer: [8192]u8 = undefined;
    while (process.getIdentifier() != null) {
        if ((readOutput(process, &buffer, .{}) catch return) == 0) return;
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
    _ = glib.getenv("DSH_TEST_INSTALL") orelse return error.SkipZigTest;
    const target = glib.getenv("XDG_DATA_HOME") orelse return error.MissingTestDirectory;
    if (!std.fs.path.isAbsolute(std.mem.span(target))) return error.InvalidTestDirectory;
    const reporter = Reporter{ .context = null, .report = &printProgress };
    install(std.testing.allocator, reporter) catch |err| {
        std.debug.print("install failed: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("install ok\n", .{});
}

/// Prints install progress from the live test below.
fn printProgress(_: ?*anyopaque, progress: *const Progress) callconv(.c) void {
    if (progress.fraction) |fraction| {
        std.debug.print("stage {s} {d:.1}%", .{ @tagName(progress.stage), fraction * 100.0 });
    } else {
        std.debug.print("stage {s} pending", .{@tagName(progress.stage)});
    }
    if (progress.downloaded) |downloaded| {
        if (progress.total) |total| {
            std.debug.print(" bytes {d}/{d}", .{ downloaded, total });
        } else {
            std.debug.print(" bytes {d}", .{downloaded});
        }
    }
    if (progress.url().len != 0) std.debug.print(" url {s}", .{progress.url()});
    std.debug.print(" elapsed {d:.1}s", .{@as(f64, @floatFromInt(progress.elapsed_ms)) / 1000.0});
    if (progress.stage == .install and progress.fraction == null) {
        std.debug.print(" (installing @deepseek-ai/dsh from {s}; DSH_ADW_CN_MIRROR does not affect npm)", .{npm_registry_url});
    }
    std.debug.print("\n", .{});
}

/// Cancel after the worker has entered a silent pipe read or a post-EOF wait.
fn cancelSoon(cancel: *gio.Cancellable) void {
    glib.usleep(100_000);
    cancel.cancel();
}

test "readServer and checkVersion stop on cancellation even after stdout closes" {
    for ([_][*:0]const u8{ "exec sleep 5", "echo 1.2.3; exec >&-; exec sleep 5" }, 0..) |script, index| {
        const cancel = gio.Cancellable.new();
        defer cancel.unref();
        const argv = [_]?[*:0]const u8{ "/bin/sh", "-c", script, null };
        const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true }, null) orelse return error.SpawnFailed;
        defer process.unref();
        const start_time = glib.getMonotonicTime();
        {
            process.ref();
            defer user_dsh.discard(process);
            const thread = try std.Thread.spawn(.{}, cancelSoon, .{cancel});
            defer thread.join();
            const limits = probe.Limits.startup(cancel);
            if (index == 0) {
                try std.testing.expectError(error.Canceled, readServer(std.testing.allocator, process, 13080, limits));
            } else {
                try std.testing.expectError(error.Canceled, checkVersion(process, "1.2.3", limits));
            }
        }
        try std.testing.expect(process.getIdentifier() == null);
        try std.testing.expect(glib.getMonotonicTime() - start_time < 1_000_000);
    }
}

test "readServer honors the supplied deadline before reading a launch URL" {
    const argv = [_]?[*:0]const u8{ "/bin/echo", "dsh web: http://127.0.0.1:13080/?token=test", null };
    const process = gio.Subprocess.newv(@ptrCast(&argv), .{ .stdout_pipe = true }, null) orelse return error.SpawnFailed;
    defer user_dsh.discard(process);
    try std.testing.expectError(error.StartTimeout, readServer(std.testing.allocator, process, 13080, .{ .deadline_us = glib.getMonotonicTime() }));
}
