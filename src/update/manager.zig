//! Main-loop ownership of the built-in updater, its preferences and its single worker.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const options = @import("build_options");
const soup = @import("soup_abi");
const settings = @import("../preferences/settings.zig");
const builtin = @import("../connect/builtin_dsh.zig");
const i18n = @import("../i18n.zig");
const catalog = @import("catalog.zig");
const slots = @import("slots.zig");
const installer = @import("installer.zig");
const launch = @import("launch.zig");
const matrix = @import("matrix.zig");
const matrix_verify = @import("matrix_verify.zig");
const alloc = std.heap.page_allocator;
const day = 86400;

/// A subscriber to main-loop changes in updater state.
const Observer = struct {
    /// Borrowed until the subscriber unregisters.
    context: *anyopaque,
    /// Called when the subscriber should read a new snapshot.
    notify: *const fn (*anyopaque) void,
};
var observers: std.ArrayList(Observer) = .empty;
var config: ?*const settings.Store = null;
var frozen: ?slots.Id = null;
var pending: ?slots.Id = null;
var generation: ?u64 = 0;
var current: [97:0]u8 = @splat(0);
var fallback_message: [1024]u8 = undefined;
var status: [:0]const u8 = "";
var running = false;
var visible = false;
var timer: c_uint = 0;
var worker: ?*Work = null;
var launching = false;
// A cooldown lookup after reconnect is not a new check result.
var last_result: ?[:0]const u8 = null;
var explicit: ?slots.Id = null;
var verifying = false;
var restart: ?*const fn () void = null;
var reschedule = false;

/// Freeze the pending identity once, before any web view can trigger installation.
pub fn init(store: *const settings.Store, action: *const fn () void) void {
    if (!store.updatesSupported()) return;
    config = store;
    restart = action;
    if (!builtin.isInstalled(alloc)) return;
    const root = launch.storePath() catch return;
    defer alloc.free(root);
    // The launch worker will validate this ID again under the transaction lock.
    frozen = slots.Store.startupPending(root) catch null;
}

/// Register a callback for subsequent state changes.
pub fn subscribe(context: *anyopaque, notify: *const fn (*anyopaque) void) void {
    observers.append(alloc, .{ .context = context, .notify = notify }) catch return;
}

/// Remove the first subscription for this context before it is destroyed.
pub fn unsubscribe(context: *anyopaque) void {
    for (observers.items, 0..) |observer, index| {
        if (observer.context != context) continue;
        _ = observers.orderedRemove(index);
        if (observers.items.len == 0) observers.clearAndFree(alloc);
        return;
    }
}

/// Notify subscribers synchronously on the main loop.
fn refresh() void {
    for (observers.items) |observer| observer.notify(observer.context);
}

/// A borrowed view valid until the next main-loop change.
pub const Snapshot = struct {
    /// The selected service supports updates and has a known version.
    visible: bool,
    /// A launch, activation or update is in progress.
    busy: bool,
    /// Activation would restart a live built-in service.
    running: bool,
    /// Last successfully launched built-in version.
    current: [:0]const u8,
    /// Complete identity of the verified slot awaiting activation.
    pending: ?slots.Id,
    /// Localized progress or result message.
    status: [:0]const u8,
};

/// A pending version must satisfy both the update channel and the local matrix row.
fn eligiblePending() ?slots.Id {
    const id = pending orelse return null;
    if (config) |prefs| {
        if (!catalog.channelAllows(prefs.readUpdateChannel(), id.version())) return null;
    }
    if (!matrixAllowed(id.version())) return null;
    return id;
}

/// Optional matrix view injected by unit tests before hitting the filesystem cache.
var test_matrix_view: ?*const matrix.Matrix = null;

/// Builds a verified in-memory matrix whose client row lists `version` (plus baseline).
fn testMatrixWithVersions(version: []const u8) !matrix.Matrix {
    const json = try std.fmt.allocPrint(alloc, "{{\"schema\":1,\"updated_at\":\"2026-01-01T00:00:00Z\",\"clients\":[{{\"client\":\"{s}\",\"recommended\":\"{s}\",\"dsh\":[{{\"version\":\"{s}\",\"channel\":\"stable\",\"tested_at\":\"2026-01-01T00:00:00Z\"}}]}}]}}", .{ options.version, version, version });
    defer alloc.free(json);
    return matrix.parseOwned(alloc, json, .snapshot, true) orelse error.TestUnexpectedResult;
}

/// Whether `version` belongs to the current client's local matrix row.
fn matrixAllowed(version: []const u8) bool {
    if (std.mem.eql(u8, version, options.dsh_baseline)) return true;
    if (test_matrix_view) |view| {
        const row = view.findRow(options.version) orelse return false;
        return matrix_verify.rowHasVersion(row, version);
    }
    var view = matrix.loadLocal(alloc) orelse return false;
    defer view.deinit();
    const row = view.findRow(options.version) orelse return false;
    return matrix_verify.rowHasVersion(row, version);
}

/// Expose the update controls only once a built-in version is known.
pub fn snapshot() Snapshot {
    return .{
        .visible = visible and config != null and current[0] != 0,
        .running = running,
        .busy = worker != null or launching or explicit != null or verifying,
        .current = std.mem.sliceTo(&current, 0),
        .pending = eligiblePending(),
        .status = status,
    };
}

/// Track whether the selected service is the built-in runtime.
pub fn selected(is_builtin: bool) void {
    visible = is_builtin;
    refresh();
}

/// Keep a restart from joining a probe of the child it would retire.
pub fn verifyingBuiltin(active: bool) void {
    verifying = active;
    refresh();
}

/// A confirmed restart must launch only the slot the user saw.
pub fn beginLaunch(cancel: *gio.Cancellable) launch.Request {
    launching = true;
    const request = launch.Request{ .candidate = explicit orelse frozen, .explicit = explicit != null, .cancel = cancel };
    refresh();
    return request;
}

/// Offline checks can finish while a reconnect still holds an older snapshot.
fn observe(report: ?slots.State, damaged: bool) void {
    defer if (!launching and worker == null) {
        generation = 0;
    };
    if (damaged) {
        // Discard activation rights and ignore any overlapping snapshot until a fresh read.
        generation = null;
        pending = null;
        frozen = null;
        return;
    }
    const state = report orelse return;
    if (state.generation < (generation orelse return)) return;
    generation = state.generation;
    pending = state.pending;
}

/// Publish the launch report and resume checks after a healthy start.
pub fn endLaunch(request: launch.Request, success: bool) void {
    launching = false;
    if (request.attempted) frozen = null;
    explicit = null;
    if (request.previous_error) |err| status = fallbackText(request.candidate_error, err);
    if (config == null) return;
    running = success;
    if (success) current = request.current;
    observe(request.state, request.damaged);
    if (pending != null or request.candidate_error != null or request.damaged) last_result = null;
    if (request.previous_error != null) return refresh();
    status = launchText(request, success);
    refresh();
    if (success and !request.damaged and (pending != null or config.?.readAutoUpdate())) schedule(false);
}

/// A historical rollback must not replace a more recent check or its progress.
fn launchText(request: launch.Request, success: bool) [:0]const u8 {
    if (!success) return i18n._("Could not start built-in dsh.");
    if (request.damaged) return i18n._("Update data is damaged. Using the bundled version.");
    if (worker != null) return status;
    if (last_result) |text| return text;
    if (request.fallback) return i18n._("The update failed. Reverted to the previous version.");
    return idleText();
}

/// Suspend automatic checks while the built-in service is stopped.
pub fn stopped() void {
    running = false;
    stopTimer();
    if (worker) |work| work.cancel.cancel();
    refresh();
}

/// Detach settings and cancel update checks. Connection jobs own launch cancellation.
pub fn shutdown() void {
    config = null;
    restart = null;
    reschedule = false;
    stopped();
}

/// Reapply update preferences after any active worker stops.
pub fn changed() void {
    if (config == null) return;
    last_result = null;
    stopTimer();
    if (worker) |work| {
        reschedule = true;
        work.cancel.cancel();
    } else schedule(false);
}

/// Request an immediate check when the built-in service is selected and idle.
pub fn retry() void {
    if (!snapshot().busy and visible) schedule(true);
}

/// Request a restart with the pending slot after user confirmation.
pub fn activate(confirmed: slots.Id) void {
    const action = restart orelse return;
    const state = snapshot();
    if (state.busy or !visible or !std.meta.eql(confirmed, state.pending orelse return)) return;
    explicit = confirmed;
    action();
    // beginLaunch consumes the ID synchronously, even if spawning the worker fails.
    explicit = null;
}

/// Remove the scheduled check and clear its source ID.
fn stopTimer() void {
    if (timer != 0) _ = glib.Source.remove(timer);
    timer = 0;
}

/// Resume automatic checks when the one-shot timer fires.
fn wake(_: ?*anyopaque) callconv(.c) void {
    timer = 0;
    schedule(false);
}

/// Describe whether the pending version will activate on startup.
fn readyText() [:0]const u8 {
    return if (config.?.readAutoUpdate()) i18n._("Ready for the next application start.") else i18n._("Ready. Automatic activation is paused.");
}

/// An enabled updater waits for a live service before checking automatically.
fn idleText() [:0]const u8 {
    if (eligiblePending() != null) return readyText();
    if (!config.?.readAutoUpdate()) return i18n._("Automatic updates are off.");
    return if (running) i18n._("Checking for updates…") else i18n._("Waiting for built-in dsh to start.");
}

/// One worker holds the application until npm and cleanup have stopped.
fn schedule(force: bool) void {
    const store = config orelse return;
    if (launching or worker != null or current[0] == 0) return;
    stopTimer();
    const channel = store.readUpdateChannel();
    const check = force or (running and store.readAutoUpdate());
    const discard = pending != null and eligiblePending() == null;
    if (!discard and (!check or pending != null)) {
        status = idleText();
        return refresh();
    }
    const work = alloc.create(Work) catch return;
    work.* = .{ .cancel = gio.Cancellable.new(), .channel = channel, .force = force, .check = check };
    worker = work;
    if (gio.Application.getDefault()) |app| app.hold();
    const thread = std.Thread.spawn(.{}, run, .{work}) catch {
        work.failure = error.SpawnFailed;
        return finish(work);
    };
    thread.detach();
    refresh();
}

/// Inputs and results shared across one worker dispatch.
const Work = struct {
    /// Cancellation signal shared with the main loop.
    cancel: *gio.Cancellable,
    /// Update channel string (`"stable"`, `"rc"`, or `"development"`), statically allocated.
    channel: []const u8,
    /// Whether the compatibility matrix cache/snapshot is older than 24 hours.
    matrix_stale: bool = false,
    /// Whether the running client version is absent from the matrix.
    unverified_client: bool = false,
    /// A manual retry bypasses the daily check interval.
    force: bool,
    /// Allow a registry check after reconciling the pending slot.
    check: bool,
    /// Most recent state observed by this check.
    state: ?slots.State = null,
    /// Wall clock sampled with the timestamp passed to Store.due, in microseconds.
    started: ?i64 = null,
    /// Positive only when an automatic check was skipped.
    cooldown: i64 = 0,
    /// Thread startup or preparation error for the main loop.
    failure: ?anyerror = null,
    /// A previous failure still blocks automatic retry of that candidate.
    suppressed: bool = false,
};

/// Prepare the update off the main loop and post the result back to it.
fn run(work: *Work) void {
    prepare(work) catch |err| {
        work.failure = err;
    };
    _ = glib.idleAddOnce(&finish, work);
}

/// Show registry progress on the main loop.
fn checking(_: ?*anyopaque) callconv(.c) void {
    if (config == null) return;
    status = i18n._("Checking for updates…");
    refresh();
}

/// Show installation progress on the main loop.
fn downloading(_: ?*anyopaque) callconv(.c) void {
    if (config == null) return;
    status = i18n._("Downloading and verifying the update…");
    refresh();
}

/// Use npm in production and require a loopback fixture in end-to-end tests.
fn registry() ![:0]const u8 {
    if (!options.e2e) return "https://registry.npmjs.org/@deepseek-ai%2fdsh";
    const url = std.mem.span(glib.getenv("DSH_ADW_TEST_REGISTRY") orelse return error.NoFixture);
    if (!std.mem.startsWith(u8, url, "http://127.0.0.1:")) return error.NoFixture;
    return url;
}

/// Drops a persisted pending slot that no longer passes matrix or channel policy.
fn reconcilePending(disk: slots.Store, initial: slots.State, row: ?matrix_verify.ClientRow, channel: []const u8) !slots.State {
    var state = initial;
    if (state.trial != null) return state;
    const id = state.pending orelse return state;
    const ver = id.version();
    const allowed = if (row) |r| matrix_verify.rowHasVersion(r, ver) and catalog.channelAllows(channel, ver) else false;
    if (!allowed) state = try disk.discard(id);
    return state;
}

/// Reconcile pending state and stage a verified update when a check is due.
fn prepare(work: *Work) !void {
    work.matrix_stale = true;
    work.unverified_client = false;
    if (work.cancel.isCancelled() != 0) return error.Canceled;
    _ = matrix.refreshIfStale(alloc);
    var view_opt = matrix.loadLocal(alloc);
    defer if (view_opt) |*v| v.deinit();
    if (view_opt) |*v| work.matrix_stale = !v.fresh;
    const disk = try launch.openStore(work.cancel);
    defer disk.deinit();
    defer disk.cleanup() catch {};
    var state = try disk.recover();
    const row = if (view_opt) |*v| v.findRow(options.version) else null;
    state = try reconcilePending(disk, state, row, work.channel);
    work.state = state;
    if (row == null) {
        work.unverified_client = true;
        return;
    }
    const started = glib.getRealTime();
    work.started = started;
    work.cooldown = try disk.due(@divTrunc(started, 1_000_000), work.force);
    if (work.cooldown > 0) return;
    if (state.failed) |fid| {
        if (work.force) {
            state = try disk.retry(fid);
            work.state = state;
        }
    }
    if (state.pending != null or !work.check) return;
    const cur_ver = if (state.current) |c| c.version() else options.dsh_baseline;
    const current_ok = state.current == null or matrix_verify.rowHasVersion(row.?, cur_ver) or std.mem.eql(u8, cur_ver, options.dsh_baseline);
    const picked = matrix_verify.pickVersion(row.?, work.channel, cur_ver, !current_ok) orelse return;
    const target: []const u8 = if (std.mem.eql(u8, picked, options.dsh_baseline)) return else picked;
    if (state.failed) |fid| {
        if (std.mem.eql(u8, fid.version(), target)) {
            work.suppressed = true;
            return;
        }
    }
    _ = glib.idleAddOnce(&checking, null);
    const response = try soup.get(alloc, try registry(), .{
        .timeout_ms = 10_000,
        .max_bytes = catalog.metadata_limit,
        .cancel = work.cancel,
        .accept = "application/vnd.npm.install-v1+json",
        .direct = options.e2e,
    });
    defer response.deinit(alloc);
    if (response.status != 200) return error.NetworkFailed;
    const candidate = (try catalog.findExact(alloc, response.body, target)) orelse return error.InvalidMetadata;
    defer candidate.deinit(alloc);
    if (work.cancel.isCancelled() != 0) return error.Canceled;
    _ = glib.idleAddOnce(&downloading, null);
    try disk.cleanup();
    if (work.cancel.isCancelled() != 0) return error.Canceled;
    state = try disk.read();
    work.state = state;
    const active = state.current;
    var paths = try builtin.runtime(alloc);
    defer paths.deinit(alloc);
    var stage = try disk.stageFrom(candidate.version, active);
    stage.cancel = work.cancel;
    defer stage.deinit();
    try installer.install(alloc, candidate, .{ .node = paths.node, .staging = stage.path(), .usage_fd = stage.lease.fd, .cancellable = work.cancel });
    try stage.seal();
    var prefs = try settings.Store.open();
    defer prefs.deinit();
    if (!publishAllowed(work, &prefs, candidate.version)) return error.Canceled;
    work.state = try disk.publish(&stage);
}

/// Re-validates policy and matrix membership right before publishing the stage.
fn publishAllowed(work: *Work, prefs: *const settings.Store, version: []const u8) bool {
    if (work.cancel.isCancelled() != 0 or !prefs.updatesSupported()) return false;
    if (!work.force and !prefs.readAutoUpdate()) return false;
    if (!std.mem.eql(u8, prefs.readUpdateChannel(), work.channel)) return false;
    var fresh = matrix.loadLocal(alloc) orelse return false;
    defer fresh.deinit();
    const row = fresh.findRow(options.version) orelse return false;
    return matrix_verify.rowHasVersion(row, version);
}

/// Recheck the persisted timestamp immediately if the clock moved backwards.
fn remainingMs(start: i64, delay: i64, now: i64) c_uint {
    if (now < start) return 0;
    const left = @max(0, delay * 1_000_000 - (now - start));
    return @intCast(@divTrunc(left + 999, 1000));
}

/// Publish the worker result and schedule the next check on the main loop.
fn finish(data: ?*anyopaque) callconv(.c) void {
    const work: *Work = @ptrCast(@alignCast(data.?));
    defer if (gio.Application.getDefault()) |app| app.release();
    defer alloc.destroy(work);
    defer gobject.Object.unref(@ptrCast(@alignCast(work.cancel)));
    worker = null;
    const store = config orelse return;
    const damaged = if (work.failure) |err| launch.stateDamaged(err) else false;
    observe(work.state, damaged);
    if (reschedule) {
        reschedule = false;
        return schedule(false);
    }
    status = resultText(work);
    if (pending != null) {
        last_result = null;
    } else if (work.check and work.cooldown == 0) {
        last_result = status;
    }
    if (running and store.readAutoUpdate() and eligiblePending() == null) {
        const now = glib.getRealTime();
        const delay = if (work.cooldown > 0) work.cooldown else day;
        timer = glib.timeoutAddOnce(remainingMs(work.started orelse now, delay, now), &wake, null);
    }
    refresh();
}

/// Prioritize failures and ready updates over routine check results.
fn resultText(work: *const Work) [:0]const u8 {
    if (work.failure) |err| return failureText(err);
    if (eligiblePending() != null) return readyText();
    if (!work.check) return idleText();
    if (work.cooldown > 0 and last_result != null) return last_result.?;
    if (work.suppressed) return i18n._("The update failed. Reverted to the previous version.");
    if (work.unverified_client) return i18n._("This version of dsh-adw is not listed in the compatibility matrix; automatic dsh updates are paused.");
    if (work.matrix_stale and (work.cooldown > 0 or work.failure == null)) return i18n._("Compatibility data may be out of date.");
    if (work.cooldown > 0) return i18n._("Already checked in the last 24 hours.");
    return i18n._("No eligible update is available.");
}

/// Render only fixed categories, never launch output, tokens or paths.
fn launchReason(err: anyerror) [:0]const u8 {
    return switch (err) {
        error.StartTimeout, error.TimedOut => i18n._("Timed out"),
        error.AuthenticationRequired, error.NoCookie, error.NoToken => i18n._("Authentication failed"),
        error.ServerExited => i18n._("Process exited"),
        error.SpawnFailed => i18n._("Could not start the process"),
        error.NetworkFailed, error.ConnectionRefused => i18n._("Connection failed"),
        error.InvalidVersion, error.InvalidPackage, error.FileNotFound => i18n._("Invalid installation"),
        error.WrongEndpoint, error.NotLocal, error.InvalidUrl => i18n._("Unexpected server address"),
        error.NoFreePort => i18n._("No free port available to start."),
        error.Busy => i18n._("Runtime in use"),
        error.Canceled, error.Cancelled => i18n._("Update cancelled."),
        else => i18n._("Startup failed"),
    };
}

/// A recovered trial has a failure marker but no error from this process.
fn fallbackText(candidate: ?anyerror, previous: anyerror) [:0]const u8 {
    const reason = if (candidate) |err| launchReason(err) else i18n._("Failed on an earlier attempt");
    return std.fmt.bufPrintSentinel(&fallback_message, "{s} — {s}\n{s} — {s}", .{
        i18n._("New version"), reason, i18n._("Previous version"), launchReason(previous),
    }, 0) catch i18n._("The update failed to start and the previous version could not be restarted.");
}

/// Map worker errors to localized recovery messages.
fn failureText(err: anyerror) [:0]const u8 {
    return switch (err) {
        error.Busy => i18n._("Another process is using the runtime. Try again later."),
        error.NoSpaceLeft => i18n._("Not enough disk space to prepare the update."),
        error.TimedOut, error.Stalled, error.StartTimeout => i18n._("The update timed out. Try again."),
        error.Canceled, error.Cancelled => i18n._("Update cancelled."),
        error.NetworkFailed, error.ConnectionRefused => i18n._("Could not reach the npm registry."),
        error.FailedCandidate => i18n._("The update failed. Reverted to the previous version."),
        error.CommandFailed => i18n._("npm could not install the update."),
        else => i18n._("Could not verify the update. The current version is unchanged."),
    };
}

/// Simulate an asynchronous restart without starting a service.
const TestRestart = struct {
    /// Number of accepted requests.
    var calls: usize = 0;

    /// Snapshot captured before the launch worker starts.
    var request: launch.Request = undefined;

    /// Leave the request pending to test duplicate confirmations.
    fn start() void {
        calls += 1;
        request = beginLaunch(gio.Cancellable.new());
    }
};

test "overlapping reports cannot hide a publication or restore a discarded candidate" {
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    const before = try fixture.store.read();
    const id = try slots.prepareFixture(fixture.store, "1.2.3");
    const published = try fixture.store.read();
    const discarded = try fixture.store.discard(id);
    defer {
        generation = 0;
        pending = null;
        launching = false;
    }
    launching = true;
    observe(published, false);
    launching = false;
    observe(before, false);
    try std.testing.expectEqual(id, pending.?);
    launching = true;
    observe(discarded, false);
    launching = false;
    observe(published, false);
    try std.testing.expect(pending == null);
    launching = true;
    observe(null, true);
    launching = false;
    observe(published, false);
    try std.testing.expect(pending == null);
    observe(published, false);
    try std.testing.expectEqual(id, pending.?);
}

test "a failed worker dispatch preserves the startup ID until a launch is attempted" {
    const id = slots.Id{ .serial = 1, .text = "1.2.3".* ++ @as([91]u8, @splat(0)) };
    frozen = id;
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    defer {
        frozen = null;
        pending = null;
        launching = false;
    }
    // A failed thread spawn returns the untouched request.
    endLaunch(beginLaunch(cancel), false);
    var retry_request = beginLaunch(cancel);
    try std.testing.expectEqual(id, retry_request.candidate);
    retry_request.attempted = true;
    endLaunch(retry_request, false);
    pending = .{ .serial = 2, .text = "1.2.4".* ++ @as([91]u8, @splat(0)) };
    const reconnect = beginLaunch(cancel);
    try std.testing.expect(reconnect.candidate == null);
    endLaunch(reconnect, false);
}

test "changed waits for a stopped service when automatic updates are enabled" {
    if (options.flatpak) return;
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    var prefs = try launch.testConfig(fixture.store);
    defer prefs.deinit();
    config = &prefs;
    current[0] = '1';
    defer {
        config = null;
        current[0] = 0;
        pending = null;
        status = "";
        last_result = null;
    }
    try std.testing.expect(prefs.settings.setBoolean(settings.builtin_auto_update, 0) != 0);
    changed();
    try std.testing.expectEqualStrings("Automatic updates are off.", snapshot().status);
    try std.testing.expect(prefs.settings.setBoolean(settings.builtin_auto_update, 1) != 0);
    changed();
    try std.testing.expectEqualStrings("Waiting for built-in dsh to start.", snapshot().status);
    try std.testing.expect(!snapshot().busy);
    var view = try testMatrixWithVersions("1.2.3");
    defer view.deinit();
    test_matrix_view = &view;
    defer test_matrix_view = null;
    pending = try slots.prepareFixture(fixture.store, "1.2.3");
    changed();
    try std.testing.expectEqualStrings("Ready for the next application start.", snapshot().status);
    try std.testing.expect(prefs.settings.setBoolean(settings.builtin_auto_update, 0) != 0);
    changed();
    try std.testing.expectEqualStrings("Ready. Automatic activation is paused.", snapshot().status);
}

test "activate rejects a replacement with the same version and a stale version with the same serial" {
    TestRestart.calls = 0;
    const id = slots.Id{ .serial = 17, .text = "1.2.3".* ++ @as([91]u8, @splat(0)) };
    pending = id;
    visible = true;
    restart = &TestRestart.start;
    var view = try testMatrixWithVersions("1.2.3");
    defer view.deinit();
    test_matrix_view = &view;
    defer test_matrix_view = null;
    defer {
        restart = null;
        visible = false;
        pending = null;
        explicit = null;
    }
    var stale = id;
    stale.serial -= 1;
    activate(stale);
    stale = id;
    stale.text[4] = '2';
    activate(stale);
    verifyingBuiltin(true);
    activate(id);
    verifyingBuiltin(false);
    try std.testing.expectEqual(0, TestRestart.calls);
    activate(id);
    activate(id);
    try std.testing.expectEqual(1, TestRestart.calls);
    pending = stale;
    const request = TestRestart.request;
    defer request.cancel.unref();
    defer endLaunch(request, false);
    try std.testing.expect(request.explicit);
    try std.testing.expectEqual(id, request.candidate.?);
}

test "same-second cooldown restores the timer without reporting a new check" {
    if (options.flatpak) return;
    var fixture = try slots.TestStore.init();
    defer fixture.deinit();
    var prefs = try launch.testConfig(fixture.store);
    defer prefs.deinit();
    try std.testing.expect(prefs.settings.setBoolean(settings.builtin_auto_update, 1) != 0);
    config = &prefs;
    running = true;
    defer {
        stopTimer();
        config = null;
        running = false;
        status = "";
        last_result = null;
    }
    last_result = failureText(error.CommandFailed);
    const work = try alloc.create(Work);
    work.* = .{ .cancel = gio.Cancellable.new(), .channel = "rc", .force = false, .check = true, .cooldown = day };
    if (gio.Application.getDefault()) |app| app.hold();
    finish(work);
    try std.testing.expect(timer != 0);
    try std.testing.expectEqualStrings(failureText(error.CommandFailed), status);
}

test "remaining check delay includes worker time, cooldown, expiry and clock rollback" {
    const start = 10_000_000;
    try std.testing.expectEqual((day - 900) * 1000, remainingMs(start, day, start + 900_000_000));
    try std.testing.expectEqual(749, remainingMs(start, 1, start + 251_000));
    try std.testing.expectEqual(0, remainingMs(start, 1, start + 2_000_000));
    try std.testing.expectEqual(0, remainingMs(start, day, start - 1));
}

test "fallback failures identify both attempts with only localized categories" {
    defer status = "";
    var request = beginLaunch(gio.Cancellable.new());
    defer request.cancel.unref();
    request.fallback = true;
    request.candidate_error = error.StartTimeout;
    request.previous_error = error.NoCookie;
    endLaunch(request, false);
    try std.testing.expectEqualStrings("New version — Timed out\nPrevious version — Authentication failed", snapshot().status);
    try std.testing.expectEqualStrings("New version — Process exited\nPrevious version — Startup failed", fallbackText(error.ServerExited, error.UnexpectedInternalFailure));
}
