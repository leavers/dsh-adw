//! Crash-safe metadata and leases for the private dsh installation. The baseline
//! lives outside this store and is represented by a null current ID.
const std = @import("std");
const gio = @import("gio");
const catalog = @import("../npm/catalog.zig");
const c = std.c;
const testing = std.testing;
const Dir = std.Io.Dir;
const allocator = std.heap.c_allocator;
const dir_opts: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
threadlocal var threaded: std.Io.Threaded = .init_single_threaded;

/// Synchronous operations run on the calling worker.
fn io() std.Io {
    return threaded.io();
}

/// Owned snapshot, safe to pass across workers. A retry gets a new serial.
pub const Id = @import("slot_id.zig");

/// Compare both serial and version so a retry cannot match a stale reference.
fn matches(optional: ?Id, id: Id) bool {
    return std.meta.eql(optional orelse return false, id);
}

/// The entire commit record. Only current and pending keep directories alive.
pub const State = struct {
    /// On-disk schema version.
    format: u8,
    /// Advances on every commit to detect stale work.
    generation: u64,
    /// Last successful slot, or null for the bundled baseline.
    current: ?Id,
    /// Published candidate awaiting a successful launch.
    pending: ?Id,
    /// Pending launch recorded before spawning and cleared on completion.
    trial: ?Id,
    /// Candidate suppressed until an explicit retry.
    failed: ?Id,

    /// A fresh store has no published slots.
    const initial: State = .{ .format = 1, .generation = 0, .current = null, .pending = null, .trial = null, .failed = null };
};

/// Locks are released only by closing the last copy, including any child's.
pub const Lease = @import("lease.zig");

/// Publication steps where tests simulate a process exit.
const Cut = enum {
    /// The staging directory exists without an ownership marker.
    stage_created,
    /// Staging contents are durable.
    slot_synced,
    /// The published directory name is durable.
    slot_renamed,
    /// The replacement state file is synced under its temporary name.
    state_synced,
    /// The new state is visible before the parent directory sync.
    state_renamed,
};
threadlocal var interruption: ?Cut = null;

/// Test children exit without defers at the publication boundaries.
fn checkpoint(point: Cut) void {
    if (@import("builtin").is_test and interruption == point) c._exit(0);
}

const staging = ".staging";
const cancellation = ".trial-cancelled";

/// Interrupted creation or cleanup must leave staging and slot names reusable.
fn temporaryName() ![25]u8 {
    var nonce: u64 = undefined;
    try io().randomSecure(std.mem.asBytes(&nonce));
    return ".staging-".* ++ std.fmt.hex(nonce);
}

const cache_name = ".cache";
const candidate_limit = 2 * 1024 * 1024 * 1024;
const cache_limit = 1024 * 1024 * 1024;

/// Both the candidate and its cache must fit on the same filesystem.
fn checkSpace(available: u64) !void {
    if (available < candidate_limit + cache_limit) return error.NoSpaceLeft;
}

/// Linux x86_64 and aarch64 statvfs ABI, including the unused trailing fields.
const StatVfs = extern struct {
    /// Preferred I/O block size in bytes.
    block_size: c_ulong,
    /// Bytes per unit used by the block counters.
    fragment_size: c_ulong,
    /// Total filesystem capacity in fragments.
    blocks: c_ulong,
    /// Free fragments including reserved space.
    free: c_ulong,
    /// Free fragments available to an unprivileged user.
    available: c_ulong,
    /// Storage for the remaining fields written by libc.
    rest: [9]c_ulong,
};

/// Query space on the filesystem containing the open store.
extern "c" fn fstatvfs(fd: c_int, buf: *StatVfs) c_int;

/// Private npm prefix. The same shared directory lock survives its rename.
pub const Stage = struct {
    /// Slot reserved for this generation.
    id: Id,
    /// Pins the directory during installation and publication.
    lease: Lease,
    /// Owned absolute path to the staging directory.
    prefix: [:0]u8,
    /// Owned cache path removed during sealing.
    scratch: [:0]u8,
    /// A sealed prefix can retry publication without repeating the sync.
    sealed: bool = false,
    /// Borrowed from the update worker until publication or cleanup.
    cancel: ?*gio.Cancellable = null,

    /// Borrow the install prefix until publication.
    pub fn path(self: Stage) [:0]const u8 {
        return self.prefix;
    }

    /// Borrow the temporary cache and home root until publication.
    pub fn cache(self: Stage) [:0]const u8 {
        return self.scratch;
    }

    /// Enforce both budgets during progress sampling and before publication.
    pub fn checkBudget(self: Stage) !void {
        const dir: Dir = .{ .handle = self.lease.fd };
        const scratch = try dir.openDir(io(), cache_name, dir_opts);
        defer scratch.close(io());
        var remaining: u64 = cache_limit;
        try walk(scratch, &remaining, .measure, 0, self.cancel);
        remaining = candidate_limit;
        try walk(dir, &remaining, .prefix, 0, self.cancel);
    }

    /// Finish slow I/O once, so lock contention can retry publication safely.
    pub fn seal(self: *Stage) !void {
        if (self.sealed) return;
        const dir: Dir = .{ .handle = self.lease.fd };
        try self.checkBudget();
        try dir.deleteTree(io(), cache_name);
        try writeNew(dir, ".complete", self.id.version());
        var remaining: u64 = candidate_limit;
        try walk(dir, &remaining, .sync, 0, self.cancel);
        checkpoint(.slot_synced);
        self.sealed = true;
    }

    /// Cleanup can remove abandoned work once every child has also released it.
    pub fn deinit(self: Stage) void {
        self.lease.deinit();
        allocator.free(self.prefix);
        allocator.free(self.scratch);
    }
};

/// Each pass has its own byte budget.
const WalkMode = enum {
    /// Measure the installation excluding its top-level cache.
    prefix,
    /// Measure the entire cache while npm may still be writing.
    measure,
    /// Require a stable tree and flush every file and directory.
    sync,
};

/// Charge files before syncing directories bottom up. Refuse links and special files.
fn walk(dir: Dir, remaining: *u64, mode: WalkMode, depth: usize, cancel: ?*gio.Cancellable) anyerror!void {
    if (depth > 96) return error.TooDeep;
    var iter = dir.iterate();
    while (try iter.next(io())) |entry| {
        if (cancel) |token| if (token.isCancelled() != 0) return error.Canceled;
        if (depth == 0 and mode == .prefix and std.mem.eql(u8, entry.name, cache_name)) continue;
        // npm atomically moves cache entries while a progress sample is running.
        const stat = dir.statFile(io(), entry.name, .{ .follow_symlinks = false }) catch |err| {
            if (mode != .sync and err == error.FileNotFound) continue;
            return err;
        };
        remaining.* = std.math.sub(u64, remaining.*, stat.size) catch return error.BudgetExceeded;
        switch (stat.kind) {
            .directory => {
                const child = dir.openDir(io(), entry.name, dir_opts) catch |err| {
                    if (mode != .sync and err == error.FileNotFound) continue;
                    return err;
                };
                defer child.close(io());
                try walk(child, remaining, mode, depth + 1, cancel);
            },
            .file => try checkFile(dir, entry.name, stat.nlink, mode),
            else => return error.InvalidFile,
        }
    }
    if (mode == .sync and c.fsync(dir.handle) != 0) return error.SyncFailed;
}

/// Reject hard links even on passes that only measure usage.
fn checkFile(dir: Dir, name: []const u8, links: std.Io.File.NLink, mode: WalkMode) !void {
    if (links != 1) return error.InvalidFile;
    if (mode != .sync) return;
    const file = try dir.openFile(io(), name, .{ .follow_symlinks = false });
    defer file.close(io());
    try file.sync(io());
}

/// Keep every component of the launch path inside the slot.
fn checkSlot(dir: Dir, id: Id) !void {
    var buf: [128]u8 = undefined;
    if (!std.mem.eql(u8, try readSmall(dir, ".owned", &buf), &id.name())) return error.InvalidSlot;
    if (!std.mem.eql(u8, try readSmall(dir, ".complete", &buf), id.version())) return error.InvalidSlot;
    const version = try catalog.installedVersionAt(allocator, io(), dir);
    defer allocator.free(version);
    if (!std.mem.eql(u8, version, id.version())) return error.InvalidSlot;
}

/// Markers are never overwritten or followed.
fn writeNew(dir: Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io(), name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    defer file.close(io());
    try file.writeStreamingAll(io(), data);
    try file.sync(io());
}

/// Never traverse a link in a caller-provided path.
fn openRoot(base: []const u8, create: bool) !Dir {
    if (!std.fs.path.isAbsolute(base) or std.mem.indexOfScalar(u8, base, 0) != null) return error.InvalidPath;
    var dir = try Dir.openDirAbsolute(io(), "/", dir_opts);
    errdefer dir.close(io());
    var parts = std.mem.splitScalar(u8, base[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
        if (create and parts.peek() == null) {
            dir.createDir(io(), part, .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            if (c.fsync(dir.handle) != 0) return error.SyncFailed;
        }
        const next = try dir.openDir(io(), part, dir_opts);
        dir.close(io());
        dir = next;
    }
    if (create) try dir.setPermissions(io(), .fromMode(0o700));
    return dir;
}

/// The base directory is also the short-lived transaction lock inode.
pub const Store = struct {
    /// Open root for relative filesystem operations.
    dir: Dir,
    /// Owned absolute path for constructing launch and staging paths.
    base: []const u8,
    /// Only workers opt into bounded retries. The caller owns the signal.
    cancel: ?*gio.Cancellable = null,

    /// Atomic replacement gives startup one complete ID without waiting on another writer.
    pub fn startupPending(base: []const u8) !?Id {
        const dir = try openRoot(base, false);
        defer dir.close(io());
        return (try readState(dir)).pending;
    }

    /// The caller provides the absolute runtime-updates directory.
    pub fn open(base: []const u8) !Store {
        const dir = try openRoot(base, true);
        errdefer dir.close(io());
        return .{ .dir = dir, .base = try allocator.dupe(u8, base) };
    }

    /// Pin only a referenced, complete prefix; cleanup takes the opposite lock.
    pub fn use(self: Store, id: Id) !Lease {
        const tx = try self.transaction();
        defer tx.deinit();
        const state = try self.load();
        if (!matches(state.current, id) and !matches(state.pending, id)) return error.Stale;
        return self.slotLease(id, c.LOCK.SH);
    }

    /// Lock the slot directory for shared use or exclusive recovery.
    fn slotLease(self: Store, id: Id, mode: c_int) !Lease {
        const dir = try self.dir.openDir(io(), &id.name(), dir_opts);
        return Lease.lock(dir.handle, mode);
    }

    /// Hold the home lease from recovery through launch. A surviving user of the
    /// trial slot must exit before an interrupted trial can be rolled back.
    pub fn recover(self: Store) !State {
        const tx = try self.transaction();
        defer tx.deinit();
        const state = try self.load();
        const id = state.trial orelse return state;
        const lease = try self.slotLease(id, c.LOCK.EX);
        defer lease.deinit();
        return self.complete(state, id, if (try self.cancelled(id)) .cancelled else .failed);
    }

    /// Repeated cancellation and recovery must agree on the recorded slot.
    fn cancelled(self: Store, id: Id) !bool {
        var buf: [22]u8 = undefined;
        const marker = readSmall(self.dir, cancellation, &buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        return std.mem.eql(u8, marker, &id.name());
    }

    /// Record intent before spawning, under the caller's exclusive home lease.
    pub fn begin(self: Store, id: Id) !State {
        const tx = try self.transaction();
        defer tx.deinit();
        var state = try self.load();
        if (!matches(state.pending, id)) return error.Stale;
        if (state.trial != null) return error.Busy;
        // The home owner serializes attempts, including retries of the same ID.
        self.dir.deleteFile(io(), cancellation) catch |err| if (err != error.FileNotFound) return err;
        state.trial = id;
        return self.commit(state);
    }

    /// Outcome of a trial launch.
    pub const Result = enum {
        /// Promote the candidate to current.
        success,
        /// Keep the previous slot and suppress this candidate.
        failed,
        /// Leave the candidate pending for another launch.
        cancelled,
    };

    /// Once begin has persisted a trial, a missing state file cannot mean first use.
    fn loadTrial(self: Store, id: Id) !State {
        const state = try self.load();
        if (state.generation == 0) return error.CorruptState;
        if (!matches(state.trial, id)) return error.Stale;
        return state;
    }

    /// Persist cancellation while the home lease still excludes recovery.
    pub fn finish(self: Store, id: Id, result: Result) !State {
        if (result == .cancelled) {
            _ = try self.loadTrial(id);
            if (!try self.cancelled(id)) try writeNew(self.dir, cancellation, &id.name());
            if (c.fsync(self.dir.handle) != 0) return error.SyncFailed;
        }
        const trial = try self.lockTrial(id, result != .cancelled);
        defer trial.lease.deinit();
        return trial.commit(result);
    }

    /// Keep the validated trial locked while the launcher rechecks its child.
    pub const LockedTrial = struct {
        /// Borrowed from the worker until the transaction ends.
        store: Store,
        /// Release after committing or abandoning this transaction.
        lease: Lease,
        /// Loaded only after acquiring the root lease.
        state: State,

        /// No retry or lock acquisition separates the launch decision from commit.
        pub fn commit(self: LockedTrial, result: Result) !State {
            return self.store.complete(self.state, self.state.trial.?, result);
        }
    };

    /// Only cancellation cleanup can ignore the worker's stop signal.
    pub fn lockTrial(self: Store, id: Id, cancellable: bool) !LockedTrial {
        const tx = try Lease.transaction(self.dir, io(), self.cancel, cancellable);
        errdefer tx.deinit();
        return .{ .store = self, .lease = tx, .state = try self.loadTrial(id) };
    }

    /// Commit the trial outcome while the caller holds the transaction lock.
    fn complete(self: Store, old: State, id: Id, result: Result) !State {
        var state = old;
        state.trial = null;
        if (result != .cancelled) state.pending = null;
        switch (result) {
            .success => {
                state.current = id;
                state.failed = null;
            },
            .failed => state.failed = id,
            .cancelled => {},
        }
        return self.commit(state);
    }

    /// A channel change can drop a pending ID without touching the active one.
    pub fn discard(self: Store, id: Id) !State {
        const tx = try self.transaction();
        defer tx.deinit();
        var state = try self.load();
        if (!matches(state.pending, id)) return error.Stale;
        if (state.trial != null) return error.Busy;
        state.pending = null;
        return self.commit(state);
    }

    /// Explicit retry clears suppression before another candidate succeeds.
    pub fn retry(self: Store, id: Id) !State {
        const tx = try self.transaction();
        defer tx.deinit();
        var state = try self.load();
        if (!matches(state.failed, id)) return error.Stale;
        state.failed = null;
        return self.commit(state);
    }

    /// Take the exclusive usage lock under the transaction, then drop the
    /// transaction before walking an unreferenced (potentially large) tree.
    pub fn cleanup(self: Store) !void {
        // A cancelled worker still gets one nonblocking cleanup pass.
        var store = self;
        if (self.cancel != null and self.cancel.?.isCancelled() != 0) store.cancel = null;
        _ = try store.read();
        const root = try self.dir.openDir(io(), ".", dir_opts);
        defer root.close(io());
        var iter = root.iterate();
        while (try iter.next(io())) |entry| {
            if (entry.kind != .directory) continue;
            if (!std.mem.eql(u8, entry.name, staging) and !Id.slotName(entry.name)) continue;
            const target = try temporaryName();
            const exclusive = try store.retire(entry.name, &target) orelse continue;
            defer exclusive.deinit();
            try root.deleteTree(io(), &target);
        }
    }

    /// An unknown directory is never ours just because its name looks familiar.
    fn retire(self: Store, name: []const u8, target: []const u8) !?Lease {
        const tx = try self.transaction();
        defer tx.deinit();
        const state = try self.load();
        if (state.current) |id| if (std.mem.eql(u8, name, &id.name())) return null;
        if (state.pending) |id| if (std.mem.eql(u8, name, &id.name())) return null;
        const dir = self.dir.openDir(io(), name, dir_opts) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const lease = Lease.lock(dir.handle, c.LOCK.EX) catch |err| switch (err) {
            error.Busy => return null,
            else => return err,
        };
        var buf: [22]u8 = undefined;
        const marker = readSmall(dir, ".owned", &buf) catch "";
        const is_stage = std.mem.eql(u8, name, staging);
        if (!Id.slotName(marker) or (!is_stage and !std.mem.eql(u8, marker, name))) {
            lease.deinit();
            return null;
        }
        errdefer lease.deinit();
        try self.dir.renamePreserve(name, self.dir, target, io());
        if (c.fsync(self.dir.handle) != 0) return error.SyncFailed;
        return lease;
    }

    /// Stage against the currently active slot when no earlier selection was made.
    pub fn stage(self: Store, version: []const u8) !Stage {
        return self.stageFrom(version, (try self.read()).current);
    }

    /// Bind the selected upgrade to the current slot before reserving its generation.
    pub fn stageFrom(self: Store, version: []const u8, current: ?Id) !Stage {
        const tx = try self.transaction();
        defer tx.deinit();
        const state = try self.load();
        if (!std.meta.eql(state.current, current)) return error.Stale;
        if (state.pending != null) return error.Pending;
        if (state.failed) |failed| if (std.mem.eql(u8, failed.version(), version)) return error.FailedCandidate;
        const id = try Id.init(state.generation + 1, version);
        var fs: StatVfs = undefined;
        if (fstatvfs(self.dir.handle, &fs) != 0) return error.SpaceUnknown;
        try checkSpace(fs.available *| fs.fragment_size);
        // Only expose the shared staging name once ownership is durable.
        const temp = try temporaryName();
        try self.dir.createDir(io(), &temp, .fromMode(0o700));
        errdefer self.dir.deleteTree(io(), &temp) catch {};
        const dir = try self.dir.openDir(io(), &temp, dir_opts);
        const lease = try Lease.lock(dir.handle, c.LOCK.SH);
        errdefer lease.deinit();
        checkpoint(.stage_created);
        try writeNew(dir, ".owned", &id.name());
        try dir.createDir(io(), cache_name, .fromMode(0o700));
        const prefix = try std.fmt.allocPrintSentinel(allocator, "{s}/" ++ staging, .{self.base}, 0);
        errdefer allocator.free(prefix);
        const scratch = try std.fmt.allocPrintSentinel(allocator, "{s}/" ++ cache_name, .{prefix}, 0);
        errdefer allocator.free(scratch);
        if (c.fsync(dir.handle) != 0) return error.SyncFailed;
        self.dir.renamePreserve(&temp, self.dir, staging, io()) catch |err| switch (err) {
            error.PathAlreadyExists => return error.Busy,
            else => return err,
        };
        return .{ .id = id, .lease = lease, .prefix = prefix, .scratch = scratch };
    }

    /// Finish slow syncs outside the transaction, then recheck the generation.
    pub fn publish(self: Store, work: *Stage) !State {
        const dir: Dir = .{ .handle = work.lease.fd };
        try work.seal();
        const tx = try self.transaction();
        defer tx.deinit();
        var state = try self.load();
        if (state.generation + 1 != work.id.serial or state.pending != null) return error.Stale;
        const source = try self.dir.openDir(io(), staging, dir_opts);
        defer source.close(io());
        if ((try source.stat(io())).inode != (try dir.stat(io())).inode) return error.Stale;
        try checkSlot(source, work.id);
        if (work.cancel) |token| if (token.isCancelled() != 0) return error.Canceled;
        // A crash after the first rename must leave a valid record for orphan cleanup.
        if (state.generation == 0) _ = try self.persist(state);
        try self.dir.renamePreserve(staging, self.dir, &work.id.name(), io());
        if (c.fsync(self.dir.handle) != 0) return error.SyncFailed;
        checkpoint(.slot_renamed);
        state.pending = work.id;
        return self.commit(state);
    }

    /// The returned absolute prefix belongs to gpa. Keep a use lease while running.
    pub fn path(self: Store, gpa: std.mem.Allocator, id: Id) ![:0]u8 {
        return std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.base, id.name() }, 0);
    }

    /// Advance the generation on each change of references.
    fn commit(self: Store, old: State) !State {
        var state = old;
        if (state.generation == std.math.maxInt(u64) - 1) return error.GenerationExhausted;
        state.generation += 1;
        return self.persist(state);
    }

    /// The directory sync commits the replacement, even after a power loss.
    fn persist(self: Store, state: State) !State {
        const data = try std.json.Stringify.valueAlloc(allocator, state, .{});
        defer allocator.free(data);
        var file = try self.dir.createFileAtomic(io(), "state.json", .{ .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(io());
        try file.file.writeStreamingAll(io(), data);
        try file.file.sync(io());
        checkpoint(.state_synced);
        try file.replace(io());
        checkpoint(.state_renamed);
        if (c.fsync(self.dir.handle) != 0) {
            const observed = self.load() catch return error.CommitUncertain;
            if (!std.meta.eql(observed, state) or c.fsync(self.dir.handle) != 0) return error.CommitUncertain;
        }
        return state;
    }

    /// Release this handle independently of any live leases.
    pub fn deinit(self: Store) void {
        allocator.free(self.base);
        self.dir.close(io());
    }

    /// One actual dsh-home owner, even when starting the baseline.
    pub fn home(self: Store) !Lease {
        return Lease.home(self.dir, io());
    }

    /// Each operation reloads state only after the transaction lock is held.
    fn transaction(self: Store) !Lease {
        return Lease.transaction(self.dir, io(), self.cancel, true);
    }

    /// Return seconds to wait, or record an attempt and return zero when due.
    pub fn due(self: Store, now: i64, force: bool) !i64 {
        const tx = try self.transaction();
        defer tx.deinit();
        _ = try self.load();
        var buf: [48]u8 = undefined;
        const data = readSmall(self.dir, "last-check", &buf) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        const last = std.fmt.parseInt(i64, data, 10) catch -1;
        if (!force and last >= 0 and now >= last and now - last < 86400) return 86400 - (now - last);
        var file = try self.dir.createFileAtomic(io(), "last-check", .{ .replace = true, .permissions = .fromMode(0o600) });
        defer file.deinit(io());
        try file.file.writeStreamingAll(io(), try std.fmt.bufPrint(&buf, "{d}", .{now}));
        try file.replace(io());
        return 0;
    }

    /// Read a coherent state snapshot without attempting recovery.
    pub fn read(self: Store) !State {
        const tx = try self.transaction();
        defer tx.deinit();
        return self.load();
    }

    /// Missing metadata must not turn existing installations into disposable orphans.
    fn initialState(dir: Dir) !State {
        var iter = dir.iterate();
        while (try iter.next(io())) |entry| {
            if (Id.slotName(entry.name)) return error.CorruptState;
        }
        return .initial;
    }

    /// A startup snapshot never authorizes a launch or mutation on its own.
    fn readState(dir: Dir) !State {
        var buf: [4096]u8 = undefined;
        const data = readSmall(dir, "state.json", &buf) catch |err| switch (err) {
            error.FileNotFound => return initialState(dir),
            else => return err,
        };
        const parsed = std.json.parseFromSlice(State, allocator, data, .{}) catch return error.CorruptState;
        defer parsed.deinit();
        if (parsed.value.format != 1) return error.UnknownFormat;
        return parsed.value;
    }

    /// Validate live references before permitting any mutation, especially cleanup.
    fn load(self: Store) !State {
        const state = try readState(self.dir);
        if (state.generation == std.math.maxInt(u64)) return error.CorruptState;
        if (state.trial) |id| if (!matches(state.pending, id)) return error.CorruptState;
        const refs = [_]?Id{ state.current, state.pending, state.failed };
        for (refs, 0..) |item, index| {
            const id = item orelse continue;
            const valid = Id.init(id.serial, id.version()) catch return error.CorruptState;
            if (!std.meta.eql(id, valid) or id.serial == 0 or id.serial > state.generation) return error.CorruptState;
            for (refs[0..index]) |prev| if (prev != null and prev.?.serial == id.serial) return error.CorruptState;
            if (matches(state.failed, id)) continue;
            const dir = self.dir.openDir(io(), &id.name(), dir_opts) catch return error.CorruptState;
            defer dir.close(io());
            checkSlot(dir, id) catch return error.CorruptState;
        }
        return state;
    }
};

/// Bound metadata reads and avoid blocking on special files.
fn readSmall(dir: Dir, name: [:0]const u8, buf: []u8) ![]const u8 {
    const fd = c.openat(dir.handle, name.ptr, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true });
    if (fd < 0) return switch (std.posix.errno(fd)) {
        .NOENT => error.FileNotFound,
        .LOOP, .NXIO => error.InvalidFile,
        else => error.OpenFailed,
    };
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io());
    const stat = try file.stat(io());
    // An atomic state replacement can unlink the previous snapshot after open.
    if (stat.kind != .file or stat.size >= buf.len or stat.nlink > 1) return error.InvalidFile;
    if (stat.nlink == 0 and !std.mem.eql(u8, name, "state.json")) return error.InvalidFile;
    return buf[0..try file.readPositionalAll(io(), buf, 0)];
}

/// Open a private store next to the test's untouched baseline.
fn openTestStore(dir: std.Io.Dir) !Store {
    const parent = try dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(parent);
    const base = try std.fmt.allocPrint(testing.allocator, "{s}/runtime-updates", .{parent});
    defer testing.allocator.free(base);
    return Store.open(base);
}

/// Temporary store with an independent directory for each test.
pub const TestStore = struct {
    /// Root removed after the store closes.
    tmp: testing.TmpDir,
    /// Store under the temporary root.
    store: Store,

    /// Open an empty store and clean up if creation fails.
    pub fn init() !TestStore {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .store = try openTestStore(tmp.dir) };
    }

    /// Release the store before removing its files.
    pub fn deinit(self: *TestStore) void {
        self.store.deinit();
        self.tmp.cleanup();
    }
};

test "missing metadata protects current and pending until the transaction is restored" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const current = try prepareFixture(store, "1.0.0");
    _ = try store.begin(current);
    _ = try store.finish(current, .success);
    const pending = try prepareFixture(store, "1.1.0");
    try store.dir.renamePreserve("state.json", store.dir, "saved", io());
    try testing.expectError(error.CorruptState, store.cleanup());
    try testing.expectError(error.CorruptState, store.stage("1.2.0"));
    try store.dir.renamePreserve("saved", store.dir, "state.json", io());
    const restored = try store.read();
    try testing.expectEqual(current, restored.current.?);
    try testing.expectEqual(pending, restored.pending.?);
}

test "due waits 24 hours and restarts the interval after a forced check or clock rollback" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const start = 100_000;
    const day = 24 * 60 * 60;
    try testing.expectEqual(0, try store.due(start, false));
    try testing.expectEqual(1, try store.due(start + day - 1, false));
    try testing.expectEqual(0, try store.due(start + day, false));
    try testing.expectEqual(day - 10, try store.due(start + day + 10, false));
    try testing.expectEqual(0, try store.due(start + day + 10, true));
    try testing.expectEqual(day - 1, try store.due(start + day + 11, false));
    try testing.expectEqual(0, try store.due(start, false));
    try testing.expectEqual(day, try store.due(start, false));
}

test "baseline needs no update and only one owner may start with the real home" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    try fixture.tmp.dir.symLink(testing.io, "/missing/read-only/runtime", "runtime", .{});
    try testing.expectEqual(State.initial, try store.read());
    const home = try store.home();
    defer home.deinit();
    try testing.expectError(error.Busy, store.home());
    try testing.expect(c.fcntl(home.fd, c.F.GETFD) & c.FD_CLOEXEC != 0);
}

/// Stand-in for the installer, with a real npm prefix and temporary cache.
fn installFixture(store: Store, version: []const u8) !Stage {
    const stage = try store.stage(version);
    errdefer stage.deinit();
    const dir: Dir = .{ .handle = stage.lease.fd };
    const pkg = "node_modules/@deepseek-ai/dsh";
    try dir.createDirPath(testing.io, pkg ++ "/lib");
    try writeNew(dir, pkg ++ "/lib/bin.js", "dsh");
    var buf: [160]u8 = undefined;
    try writeNew(dir, pkg ++ "/package.json", try std.fmt.bufPrint(&buf, "{{\"name\":\"@deepseek-ai/dsh\",\"version\":\"{s}\"}}", .{version}));
    return stage;
}

test "publish persists only a complete pending prefix and excludes the temporary cache" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    var stage = try installFixture(store, "1.2.3-rc.4");
    defer stage.deinit();
    try stage.checkBudget();
    try testing.expectError(error.Busy, store.stage("1.2.4"));
    _ = try store.publish(&stage);
    const next = try openTestStore(fixture.tmp.dir);
    defer next.deinit();
    const state = try next.read();
    try testing.expect(state.current == null);
    const id = state.pending.?;
    try testing.expectEqualStrings("1.2.3-rc.4", id.version());
    try testing.expectError(error.Pending, next.stage("1.2.4"));
    const prefix = try next.path(testing.allocator, id);
    defer testing.allocator.free(prefix);
    const dir = try Dir.openDirAbsolute(testing.io, prefix, .{});
    defer dir.close(testing.io);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("1.2.3-rc.4", try dir.readFile(testing.io, ".complete", &buf));
    try testing.expectError(error.FileNotFound, dir.access(testing.io, ".cache", .{}));
}

/// Publish a test candidate and release its staging lease.
pub fn prepareFixture(store: Store, version: []const u8) !Id {
    var stage = try installFixture(store, version);
    defer stage.deinit();
    return (try store.publish(&stage)).pending.?;
}

test "trial cancellation preserves pending and only success advances current" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const home = try store.home();
    defer home.deinit();
    const id = try prepareFixture(store, "1.0.0");
    const usage = try store.use(id);
    defer usage.deinit();
    const intent = try store.begin(id);
    try testing.expectEqual(id, intent.trial.?);
    try testing.expectError(error.Busy, store.discard(id));
    const cancelled = try store.finish(id, .cancelled);
    try testing.expect(cancelled.current == null and cancelled.trial == null and cancelled.failed == null);
    try testing.expectEqual(id, cancelled.pending.?);
    _ = try store.begin(id);
    const active = try store.finish(id, .success);
    try testing.expectEqual(id, active.current.?);
    try testing.expect(active.pending == null and active.trial == null);
    try testing.expectError(error.Stale, store.finish(id, .failed));
    try testing.expectEqual(active, try store.recover());
    try testing.expectError(error.Stale, store.stageFrom("1.1.0", null));
    try testing.expectError(error.Stale, store.stageFrom("1.1.0", try Id.init(id.serial + 1, id.version())));
}

test "success clears suppression of an older failed candidate" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const failed = try prepareFixture(store, "1.0.0");
    _ = try store.begin(failed);
    _ = try store.finish(failed, .failed);
    const next = try prepareFixture(store, "1.1.0");
    try testing.expectEqual(failed, (try store.begin(next)).failed.?);
    _ = try store.finish(next, .success);
    try testing.expect((try store.read()).failed == null);
}

test "interrupted trial waits for surviving users then marks only that candidate failed" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const home = try store.home();
    defer home.deinit();
    const current = try prepareFixture(store, "1.0.0");
    _ = try store.begin(current);
    _ = try store.finish(current, .success);
    const candidate = try prepareFixture(store, "1.1.0-rc.1");
    const intent = try store.begin(candidate);
    const reopened = try openTestStore(fixture.tmp.dir);
    defer reopened.deinit();
    {
        const usage = try store.use(candidate);
        defer usage.deinit();
        try testing.expectError(error.Busy, reopened.recover());
        try testing.expectEqual(intent, try reopened.read());
    }
    const rolled_back = try reopened.recover();
    try testing.expectEqual(current, rolled_back.current.?);
    try testing.expect(rolled_back.pending == null and rolled_back.trial == null);
    try testing.expectEqual(candidate, rolled_back.failed.?);
    try testing.expectError(error.FailedCandidate, reopened.stage(candidate.version()));
    try testing.expectError(error.Stale, reopened.retry(current));
    _ = try reopened.retry(candidate);
    const replacement = try prepareFixture(reopened, candidate.version());
    try testing.expect(replacement.serial > candidate.serial);
    try testing.expectError(error.Stale, reopened.begin(candidate));
    try testing.expectError(error.Stale, reopened.discard(candidate));
    const discarded = try reopened.discard(replacement);
    try testing.expect(discarded.pending == null and discarded.failed == null);
    try testing.expectEqual(current, discarded.current.?);
}

test "cleanup preserves referenced, busy and unknown prefixes, even on a corrupt transaction" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    try store.dir.createDir(testing.io, "slot-0000000000000000", .default_dir);
    const current = try prepareFixture(store, "1.0.0");
    _ = try store.begin(current);
    _ = try store.finish(current, .success);
    const pending = try prepareFixture(store, "1.1.0");
    try store.cleanup();
    try store.dir.access(testing.io, &current.name(), .{});
    try store.dir.access(testing.io, &pending.name(), .{});
    {
        const lease = try store.use(current);
        defer lease.deinit();
        _ = try store.begin(pending);
        _ = try store.finish(pending, .success);
        try store.cleanup();
        try store.dir.access(testing.io, &current.name(), .{});
    }
    try store.cleanup();
    try testing.expectError(error.FileNotFound, store.dir.access(testing.io, &current.name(), .{}));
    try store.dir.access(testing.io, "slot-0000000000000000", .{});
    try store.dir.createDir(testing.io, staging, .default_dir);
    try store.cleanup();
    try testing.expectError(error.Busy, store.stage("1.2.0"));
    try store.dir.deleteDir(testing.io, staging);
    {
        const stage = try store.stage("1.2.0");
        defer stage.deinit();
        try store.cleanup();
        try store.dir.access(testing.io, staging, .{});
    }
    try store.dir.writeFile(testing.io, .{ .sub_path = "state.json", .data = "{" });
    try testing.expectError(error.CorruptState, store.cleanup());
    try testing.expectError(error.CorruptState, store.stage("1.2.0"));
    try store.dir.access(testing.io, staging, .{});
    try store.dir.access(testing.io, &pending.name(), .{});
    try store.dir.writeFile(testing.io, .{ .sub_path = "state.json", .data =
        \\{"format":2,"generation":1,"current":null,"pending":null,"trial":null,"failed":null}
    });
    try testing.expectError(error.UnknownFormat, store.cleanup());
    try testing.expectError(error.UnknownFormat, store.discard(pending));
    try store.dir.access(testing.io, staging, .{});
}

test "interrupted publication and cleanup allow republishing or leave a usable pending slot" {
    for ([_]bool{ false, true }) |first| {
        for (std.enums.values(Cut)) |point| try interruptPublication(point, first);
    }
}

/// Exercise the initial state write as well as replacement of a live version.
fn interruptPublication(point: Cut, first: bool) !void {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    var before: State = .initial;
    if (!first) {
        const current = try prepareFixture(store, "1.0.0");
        _ = try store.begin(current);
        before = try store.finish(current, .success);
    }
    const child = c.fork();
    if (child == 0) {
        interruption = point;
        _ = prepareFixture(store, "1.1.0") catch c._exit(1);
        c._exit(2);
    }
    try testing.expect(child > 0);
    var status: c_int = undefined;
    try testing.expect(c.waitpid(child, &status, 0) == child and status == 0);
    const next = try openTestStore(fixture.tmp.dir);
    defer next.deinit();
    const state = try next.recover();
    try testing.expectEqual(before.current, state.current);
    if (point == .slot_synced or point == .slot_renamed) {
        // Interrupt cleanup after it removes the ownership marker.
        const orphan = try Id.init(before.generation + 1, "1.1.0");
        const name = if (point == .slot_synced) staging else &orphan.name();
        const retired = (try next.retire(name, &try temporaryName())).?;
        defer retired.deinit();
        const dir: Dir = .{ .handle = retired.fd };
        try dir.deleteFile(io(), ".owned");
    }
    try next.cleanup();
    if (point == .state_renamed and !first) {
        const usage = try next.use(state.pending.?);
        usage.deinit();
    } else {
        try testing.expectEqual(before, state);
        try testing.expectEqual(before.generation + 1, (try prepareFixture(next, "1.1.0")).serial);
    }
}

test "free space includes cache and both sparse-file size limits apply independently" {
    try testing.expectError(error.NoSpaceLeft, checkSpace(candidate_limit + cache_limit - 1));
    try checkSpace(candidate_limit + cache_limit);
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    var stage = try installFixture(store, "1.2.3");
    defer stage.deinit();
    const dir: Dir = .{ .handle = stage.lease.fd };
    const cache = try dir.createFile(testing.io, ".cache/oversize", .{});
    defer cache.close(testing.io);
    try cache.setLength(testing.io, cache_limit + 1);
    try testing.expectError(error.BudgetExceeded, stage.checkBudget());
    try cache.setLength(testing.io, 0);
    const content = try dir.createFile(testing.io, "oversize", .{});
    defer content.close(testing.io);
    try content.setLength(testing.io, candidate_limit + 1);
    try testing.expectError(error.BudgetExceeded, store.publish(&stage));
    try testing.expectEqual(State.initial, try store.read());
}

test "read-only baseline and symlink targets stay untouched during publication and cleanup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(testing.io, "runtime", .fromMode(0o500));
    const baseline = try tmp.dir.openDir(testing.io, "runtime", dir_opts);
    defer baseline.close(testing.io);
    const before = try baseline.stat(testing.io);
    try tmp.dir.symLink(testing.io, "runtime", "runtime-updates", .{});
    try testing.expectError(error.NotDir, openTestStore(tmp.dir));
    try tmp.dir.deleteFile(testing.io, "runtime-updates");
    const store = try openTestStore(tmp.dir);
    defer store.deinit();
    {
        var stage = try installFixture(store, "1.2.3");
        defer stage.deinit();
        try store.dir.symLink(testing.io, "../../runtime", staging ++ "/escape", .{});
        try testing.expectError(error.InvalidFile, store.publish(&stage));
    }
    try store.cleanup();
    _ = try prepareFixture(store, "1.2.3");
    try testing.expectEqual(before.permissions, (try baseline.stat(testing.io)).permissions);
    var iter = baseline.iterate();
    try testing.expect(try iter.next(testing.io) == null);
}

test "stale generation prevents publication after a concurrent retry" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const candidate = try prepareFixture(store, "1.0.0");
    _ = try store.begin(candidate);
    _ = try store.finish(candidate, .failed);
    var staged = try installFixture(store, "1.1.0");
    defer staged.deinit();
    const changed = try store.retry(candidate);
    try testing.expectError(error.Stale, store.publish(&staged));
    try testing.expectEqual(changed, try store.read());
}

test "transaction contention leaves the same sealed stage retryable without leaking the lock" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    var stage = try installFixture(store, "1.2.3");
    defer stage.deinit();
    {
        const tx = try store.transaction();
        defer tx.deinit();
        try testing.expect(c.fcntl(tx.fd, c.F.GETFD) & c.FD_CLOEXEC != 0);
        try testing.expect(c.fcntl(stage.lease.fd, c.F.GETFD) & c.FD_CLOEXEC != 0);
        try testing.expectError(error.Busy, store.publish(&stage));
        try testing.expectError(error.Busy, store.read());
    }
    try testing.expectEqual(stage.id, (try store.publish(&stage)).pending.?);
}

test "publication rejects a forged ownership marker" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    var stage = try installFixture(store, "1.2.3");
    defer stage.deinit();
    try store.dir.writeFile(testing.io, .{ .sub_path = staging ++ "/.owned", .data = "foreign" });
    try testing.expectError(error.InvalidSlot, store.publish(&stage));
    try testing.expectEqual(State.initial, try store.read());
}

test "an inconsistent state reference cannot authorize cleanup of the last good slot" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const original = try prepareFixture(store, "1.2.3");
    _ = try store.begin(original);
    var state = try store.finish(original, .success);
    state.current.?.serial += 1;
    const data = try std.json.Stringify.valueAlloc(testing.allocator, state, .{});
    defer testing.allocator.free(data);
    try store.dir.writeFile(testing.io, .{ .sub_path = "state.json", .data = data });
    try testing.expectError(error.CorruptState, store.cleanup());
    try testing.expectError(error.CorruptState, store.stage("1.2.4"));
    try store.dir.access(testing.io, &original.name(), .{});
}

test "cancelled staging cannot seal or publish a candidate" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    var stage = try installFixture(fixture.store, "1.2.3");
    defer stage.deinit();
    stage.cancel = cancel;
    cancel.cancel();
    try testing.expectError(error.Canceled, stage.seal());
    try testing.expect(!stage.sealed);
    stage.cancel = null;
    try stage.seal();
    stage.cancel = cancel;
    try testing.expectError(error.Canceled, fixture.store.publish(&stage));
    try testing.expect((try fixture.store.read()).pending == null);
}

test "cancelled trial survives a busy root without masking a later interrupted trial" {
    var fixture = try TestStore.init();
    defer fixture.deinit();
    const store = fixture.store;
    const id = try prepareFixture(store, "1.0.0");
    _ = try store.begin(id);
    {
        const tx = try store.transaction();
        defer tx.deinit();
        try testing.expectError(error.Busy, store.finish(id, .cancelled));
    }
    const next = try openTestStore(fixture.tmp.dir);
    defer next.deinit();
    const state = try next.recover();
    try testing.expect(state.failed == null and state.trial == null);
    try testing.expectEqual(id, state.pending.?);
    _ = try next.begin(id);
    try testing.expectEqual(id, (try next.recover()).failed.?);
}
