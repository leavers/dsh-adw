//! Launch and verify a private dsh before exposing its clean endpoint to the UI.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const builtin = @import("../connect/builtin_dsh.zig");
const user = @import("../connect/user_dsh.zig");
const probe = @import("../connect/probe.zig");
const settings = @import("../shared/settings.zig");
const matrix = @import("matrix.zig");
const matrix_verify = @import("matrix_verify.zig");
const options = @import("build_options");
const slots = @import("slots.zig");
const catalog = @import("../npm/catalog.zig");
const alloc = std.heap.page_allocator;

/// The main thread freezes the candidate before dispatch. Only this worker changes the report.
pub const Request = struct {
    /// Only this slot may be tried during this launch.
    candidate: ?slots.Id = null,
    /// The user requested activation even if automatic updates are off.
    explicit: bool = false,
    /// Shared cancellation signal for startup and verification.
    cancel: *gio.Cancellable,
    /// A real launch was attempted after obtaining the required leases.
    attempted: bool = false,
    /// A failed trial requires the previous version.
    fallback: bool = false,
    /// Only error tags cross the worker boundary, never server output.
    candidate_error: ?anyerror = null,
    /// Present only if starting the previous version also failed.
    previous_error: ?anyerror = null,
    /// Unreadable update state forced a bundled launch.
    damaged: bool = false,
    /// Version reported by the last verified launch.
    current: [97:0]u8 = @splat(0),
    /// Last state read or committed during this launch.
    state: ?slots.State = null,
};

/// The caller takes the process and frees both temporary strings.
pub const Verified = struct {
    /// Live child and its owned launch URL.
    server: builtin.Server,
    /// Owned cookie header from the authenticated probe.
    header: [:0]u8,

    /// Reap a verified child that will not be handed to the caller.
    fn deinit(self: Verified) void {
        self.server.deinit(alloc);
        alloc.free(self.header);
    }
};

/// Never derive a writable path by following the baseline runtime link.
pub fn storePath() ![]const u8 {
    const base = try builtin.dataDir(alloc);
    defer alloc.free(base);
    return std.fs.path.join(alloc, &.{ base, "runtime-updates" });
}

/// Launch and update workers can wait briefly on another transaction.
pub fn openStore(cancel: *gio.Cancellable) !slots.Store {
    const root = try storePath();
    defer alloc.free(root);
    var store = try slots.Store.open(root);
    store.cancel = cancel;
    return store;
}

/// Verify both the package and the release identity before running the requested entry.
fn select(paths: *builtin.Runtime, root: []const u8, expected: ?[]const u8) ![:0]u8 {
    const version = try catalog.installedVersion(alloc, root);
    errdefer alloc.free(version);
    if (version.len > 96) return error.InvalidVersion;
    if (expected) |value| if (!std.mem.eql(u8, version, value)) return error.InvalidVersion;
    const entry = try std.fmt.allocPrintSentinel(alloc, "{s}/node_modules/@deepseek-ai/dsh/lib/bin.js", .{root}, 0);
    alloc.free(paths.dsh);
    paths.dsh = entry;
    return version;
}

/// Managed launches inherit only the two leases they use.
fn launcher(home: ?slots.Lease, usage: ?slots.Lease) !*gio.SubprocessLauncher {
    const child = gio.SubprocessLauncher.new(.{ .stdout_pipe = true, .stderr_silence = true });
    errdefer gobject.Object.unref(@ptrCast(@alignCast(child)));
    if (home) |lock| child.takeFd(try lock.childFd(), 3);
    if (usage) |lock| child.takeFd(try lock.childFd(), 4);
    return child;
}

/// Bind the token exchange to the exact port and require a live child after the exchange.
fn verified(paths: builtin.Runtime, child: *gio.SubprocessLauncher, cancel: *gio.Cancellable) !Verified {
    if (cancel.isCancelled() != 0) return error.Canceled;
    const port = builtin.pickPort() orelse return error.NoFreePort;
    const limits = probe.Limits.startup(cancel);
    const server = try builtin.start(alloc, paths, port, child, limits);
    errdefer server.deinit(alloc);
    const header = try probe.verify(alloc, server.url, limits);
    errdefer alloc.free(header);
    try limits.checkActive();
    if (server.process.getIdentifier() == null) return error.ServerExited;
    return .{ .server = server, .header = header };
}

/// Borrow the live settings backend and process across transaction retries.
const Trial = struct {
    /// The launch worker owns both the request and its cancellation signal.
    request: *Request,
    /// Read these preferences again under the transaction lock.
    config: *const settings.Store,
    /// Absent if authentication or launch already failed.
    process: ?*gio.Subprocess = null,

    /// Only the frozen candidate may be activated.
    fn allowed(self: Trial, id: slots.Id) bool {
        const request = self.request;
        if (!std.meta.eql(request.candidate orelse return false, id)) return false;
        return self.config.updatesSupported() and (request.explicit or self.config.readAutoUpdate()) and
            catalog.channelAllows(self.config.readUpdateChannel(), id.version()) and request.cancel.isCancelled() == 0;
    }

    /// A policy change takes precedence over a simultaneous child exit.
    fn decide(self: Trial, id: slots.Id) slots.Store.Result {
        if (!self.allowed(id)) return .cancelled;
        const process = self.process orelse return .failed;
        if (process.getIdentifier() != null) return .success;
        self.request.candidate_error = error.ServerExited;
        return .failed;
    }

    /// Keep the final policy and process checks inside the transaction.
    fn commit(self: Trial, store: slots.Store, id: slots.Id) !slots.State {
        const locked = try store.lockTrial(id, true);
        defer locked.lease.deinit();
        return locked.commit(self.decide(id));
    }
};

/// Pin a slot before recording a trial so contention cannot count as a failed launch.
const Pinned = struct {
    /// The verified slot identity.
    id: slots.Id,
    /// Shared with the child until it exits.
    lease: slots.Lease,
};

/// Resolve a pinned installation, using the bundled prefix only for a null ID.
pub fn selectInstalled(paths: *builtin.Runtime, store: slots.Store, id: ?slots.Id) ![:0]u8 {
    const root = if (id) |value| try store.path(alloc, value) else try baseline();
    defer alloc.free(root);
    return select(paths, root, if (id) |value| value.version() else null);
}

/// Launch the selected slot or bundled runtime and record its version after verification.
fn attempt(store: slots.Store, home: slots.Lease, slot: ?Pinned, request: *Request) !Verified {
    request.attempted = true;
    var paths = try builtin.runtime(alloc);
    defer paths.deinit(alloc);
    const version = try selectInstalled(&paths, store, if (slot) |value| value.id else null);
    defer alloc.free(version);
    const child = try launcher(home, if (slot) |value| value.lease else null);
    defer gobject.Object.unref(@ptrCast(@alignCast(child)));
    const result = try verified(paths, child, request.cancel);
    @memcpy(request.current[0..version.len], version);
    request.current[version.len] = 0;
    return result;
}

/// Locate the bundled npm prefix under the application data directory.
fn baseline() ![:0]u8 {
    return std.fmt.allocPrintSentinel(alloc, "{s}/dsh-adw/runtime/dsh", .{std.mem.span(glib.getUserDataDir())}, 0);
}

/// Wait only for a previous managed shutdown. A surviving process keeps its own lease.
fn acquire(store: slots.Store, request: *Request) !slots.Lease {
    const until = glib.getMonotonicTime() + 6_000_000;
    while (request.cancel.isCancelled() == 0) {
        return store.home() catch |err| {
            if (err != error.Busy or glib.getMonotonicTime() >= until) return err;
            glib.usleep(50_000);
            continue;
        };
    }
    return error.Canceled;
}

/// Only confirmed damage permits bypassing the selected version for the baseline.
pub fn stateDamaged(err: anyerror) bool {
    return switch (err) {
        error.UnknownFormat, error.CorruptState, error.InvalidFile => true,
        else => false,
    };
}

/// A commit can fail after replacing the state file, so check which slot won.
fn commitTrial(store: slots.Store, id: slots.Id, guard: Trial) !bool {
    const after = guard.commit(store, id) catch |err| blk: {
        if (stateDamaged(err)) return err;
        if (err == error.CommitUncertain) {
            const observed = try store.read();
            if (observed.trial == null) break :blk observed;
        }
        // Never turn contention or an explicit stop into a failed candidate.
        if (guard.decide(id) != .failed) {
            _ = store.finish(id, .cancelled) catch |rollback| if (rollback != error.Busy) return rollback;
        }
        return err;
    };
    guard.request.state = after;
    guard.request.fallback = std.meta.eql(after.failed, @as(?slots.Id, id));
    return std.meta.eql(after.current, @as(?slots.Id, id));
}

/// Return a committed server or reap the trial before allowing a fallback.
fn trial(store: slots.Store, home: slots.Lease, id: slots.Id, request: *Request) !?Verified {
    if (request.candidate == null) return null;
    var config = settings.Store.open() catch return null;
    defer config.deinit();
    var guard: Trial = .{ .request = request, .config = &config };
    if (!guard.allowed(id)) return null;
    const lease = try store.use(id);
    defer lease.deinit();
    _ = try store.begin(id);
    const result = attempt(store, home, .{ .id = id, .lease = lease }, request) catch |err| {
        request.candidate_error = err;
        _ = try commitTrial(store, id, guard);
        return null;
    };
    errdefer result.deinit();
    guard.process = result.server.process;
    if (try commitTrial(store, id, guard)) return result;
    result.deinit();
    return null;
}

/// Try the pending slot once before starting the current or bundled runtime.
pub fn start(request: *Request, reporter: builtin.Reporter) !Verified {
    if (request.cancel.isCancelled() != 0) return error.Canceled;
    if (user.flatpak) {
        const paths = try builtin.runtime(alloc);
        defer paths.deinit(alloc);
        const child = try launcher(null, null);
        defer gobject.Object.unref(@ptrCast(@alignCast(child)));
        return verified(paths, child, request.cancel);
    }
    const store = try openStore(request.cancel);
    defer store.deinit();
    const home = try acquire(store, request);
    defer home.deinit();
    if (!builtin.isInstalled(alloc)) try builtin.install(alloc, reporter);
    if (request.cancel.isCancelled() != 0) return error.Canceled;
    return startManaged(store, home, request) catch |err| {
        if (!stateDamaged(err)) return err;
        // The trial child has been reaped. Keep the home lease and leave damaged state untouched.
        request.damaged = true;
        request.previous_error = null;
        return attempt(store, home, null, request);
    };
}

/// State is revalidated under each transaction, including after trial authentication.
/// Reads the configured channel for launch gating (defaults to rc when unavailable).
fn currentUpdateChannel() []const u8 {
    var prefs = settings.Store.open() catch return "rc";
    defer prefs.deinit();
    return prefs.readUpdateChannel();
}

/// Reports whether a pending version is allowed for trial by matrix and channel.
fn pendingCompatible(view: ?*const matrix.Matrix, client_version: []const u8, channel: []const u8, version: []const u8) bool {
    if (!catalog.channelAllows(channel, version)) return false;
    const m = view orelse return false;
    const row = m.findRow(client_version) orelse return false;
    return matrix_verify.rowHasVersion(row, version);
}

/// Returns `state.current` only when still compatible; never rewrites state.json.
fn currentAllowed(view: ?*const matrix.Matrix, client_version: []const u8, id: ?slots.Id) ?slots.Id {
    const current = id orelse return null;
    const m = view orelse return current;
    const row = m.findRow(client_version) orelse return current;
    const ver = current.version();
    if (matrix_verify.rowHasVersion(row, ver) or std.mem.eql(u8, ver, options.dsh_baseline)) return current;
    return null;
}

/// Starts a pending trial when allowed, else current when allowed, else the bundled baseline.
fn startManaged(store: slots.Store, home: slots.Lease, request: *Request) !Verified {
    const state = try store.recover();
    request.state = state;
    request.fallback = state.failed != null;
    var view = matrix.loadLocal(alloc);
    defer if (view) |*v| v.deinit();
    if (state.pending) |id| {
        if (pendingCompatible(if (view) |*v| v else null, options.version, currentUpdateChannel(), id.version())) {
            if (try trial(store, home, id, request)) |result| return result;
        }
    }
    if (request.cancel.isCancelled() != 0) return error.Canceled;
    const effective_current = currentAllowed(if (view) |*v| v else null, options.version, state.current);
    return startCurrent(store, home, effective_current, request) catch |err| {
        if (request.fallback) request.previous_error = err;
        return err;
    };
}

/// Pin the previous version during fallback, or use the permanent baseline.
fn startCurrent(store: slots.Store, home: slots.Lease, current: ?slots.Id, request: *Request) !Verified {
    const id = current orelse return attempt(store, home, null, request);
    const lease = try store.use(id);
    defer lease.deinit();
    return attempt(store, home, .{ .id = id, .lease = lease }, request);
}

/// Simulate a second worker finishing its short transaction.
fn releaseTransaction(fd: c_int) void {
    glib.usleep(20_000);
    std.debug.assert(std.c.flock(fd, std.c.LOCK.UN) == 0);
}

/// Cancel while the launch worker is backing off on the transaction lock.
fn cancelTransaction(cancel: *gio.Cancellable) void {
    glib.usleep(20_000);
    cancel.cancel();
}

test "a busy transaction preserves the startup ID and lets the worker commit the trial" {
    const testing = std.testing;
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    var store = fixture.store;
    const cancel = gio.Cancellable.new();
    defer gobject.Object.unref(@ptrCast(@alignCast(cancel)));
    store.cancel = cancel;
    const id = try slots.prepareFixture(store, "1.2.3");
    var config = try testConfig(store);
    defer config.deinit();
    var request: Request = .{ .candidate = id, .cancel = cancel };
    const process = try testProcess();
    defer user.discard(process);
    const guard: Trial = .{ .request = &request, .config = &config, .process = process };
    const fd = store.dir.handle;
    try testing.expect(std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0);
    try testing.expectEqual(id, (try slots.Store.startupPending(store.base)).?);
    {
        const other = try std.Thread.spawn(.{}, releaseTransaction, .{fd});
        defer other.join();
        const lease = try store.use(id);
        defer lease.deinit();
        _ = try store.begin(id);
    }
    try testing.expect(std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0);
    {
        const other = try std.Thread.spawn(.{}, cancelTransaction, .{cancel});
        defer other.join();
        const started = glib.getMonotonicTime();
        try testing.expectError(error.Canceled, commitTrial(store, id, guard));
        try testing.expect(glib.getMonotonicTime() - started < 3_000_000);
        try testing.expectError(error.Busy, fixture.store.finish(id, .cancelled));
    }
    try testing.expect(std.c.flock(fd, std.c.LOCK.UN) == 0);
    cancel.reset();
    const recovered = try store.recover();
    try testing.expect(recovered.trial == null and recovered.failed == null);
    try testing.expectEqual(id, recovered.pending.?);
    _ = try store.begin(id);
    try testing.expect(std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0);
    const other = try std.Thread.spawn(.{}, releaseTransaction, .{fd});
    defer other.join();
    try testing.expectEqual(!user.flatpak, try commitTrial(store, id, guard));
    const state = try store.read();
    if (user.flatpak) {
        try testing.expect(state.current == null);
        try testing.expectEqual(id, state.pending.?);
    } else try testing.expectEqual(id, state.current.?);
    try testing.expect(state.trial == null and state.failed == null);
    try testing.expect(std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0);
    try testing.expectError(error.Busy, store.read());
}

/// Stand in for the authenticated server while waiting on a transaction.
fn testProcess() !*gio.Subprocess {
    const argv = [_]?[*:0]const u8{ "/bin/sleep", "10", null };
    return gio.Subprocess.newv(@ptrCast(&argv), .{}, null) orelse error.SpawnFailed;
}

/// Use only the embedded schema and private in-memory preferences.
pub fn testConfig(store: slots.Store) !settings.Store {
    try store.dir.writeFile(std.testing.io, .{ .sub_path = "gschemas.compiled", .data = @import("test_schemas").compiled });
    const root = try alloc.dupeSentinel(u8, store.base, 0);
    defer alloc.free(root);
    const source = gio.SettingsSchemaSource.newFromDirectory(root, null, 0, null) orelse return error.MissingSchemaSource;
    defer source.unref();
    const schema = source.lookup(@import("build_options").app_id, 0) orelse return error.MissingSchema;
    defer schema.unref();
    const backend = gio.memorySettingsBackendNew();
    defer gobject.Object.unref(@ptrCast(@alignCast(backend)));
    return .{
        .settings = gio.Settings.newFull(schema, backend, null),
        .fonts_available = true,
        .remember_available = true,
        .header_available = true,
        .tray_available = true,
        .background_available = true,
        .user_dsh_path_available = true,
        .detected_dsh_path_available = true,
        .updates_available = true,
        .recent_available = true,
        .shortcuts_available = true,
    };
}

/// Change the outcome while another worker owns the root.
fn changeBeforeUnlock(fd: c_int, process: *gio.Subprocess, config: ?*gio.Settings) void {
    glib.usleep(20_000);
    if (config) |prefs| {
        std.debug.assert(prefs.setString(settings.update_channel, "stable") != 0);
    } else {
        process.forceExit();
        std.debug.assert(process.wait(null, null) != 0);
    }
    std.debug.assert(std.c.flock(fd, std.c.LOCK.UN) == 0);
}

test "commitTrial rechecks channel policy and verified server exit after waiting for the transaction" {
    const testing = std.testing;
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    var store = fixture.store;
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    store.cancel = cancel;
    const id = try slots.prepareFixture(store, "1.2.3-rc.1");
    const process = try testProcess();
    defer user.discard(process);
    var config = try testConfig(store);
    defer config.deinit();
    var request: Request = .{ .candidate = id, .cancel = cancel };
    const guard: Trial = .{ .request = &request, .config = &config, .process = process };
    const fd = store.dir.handle;
    for ([_]bool{ true, false }) |disable_rc| {
        try testing.expect(config.settings.setString(settings.update_channel, "rc") != 0);
        if (user.flatpak) return testing.expect(!guard.allowed(id));
        try testing.expect(guard.allowed(id));
        _ = try store.begin(id);
        try testing.expect(std.c.flock(fd, std.c.LOCK.EX | std.c.LOCK.NB) == 0);
        const other = try std.Thread.spawn(.{}, changeBeforeUnlock, .{ fd, process, if (disable_rc) config.settings else null });
        defer other.join();
        try testing.expect(!try commitTrial(store, id, guard));
        const state = try store.read();
        try testing.expect(state.current == null and state.trial == null);
        if (disable_rc) {
            try testing.expect(!request.fallback and state.failed == null);
            try testing.expectEqual(id, state.pending.?);
        } else {
            try testing.expect(request.fallback and state.pending == null);
            try testing.expectEqual(error.ServerExited, request.candidate_error.?);
            try testing.expectEqual(id, state.failed.?);
        }
    }
}

test "a child that outlives the launching parent keeps staging and home locked across exec" {
    const linux = std.os.linux;
    const c = std.c;
    const testing = std.testing;
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    // Reap our orphan here, including in containers without an init process.
    var old: c_int = 0;
    try testing.expect(linux.prctl(@backingInt(linux.PR.GET_CHILD_SUBREAPER), @intFromPtr(&old), 0, 0, 0) == 0);
    try testing.expect(linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0) == 0);
    defer _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), @intCast(old), 0, 0, 0);
    var ready: [2]c_int = undefined;
    try testing.expect(c.pipe(&ready) == 0);
    defer _ = c.close(ready[0]);
    var stop: [2]c_int = undefined;
    try testing.expect(c.pipe(&stop) == 0);
    const parent = c.fork();
    if (parent == 0) {
        _ = c.close(ready[0]);
        _ = c.close(stop[1]);
        const stage = store.stage("1.0.0") catch c._exit(1);
        const home = store.home() catch c._exit(2);
        const usage_fd = stage.lease.childFd() catch c._exit(3);
        const home_fd = home.childFd() catch c._exit(4);
        const child = c.fork();
        if (child < 0) c._exit(5);
        if (child != 0) c._exit(0);
        const pid = linux.getpid();
        if (c.write(ready[1], std.mem.asBytes(&pid), @sizeOf(c_int)) != @sizeOf(c_int)) c._exit(9);
        if (c.fcntl(usage_fd, c.F.SETFD, @as(c_int, 0)) != 0 or c.fcntl(home_fd, c.F.SETFD, @as(c_int, 0)) != 0) c._exit(6);
        if (c.dup2(stop[0], 0) != 0 or c.dup2(ready[1], 1) != 1) c._exit(7);
        _ = c.execve("/bin/sh", &.{ "sh", "-c", "printf x; read line" }, &.{});
        c._exit(8);
    }
    _ = c.close(ready[1]);
    _ = c.close(stop[0]);
    {
        defer _ = c.close(stop[1]);
        try testing.expect(parent > 0);
        var status: c_int = undefined;
        try testing.expect(c.waitpid(parent, &status, 0) == parent and status == 0);
        var child: c_int = undefined;
        try testing.expect(c.read(ready[0], std.mem.asBytes(&child), @sizeOf(c_int)) == @sizeOf(c_int));
        defer _ = c.waitpid(child, &status, 0);
        var buf: [1]u8 = undefined;
        try testing.expect(c.read(ready[0], &buf, 1) == 1);
        defer _ = c.write(stop[1], "\n", 1);
        try testing.expectError(error.Busy, store.home());
        try store.cleanup();
        try store.dir.access(testing.io, ".staging", .{});
    }
    try store.cleanup();
    try testing.expectError(error.FileNotFound, store.dir.access(testing.io, ".staging", .{}));
    const home = try store.home();
    home.deinit();
}
