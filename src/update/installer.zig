//! Blocking npm worker for a private, unpublished dsh installation.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const catalog = @import("catalog.zig");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// Borrowed worker inputs. The caller retains the usage lock and owns the staging tree.
pub const Options = struct {
    /// Absolute path to the bundled node/bin/node.
    node: []const u8,
    /// Fresh, private installation root alongside the managed versions.
    staging: []const u8,
    /// Inherited only by the installer and its process group.
    usage_fd: c_int,
    /// May be cancelled by the main thread.
    cancellable: *gio.Cancellable,
};

const scratch = ".npm-work";
const private = std.Io.Dir.Permissions.fromMode(0o700);
const String = [*:0]const u8;

/// Installs the selected version into the unpublished root. npm verifies SRI during ci.
pub fn install(allocator: Allocator, candidate: catalog.Candidate, options: Options) !void {
    return installWithResolver(allocator, candidate, options, gio.ProxyResolver.getDefault());
}

/// Resolve the registry route once for both lock generation and installation.
fn installWithResolver(allocator: Allocator, candidate: catalog.Candidate, options: Options, resolver: *gio.ProxyResolver) !void {
    const started = glib.getMonotonicTime();
    if (!std.fs.path.isAbsolute(options.staging)) return error.InvalidPath;
    if (!catalog.validVersion(candidate.version)) return error.InvalidVersion;
    if (options.cancellable.isCancelled() != 0) return error.Canceled;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const dir = try std.Io.Dir.openDirAbsolute(io, options.staging, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    var iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.name, ".owned")) continue;
        if (entry.kind != .directory or !std.mem.eql(u8, entry.name, ".cache")) return error.DirectoryNotEmpty;
    }
    try dir.createDir(io, scratch, private);
    errdefer dir.deleteTree(io, scratch) catch {};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const manifest = try std.fmt.allocPrint(memory, "{{\"private\":true,\"dependencies\":{{\"@deepseek-ai/dsh\":\"{s}\"}}}}", .{candidate.version});
    try dir.writeFile(io, .{ .sub_path = "package.json", .data = manifest });
    var env: std.ArrayList(?String) = .empty;
    const routes = gio.ProxyResolver.lookup(resolver, "https://registry.npmjs.org/", options.cancellable, null) orelse return error.NetworkFailed;
    defer glib.strfreev(@ptrCast(routes));
    if (routes[0]) |entry| {
        const proxy = std.mem.span(entry);
        if (proxy.len != 0 and !std.mem.eql(u8, proxy, "direct://")) {
            try env.append(memory, try std.fmt.allocPrintSentinel(memory, "HTTPS_PROXY={s}", .{proxy}, 0));
        }
    }
    var watch = Watch{ .io = io, .dir = dir, .cancel = options.cancellable, .started = started };
    const command = try Command.init(memory, &watch, options, env);
    try watch.begin(glib.getMonotonicTime());
    try command.run(.resolve, &watch);
    try watch.begin(glib.getMonotonicTime());
    try catalog.validateLock(allocator, dir, candidate);
    try command.run(.ci, &watch);
    try watch.begin(glib.getMonotonicTime());
    const version = try catalog.installedVersion(allocator, options.staging);
    defer allocator.free(version);
    if (!std.mem.eql(u8, version, candidate.version)) return error.InvalidPackage;
    try dir.deleteTree(io, scratch);
    try watch.check(glib.getMonotonicTime());
}

/// Paths and environment are built once and shared by both invocations.
const Command = struct {
    /// Borrowed lock mapped into the child.
    usage_fd: c_int,
    /// Absolute Node executable.
    node: String,
    /// Bundled npm CLI entry point.
    cli: String,
    /// Private install root for both phases.
    cwd: String,
    /// Null-terminated environment owned by the worker arena.
    env: [*]const String,

    /// Construct a fresh environment, excluding all session variables, npm settings and credentials.
    fn init(memory: Allocator, staging: *const Watch, options: Options, initial: std.ArrayList(?String)) !Command {
        const io = staging.io;
        const dir = staging.dir;
        if (!std.fs.path.isAbsolute(options.node)) return error.InvalidPath;
        const bin = std.fs.path.dirname(options.node) orelse return error.InvalidPath;
        const prefix = std.fs.path.dirname(bin) orelse return error.InvalidPath;
        var env = initial;
        try env.appendSlice(memory, &.{ "PATH=/usr/bin:/bin", "npm_config_registry=https://registry.npmjs.org/", "npm_config_update_notifier=false" });
        const paths = [_][]const u8{ "HOME", "DSH_HOME", "TMPDIR", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR", "npm_config_cache" };
        inline for (paths) |key| {
            try dir.createDir(io, scratch ++ "/" ++ key, private);
            try env.append(memory, try std.fmt.allocPrintSentinel(memory, key ++ "={s}/" ++ scratch ++ "/" ++ key, .{options.staging}, 0));
        }
        inline for (.{ "npm_config_userconfig", "npm_config_globalconfig" }) |key| {
            try dir.writeFile(io, .{ .sub_path = scratch ++ "/" ++ key, .data = "" });
            try env.append(memory, try std.fmt.allocPrintSentinel(memory, key ++ "={s}/" ++ scratch ++ "/" ++ key, .{options.staging}, 0));
        }
        try env.append(memory, null);
        return .{
            .usage_fd = options.usage_fd,
            .node = try memory.dupeSentinel(u8, options.node, 0),
            .cli = try std.fmt.allocPrintSentinel(memory, "{s}/lib/node_modules/npm/bin/npm-cli.js", .{prefix}, 0),
            .cwd = try memory.dupeSentinel(u8, options.staging, 0),
            .env = @ptrCast(env.items.ptr),
        };
    }

    /// The worker validates the lockfile between these npm invocations.
    const Phase = enum {
        /// Generate the lockfile without installing packages.
        resolve,
        /// Install the exact tree pinned by the verified lockfile.
        ci,
    };

    /// Run the bundled CLI directly, remapping only the borrowed usage lock to fd 3.
    fn run(self: Command, phase: Phase, watch: *Watch) !void {
        try watch.check(glib.getMonotonicTime());
        const argv = [_]?String{ self.node, self.cli } ++ (if (phase == .resolve)
            [_]?String{ "install", "--package-lock-only" }
        else
            [_]?String{ "ci", "--package-lock" }) ++ [_]?String{ "--no-bin-links", "--ignore-scripts", "--engine-strict", "--no-audit", "--no-fund", null };
        var pid: glib.Pid = undefined;
        const spawned = glib.spawnAsyncWithPipesAndFds(self.cwd, @ptrCast(&argv), self.env, .{
            .do_not_reap_child = true,
            .stdout_to_dev_null = true,
            .stderr_to_dev_null = true,
        }, startGroup, null, -1, -1, -1, &.{self.usage_fd}, &.{3}, 1, &pid, null, null, null, null);
        if (spawned == 0) return error.CommandFailed;
        try waitGroup(pid, watch.cancel, watch);
    }
};

/// Unpack the pinned Node archive with tar and its decompressor in one cancellable group.
pub fn extract(archive: String, destination: String, usage_fd: c_int, cancel: *gio.Cancellable) !void {
    if (cancel.isCancelled() != 0) return error.Canceled;
    try waitGroup(try startTar(archive, destination, usage_fd), cancel, null);
}

/// Keep the runtime locked while tar can still write, even if its parent dies.
fn startTar(archive: String, destination: String, usage_fd: c_int) !glib.Pid {
    const argv = [_]?String{ "tar", "-xJf", archive, "--strip-components=1", "-C", destination, null };
    var pid: glib.Pid = undefined;
    if (glib.spawnAsyncWithPipesAndFds(null, @ptrCast(&argv), null, .{
        .do_not_reap_child = true,
        .search_path = true,
    }, startGroup, null, -1, -1, -1, &.{usage_fd}, &.{3}, 1, &pid, null, null, null, null) == 0) return error.SpawnFailed;
    return pid;
}

/// Reap every installer group before releasing the runtime lock, including on cancellation.
fn waitGroup(pid: glib.Pid, cancel: *gio.Cancellable, watch: ?*Watch) !void {
    defer glib.spawnClosePid(pid);
    defer reapGroup(pid);
    while (true) {
        if (cancel.isCancelled() != 0) return error.Canceled;
        if (watch) |progress| try progress.poll(glib.getMonotonicTime());
        var info = std.mem.zeroes(linux.siginfo_t);
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT | linux.W.NOHANG, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.CommandFailed,
        }
        if (info.fields.common.first.piduid.pid == pid) {
            if (info.code != @backingInt(linux.CLD.EXITED) or info.fields.common.second.sigchld.status != 0) return error.CommandFailed;
            return;
        }
        glib.usleep(100_000);
    }
}

/// Only async-signal-safe syscalls may run between fork and exec.
fn startGroup(_: ?*anyopaque) callconv(.c) void {
    if (linux.setpgid(0, 0) != 0) linux.exit(127);
}

/// Keep the leader waitable until the whole group has been signalled to prevent PID reuse.
fn reapGroup(pid: glib.Pid) void {
    _ = linux.kill(-pid, .KILL);
    var status: i32 = undefined;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
}

const second = std.time.us_per_s;

/// Measures files in place so a noisy stderr or growing debug log cannot reset the timer.
const Usage = struct {
    /// Bytes retained in the candidate.
    candidate: u64 = 0,
    /// Bytes discarded with the private workspace, including logs.
    temporary: u64 = 0,
    /// Combined install and cache bytes eligible as progress.
    bytes: u64 = 0,
    /// Most recent eligible file modification in nanoseconds.
    newest: i96 = 0,
    /// Current directory level, with the install root at one.
    depth: u8 = 0,

    /// Determines which budget and progress counters include a file.
    const Area = enum {
        /// Files retained in the published install.
        candidate,
        /// Private workspace outside the npm cache.
        temporary,
        /// Cached downloads count toward progress and the temporary budget.
        cache,
        /// npm log writes consume space without extending the idle timer.
        logs,
    };

    /// Recursive scans propagate filesystem errors and worker limits.
    const ScanError = std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error || std.Io.Dir.StatFileError || error{ InvalidPackage, NoSpaceLeft, Canceled, TimedOut };

    /// Never follow links and bound stack use even when a package is pathologically deep.
    fn scan(self: *Usage, watch: *Watch, dir: std.Io.Dir, area: Area) ScanError!void {
        if (self.depth == std.math.maxInt(u8)) return error.InvalidPackage;
        self.depth += 1;
        defer self.depth -= 1;
        const io = watch.io;
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            try watch.check(glib.getMonotonicTime());
            const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue, // npm renames its cache entries while writing.
                else => return err,
            };
            if (stat.kind == .directory) {
                const child = dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                defer child.close(io);
                const next: Area = switch (area) {
                    .candidate => if (self.depth == 1 and std.mem.eql(u8, entry.name, scratch)) .temporary else .candidate,
                    .temporary => if (std.mem.eql(u8, entry.name, "npm_config_cache")) .cache else .temporary,
                    .cache => if (std.mem.eql(u8, entry.name, "_logs")) .logs else .cache,
                    .logs => .logs,
                };
                try self.scan(watch, child, next);
                continue;
            }
            if (stat.kind != .file) return error.InvalidPackage;
            if (area == .candidate) self.candidate +|= stat.size else self.temporary +|= stat.size;
            if (self.candidate > 2 << 30 or self.temporary > 1 << 30) return error.NoSpaceLeft;
            if ((area == .candidate or area == .cache) and !std.mem.endsWith(u8, entry.name, ".log")) {
                self.bytes += stat.size;
                self.newest = @max(self.newest, stat.mtime.nanoseconds);
            }
        }
    }
};

/// Both npm phases share a single monotonic deadline, with independent idle timers.
const Watch = struct {
    /// Blocking I/O for the worker thread.
    io: std.Io,
    /// Open staging root shared by all samples.
    dir: std.Io.Dir,
    /// Cancellation token owned by the caller.
    cancel: *gio.Cancellable,
    /// Monotonic start time in microseconds.
    started: i64,
    /// Last stage change or measured progress.
    changed: i64 = 0,
    /// Time of the last filesystem sample.
    sampled: i64 = 0,
    /// Sample used for the next comparison.
    last: Usage = .{},

    /// A stage change is progress, even when its input came entirely from cache.
    fn begin(self: *Watch, now: i64) !void {
        try self.check(now);
        self.changed = now;
        self.sampled = now;
        self.last = .{};
        try self.last.scan(self, self.dir, .candidate);
    }

    /// Called between samples too, keeping cancellation responsive.
    fn check(self: *Watch, now: i64) !void {
        if (self.cancel.isCancelled() != 0) return error.Canceled;
        if (now - self.started >= 900 * second) return error.TimedOut;
    }

    /// Sample actual writes every five seconds without reading package contents.
    fn poll(self: *Watch, now: i64) !void {
        try self.check(now);
        if (now - self.sampled < 5 * second) return;
        self.sampled = now;
        var usage: Usage = .{};
        try usage.scan(self, self.dir, .candidate);
        if (usage.bytes > self.last.bytes or usage.newest > self.last.newest) self.changed = now;
        self.last = usage;
        if (now - self.changed >= 120 * second) return error.Stalled;
    }
};

const fixture = catalog.Candidate{
    .version = "1.2.3",
    .integrity = "sha512-/eufudw+aFY1LKLolT6yFE6UMmYRl7fMJ/DEONSIyR6wI3slHWITBsANRGqXEY8FRzqUxwh7QEaGiZHcJPVThg==",
};

/// A bundled Node stand-in observes the two invocations from the child process.
const fake_node =
    \\#!/bin/sh
    \\set -eu
    \\test "$1" = "${0%/bin/node}/lib/node_modules/npm/bin/npm-cli.js"
    \\test -f /proc/self/fd/3
    \\test "$HTTPS_PROXY" = http://127.0.0.1:3142
    \\for key in HOME DSH_HOME XDG_DATA_HOME XDG_CACHE_HOME XDG_CONFIG_HOME npm_config_cache; do
    \\    value=$(printenv "$key")
    \\    case "$value" in "$PWD"/*) ;; *) exit 1 ;; esac
    \\    test "$(stat -c %a "$value")" = 700
    \\done
    \\test -z "${NODE_OPTIONS-}${NPM_TOKEN-}${DBUS_SESSION_BUS_ADDRESS-}${SSH_AUTH_SOCK-}"
    \\for flag in --no-bin-links --ignore-scripts --engine-strict --no-audit --no-fund; do
    \\    case " $* " in *" $flag "*) ;; *) exit 1 ;; esac
    \\done
    \\grep -q '"@deepseek-ai/dsh":"1.2.3"' package.json
    \\if test "$2" = install; then
    \\    test "$3" = --package-lock-only
    \\    echo '{"lockfileVersion":3,"packages":{"":{"dependencies":{"@deepseek-ai/dsh":"1.2.3"}},"node_modules/@deepseek-ai/dsh":{"version":"1.2.3","resolved":"https://registry.npmjs.org/@deepseek-ai/dsh/-/dsh-1.2.3.tgz","integrity":"DIGEST"}}}' > package-lock.json
    \\else
    \\    test "$2" = ci
    \\    test -f package-lock.json
    \\    mkdir -p node_modules/@deepseek-ai/dsh/lib
    \\    echo '{"name":"@deepseek-ai/dsh","version":"1.2.3"}' > node_modules/@deepseek-ai/dsh/package.json
    \\    touch node_modules/@deepseek-ai/dsh/lib/bin.js
    \\fi
    \\
;

/// Staging and the usage lock both belong to the caller for the duration of install.
fn runFixture(tmp: testing.TmpDir, script: []const u8, cancellable: *gio.Cancellable) !void {
    const io = testing.io;
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "stage");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/node", .data = script, .flags = .{ .permissions = .executable_file } });
    const node = try tmp.dir.realPathFileAlloc(io, "bin/node", testing.allocator);
    defer testing.allocator.free(node);
    const stage = try tmp.dir.realPathFileAlloc(io, "stage", testing.allocator);
    defer testing.allocator.free(stage);
    const lock = try tmp.dir.createFile(io, "lock", .{});
    defer lock.close(io);
    const resolver = gio.SimpleProxyResolver.new("http://127.0.0.1:3142", null);
    defer @import("gobject").Object.unref(@ptrCast(@alignCast(resolver)));
    try installWithResolver(testing.allocator, fixture, .{ .node = node, .staging = stage, .usage_fd = lock.handle, .cancellable = cancellable }, resolver);
}

test "tar keeps the installation locked after the parent closes its handle" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    try testing.expect(linux.mknodat(tmp.dir.handle, "archive", linux.S.IFIFO | 0o600, 0) == 0);
    const archive = try tmp.dir.realPathFileAlloc(io, "archive", testing.allocator);
    defer testing.allocator.free(archive);
    const flags = std.c.LOCK.EX | std.c.LOCK.NB;
    {
        const pid = started: {
            const parent = try tmp.dir.openDir(io, ".", .{ .iterate = true });
            defer parent.close(io);
            try testing.expect(std.c.flock(parent.handle, flags) == 0);
            break :started try startTar(archive, ".", parent.handle);
        };
        defer reapGroup(pid);
        try testing.expect(std.c.flock(tmp.dir.handle, flags) != 0 and std.posix.errno(-1) == .AGAIN);
    }
    for (0..100) |_| {
        if (std.c.flock(tmp.dir.handle, flags) == 0) return;
        glib.usleep(10_000);
    }
    return error.LockNotReleased;
}

test "install isolates both npm commands, passes the lock and removes its scratch space" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const script = try std.mem.replaceOwned(u8, testing.allocator, fake_node, "DIGEST", fixture.integrity);
    defer testing.allocator.free(script);
    try runFixture(tmp, script, cancel);
    try tmp.dir.access(testing.io, "stage/node_modules/@deepseek-ai/dsh/lib/bin.js", .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "stage/.npm-work", .{}));
}

test "progress samples real writes beyond 180 seconds, ignores repeated logs and enforces the total deadline" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const io = testing.io;
    const cache = scratch ++ "/npm_config_cache/";
    try tmp.dir.createDirPath(io, cache ++ "_logs");
    const start = glib.getMonotonicTime();
    var watch = Watch{ .io = io, .dir = tmp.dir, .cancel = cancel, .started = start };
    try watch.begin(start);
    for (1..9) |index| {
        const bytes = "download"[0..index];
        try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "archive", .data = bytes });
        try watch.poll(start + @as(i64, @intCast(index)) * 100 * second);
    }
    try watch.begin(start + 850 * second);
    try testing.expectError(error.TimedOut, watch.poll(start + 900 * second));
    try watch.begin(start);
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "_logs/debug-0.log", .data = "retry" });
    try watch.poll(start + 60 * second);
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "_logs/debug-0.log", .data = "retry again" });
    try testing.expectError(error.Stalled, watch.poll(start + 120 * second));
}

test "install rejects a digest mismatch before ci and removes the private cache" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    try testing.expectError(error.InvalidLock, runFixture(tmp, fake_node, cancel));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "stage/node_modules", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "stage/.npm-work", .{}));
}

/// Cancel only after the grandchild has locked its own file, with a bound for setup failures.
fn cancelWhenRunning(dir: std.Io.Dir, cancel: *gio.Cancellable) void {
    for (0..500) |_| {
        dir.access(testing.io, "stage/ready", .{}) catch {
            glib.usleep(10_000);
            continue;
        };
        break;
    }
    cancel.cancel();
}

test "install cancellation stops the entire child process group" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const thread = try std.Thread.spawn(.{}, cancelWhenRunning, .{ tmp.dir, cancel });
    defer thread.join();
    const script =
        \\#!/bin/sh
        \\set -eu
        \\(exec 4>child.lock; flock -x 4; touch ready; exec sleep 10) &
        \\wait
        \\
    ;
    try testing.expectError(error.Canceled, runFixture(tmp, script, cancel));
    try tmp.dir.access(testing.io, "stage/ready", .{});
    const file = try tmp.dir.openFile(testing.io, "stage/child.lock", .{});
    defer file.close(testing.io);
    for (0..100) |_| {
        if (try file.tryLock(testing.io, .exclusive)) return;
        glib.usleep(10_000);
    }
    return error.GrandchildSurvived;
}

test "install enforces candidate and private cache budgets even when npm exits immediately" {
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    for ([_][]const u8{ "truncate -s 2147483649 large", "truncate -s 1073741825 \"$npm_config_cache/large\"" }) |command| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const script = try std.fmt.allocPrint(testing.allocator, "#!/bin/sh\n{s}\n", .{command});
        defer testing.allocator.free(script);
        try testing.expectError(error.NoSpaceLeft, runFixture(tmp, script, cancel));
    }
}
