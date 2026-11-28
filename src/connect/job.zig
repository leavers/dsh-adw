//! Runs a blocking connection attempt on a worker thread and delivers the
//! result to the GTK main loop. The requesting widget is ref-held until the
//! result arrives, so the callback always sees valid, undisposed state.
const std = @import("std");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const builtin_dsh = @import("builtin_dsh.zig");
const coordinator = @import("coordinator.zig");

const allocator = std.heap.page_allocator;

/// What to connect to.
pub const Request = union(enum) {
    /// User-entered HTTP(S) URL.
    manual: [:0]u8,
    /// Local user-installed `dsh web` instance.
    user,
    /// Application-managed private `dsh web` instance.
    builtin,
};

/// Result of a request: a link to open, or the reason it failed.
pub const Outcome = union(enum) {
    /// Resolved link and optional minted cookie.
    link: coordinator.Link,
    /// Connection failure reason.
    failed: coordinator.Failure,
};

/// Receives the outcome on the main loop. The outcome is valid only for the
/// duration of the call, so the callback must copy what it keeps.
pub const Callback = *const fn (?*anyopaque, *const Outcome) callconv(.c) void;

/// Receives install progress on the main loop.
pub const ProgressCallback = *const fn (?*anyopaque, *const builtin_dsh.Progress) callconv(.c) void;

/// Worker-thread job state owning the request, callback, and outcome.
const Work = struct {
    /// Ref-held widget keeping the receiver alive until delivery on the main loop.
    widget: *gtk.Widget,
    /// Caller-owned opaque pointer passed to callbacks.
    context: ?*anyopaque,
    /// Completion callback invoked on the GTK main loop.
    callback: Callback,
    /// Optional progress callback invoked during built-in runtime setup.
    progress: ?ProgressCallback,
    /// Connection request executed on the worker thread.
    request: Request,
    /// Outcome produced by the worker thread before main-loop delivery.
    outcome: ?Outcome = null,
};

/// Progress reported from the worker thread, detached from the work item.
const Report = struct {
    /// Caller-owned opaque pointer passed to `callback`.
    context: ?*anyopaque,
    /// Main-loop progress callback.
    callback: ProgressCallback,
    /// Snapshot of the current built-in runtime progress.
    progress: builtin_dsh.Progress,
};

/// Takes ownership of `request`; startup failures are reported synchronously.
pub fn start(
    widget: *gtk.Widget,
    context: ?*anyopaque,
    request: Request,
    callback: Callback,
    progress: ?ProgressCallback,
) void {
    const work = allocator.create(Work) catch {
        freeRequest(request);
        callback(context, &.{ .failed = error.OutOfMemory });
        return;
    };
    work.* = .{
        .widget = widget,
        .context = context,
        .callback = callback,
        .progress = progress,
        .request = request,
    };
    _ = gobject.Object.ref(@ptrCast(@alignCast(widget)));
    const thread = std.Thread.spawn(.{}, run, .{work}) catch {
        callback(context, &.{ .failed = error.SpawnFailed });
        release(work);
        return;
    };
    thread.detach();
}

/// Performs the request and hands the outcome to the main loop.
fn run(work: *Work) void {
    work.outcome = switch (work.request) {
        .manual => |raw| wrap(coordinator.manual(raw)),
        .user => wrap(coordinator.userDsh()),
        .builtin => wrap(coordinator.builtinDsh(reporter(work))),
    };
    // Progress idles are queued before this one, and GLib dispatches equal
    // priority sources in order, so the page is still alive for each report.
    _ = glib.idleAddOnce(&deliver, work);
}

/// Builds the progress reporter for the built-in runtime installation.
fn reporter(work: *Work) ?builtin_dsh.Reporter {
    if (work.progress == null) return null;
    return .{ .context = @ptrCast(work), .report = &forward };
}

/// Copies a worker-thread report and posts it to the main loop.
fn forward(data: ?*anyopaque, progress: *const builtin_dsh.Progress) callconv(.c) void {
    const work: *Work = @ptrCast(@alignCast(data.?));
    const callback = work.progress orelse return;
    const report = allocator.create(Report) catch return;
    report.* = .{ .context = work.context, .callback = callback, .progress = progress.* };
    _ = glib.idleAddOnce(&dispatch, report);
}

/// Delivers one progress report and frees it.
fn dispatch(data: ?*anyopaque) callconv(.c) void {
    const report: *Report = @ptrCast(@alignCast(data.?));
    report.callback(report.context, &report.progress);
    allocator.destroy(report);
}

/// Turns a `Failure!Link` into an outcome.
fn wrap(result: coordinator.Failure!coordinator.Link) Outcome {
    return if (result) |link| .{ .link = link } else |failure| .{ .failed = failure };
}

/// Invokes the callback on the main loop, then frees the work item.
fn deliver(data: ?*anyopaque) callconv(.c) void {
    const work: *Work = @ptrCast(@alignCast(data.?));
    const outcome = work.outcome.?;
    work.callback(work.context, &outcome);
    release(work);
}

/// Frees the work item, its URL copy, and the widget reference.
fn release(work: *Work) void {
    freeRequest(work.request);
    gobject.Object.unref(@ptrCast(@alignCast(work.widget)));
    allocator.destroy(work);
}

/// Releases the string owned by a manual-URL request.
fn freeRequest(request: Request) void {
    if (request == .manual) allocator.free(request.manual);
}
