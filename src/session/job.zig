//! Runs a blocking connection attempt on a worker thread and delivers the
//! result to the GTK main loop. The requesting widget is ref-held until the
//! result arrives, so the callback always sees valid, undisposed state.
const std = @import("std");
const adw = @import("adw");
const glib = @import("glib");
const gio = @import("gio");
const launch = @import("../update/launch.zig");
const updates = @import("../update/manager.zig");
const watch = @import("watch.zig");
const gobject = @import("gobject");
const gtk = @import("gtk");
const builtin_dsh = @import("../connect/builtin_dsh.zig");
const coordinator = @import("coordinator.zig");
const user_dsh = @import("../connect/user_dsh.zig");
const cookie = @import("../connect/cookie.zig");
const dsh_path = @import("../connect/dsh_path.zig");
const probe = @import("../connect/probe.zig");
const catalog = @import("../update/npm/catalog.zig");
const matrix = @import("../update/matrix.zig");
const i18n = @import("../shared/i18n.zig");
const options = @import("build_options");

const allocator = std.heap.page_allocator;

/// What to connect to.
pub const Request = union(enum) {
    /// User-entered HTTP(S) URL.
    manual: [:0]u8,
    /// Local user-installed `dsh web` instance.
    user,
    /// Application-managed private `dsh web` instance.
    builtin,
    /// Reconnect to the target saved by a tab.
    reconnect: struct {
        /// Token-free service identity.
        target: coordinator.Target,
        /// One request's WebKit session cookie for a manual target.
        session: ?[]u8 = null,
    },
};

/// Result of a request: a link to open, or the reason it failed.
pub const Outcome = union(enum) {
    /// Resolved link and optional minted cookie.
    link: coordinator.Link,
    /// Connection failure reason.
    failed: coordinator.Failure,
    /// User-installed dsh version is not in the local compatibility matrix row.
    user_incompatible: [:0]u8,
    /// User dismissed the incompatibility prompt or it was superseded.
    canceled: void,
};

/// Receives the outcome on the main loop. The outcome is valid only for the
/// duration of the call, so the callback must copy what it keeps.
pub const Callback = *const fn (?*anyopaque, *const Outcome) callconv(.c) void;

/// Receives install progress on the main loop.
pub const ProgressCallback = *const fn (?*anyopaque, *const builtin_dsh.Progress) callconv(.c) void;

/// The tab owns this state. Only the main loop reads it through the held widget.
pub const Host = enum {
    /// Between windows or waiting for a root.
    waiting,
    /// Signals and bindings belong to a rooted host.
    ready,
    /// This caller can no longer receive a result.
    closed,

    /// Transfer only the affected dialog. Other callers keep their shared worker.
    pub fn set(self: *Host, next: Host) void {
        if (self.* == .closed or self.* == next) return;
        self.* = next;
        if (active_prompt) |*prompt| {
            if (prompt.parent.host == self and next != .ready) prompt.dismiss();
        } else showPending();
    }

    /// Prevent reattachment even if a later root notification arrives.
    pub fn close(self: *Host) void {
        self.set(.closed);
    }
};

/// Worker-thread job state owning the request, callback, and outcome.
const Work = struct {
    /// Holds the widget and its host state through delivery and confirmation.
    owner: *gobject.Object,
    /// Only transferable requests can wait for a new root.
    host: ?*Host,
    /// Caller-owned opaque pointer passed to callbacks.
    context: ?*anyopaque,
    /// Completion callback invoked on the GTK main loop.
    callback: Callback,
    /// Optional progress callback invoked during built-in runtime setup.
    progress: ?ProgressCallback,
    /// Connection request executed on the worker thread.
    request: Request,
    /// Shutdown signal held until this caller is released.
    cancel: *gio.Cancellable,
    /// Outcome produced by the worker thread before main-loop delivery.
    outcome: ?Outcome = null,
    /// Whether this request came from an interactive user click.
    interactive: bool = false,
    /// Set after the user confirmed an unverified Default dsh version once.
    confirmed_incompatible: bool = false,
    /// Coordinator epoch at submission, invalidated when the servers stop.
    epoch: u64,
    /// Update manager request for a new built-in launch.
    managed: ?launch.Request = null,
    /// Owned snapshot of a running child to verify on the worker.
    reuse: ?coordinator.Target = null,
    /// Main-loop snapshot of the private listener excluded from Flatpak discovery.
    builtin_port: ?u16 = null,
    /// Only revoke bindings already verified when this request started.
    binding_limit: u64,
    /// Exact address rejected by discovery or an explicit attachment retry.
    rejected: ?[:0]u8 = null,
    /// Next caller waiting for the same outcome.
    next: ?*Work = null,

    /// A closed caller still owns its place in the chain until final delivery.
    fn closed(self: *Work) bool {
        return if (self.host) |host| host.* == .closed else false;
    }

    /// Only tabs may wait for a root. Other callers need one immediately.
    fn promptHost(self: *Work) Host {
        if (!self.interactive) return .closed;
        if (self.host) |host| return host.*;
        const widget = gobject.ext.cast(gtk.Widget, self.owner) orelse return .closed;
        return if (gtk.Widget.getRoot(widget) != null) .ready else .closed;
    }

    /// Check again after either reattachment or a modal response.
    fn current(self: *Work) bool {
        return !stopped and self.epoch == coordinator.epoch and self.cancel.isCancelled() == 0;
    }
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

var user_work: ?*Work = null;
var builtin_work: ?*Work = null;
/// Paused chain whose outcome still owns the incompatible version.
var pending_prompt: ?*Work = null;
/// Only the choose callback may finish this chain after presentation.
var active_prompt: ?Prompt = null;
var lifetime: ?*gio.Cancellable = null;
var stopped = false;

/// GTK entry points must reject new windows and requests while holds drain.
pub fn isStopping() bool {
    return stopped;
}

/// Hold the shared signal through delivery even if shutdown drops its reference.
fn acquireCancellation() ?*gio.Cancellable {
    if (stopped) return null;
    if (lifetime == null) lifetime = gio.Cancellable.new();
    lifetime.?.ref();
    return lifetime;
}

/// Cancel all pending connection workers, including independent manual probes.
pub fn shutdown() void {
    stopped = true;
    if (lifetime) |cancel| {
        lifetime = null;
        cancel.cancel();
        cancel.unref();
    }
    if (active_prompt) |*prompt| prompt.dismiss();
    showPending();
}

/// Returns the shared job slot for a local server. Manual URLs run independently.
fn flight(request: Request) ?*?*Work {
    return switch (request) {
        .manual => null,
        .user => &user_work,
        .builtin => &builtin_work,
        .reconnect => |retry| switch (retry.target.source) {
            .manual => null,
            .builtin => &builtin_work,
            .attached, .user => &user_work,
        },
    };
}

/// A reconnect to an attachment must verify that exact address first.
fn compatible(a: Request, b: Request) bool {
    const left = a == .reconnect and a.reconnect.target.source == .attached;
    const right = b == .reconnect and b.reconnect.target.source == .attached;
    return if (left and right) std.mem.eql(u8, a.reconnect.target.uri, b.reconnect.target.uri) else left == right;
}

/// Flatpak cannot distinguish the private listener from a host process via /proc.
fn builtinPort() ?u16 {
    if (!user_dsh.flatpak) return null;
    const target = coordinator.live(.builtin) orelse return null;
    return user_dsh.portOf(target.uri);
}

/// Outcome of a background recovery check for an existing tab.
pub const ReverifyOutcome = union(enum) {
    /// Server responded cleanly (with optional verified listener and scope).
    verified: coordinator.Reverified,
    /// Check failed; only `NotDshWeb` and `AuthenticationRequired` are terminal.
    failed: coordinator.Failure,
};

/// Receives the recovery check outcome on the GTK main loop.
pub const ReverifyCallback = *const fn (?*anyopaque, *const ReverifyOutcome) callconv(.c) void;

/// Worker state for a single background recovery check.
const ReverifyWork = struct {
    /// Ref-held widget keeping the receiver alive until main-loop delivery.
    widget: *gtk.Widget,
    /// Caller-owned opaque pointer passed to `callback`.
    context: ?*anyopaque,
    /// Main-loop completion callback.
    callback: ReverifyCallback,
    /// Owned copy of the tab's service identity.
    target: coordinator.Target,
    /// Optional previously verified `DSH_HOME` path for `.attached` tabs.
    expected_home: ?[:0]u8,
    /// Optional strictly matched WebKit cookie pair for this target.
    session: ?[]u8,
    /// Shutdown signal shared with all connection workers.
    cancel: *gio.Cancellable,
    /// Coordinator epoch captured before dispatch.
    epoch: u64,
    /// Result populated by the worker thread.
    outcome: ReverifyOutcome = .{ .failed = error.Offline },
};

/// Runs a non-disruptive recovery check on a worker thread without spawning servers.
pub fn reverify(
    widget: *gtk.Widget,
    context: ?*anyopaque,
    target: coordinator.Target,
    expected_home: ?[:0]u8,
    session: ?[]u8,
    callback: ReverifyCallback,
) void {
    const cancel = acquireCancellation() orelse {
        target.deinit();
        if (expected_home) |h| allocator.free(h);
        if (session) |s| allocator.free(s);
        callback(context, &.{ .failed = error.Offline });
        return;
    };
    const work = allocator.create(ReverifyWork) catch {
        cancel.unref();
        target.deinit();
        if (expected_home) |h| allocator.free(h);
        if (session) |s| allocator.free(s);
        callback(context, &.{ .failed = error.OutOfMemory });
        return;
    };
    work.* = .{
        .widget = widget,
        .context = context,
        .callback = callback,
        .target = target,
        .expected_home = expected_home,
        .session = session,
        .cancel = cancel,
        .epoch = coordinator.epoch,
    };
    _ = gobject.Object.ref(@ptrCast(@alignCast(widget)));
    if (gio.Application.getDefault()) |app| gio.Application.hold(app);
    const thread = std.Thread.spawn(.{}, runReverify, .{work}) catch {
        callback(context, &.{ .failed = error.SpawnFailed });
        releaseReverify(work);
        return;
    };
    thread.detach();
}

/// Executes the blocking verification check off the GTK main loop.
fn runReverify(work: *ReverifyWork) void {
    const res = coordinator.reverify(
        work.target.source,
        work.target.uri,
        if (work.expected_home) |h| h else null,
        work.target.listener,
        work.session,
        work.cancel,
    );
    work.outcome = if (res) |verified| .{ .verified = verified } else |err| .{ .failed = err };
    _ = glib.idleAddOnce(&deliverReverify, work);
}

/// Delivers the verification result on the main loop and releases resources.
fn deliverReverify(data: ?*anyopaque) callconv(.c) void {
    const work: *ReverifyWork = @ptrCast(@alignCast(data.?));
    const result = work.outcome;
    defer if (result == .verified) result.verified.deinit();
    if (!stopped and work.epoch == coordinator.epoch) {
        work.callback(work.context, &result);
    } else {
        work.callback(work.context, &.{ .failed = error.Offline });
    }
    releaseReverify(work);
}

/// Releases all owned buffers and references held by a recovery check.
fn releaseReverify(work: *ReverifyWork) void {
    work.cancel.unref();
    work.target.deinit();
    if (work.expected_home) |h| allocator.free(h);
    if (work.session) |s| allocator.free(s);
    if (gio.Application.getDefault()) |app| gio.Application.release(app);
    gobject.Object.unref(@ptrCast(@alignCast(work.widget)));
    allocator.destroy(work);
}

/// Options for one connection job; `widget` is ref-held until delivery.
pub const StartOpts = struct {
    /// Widget whose lifetime bounds the job.
    widget: *gtk.Widget,
    /// Optional state stored in the held widget for the entire request.
    host: ?*Host = null,
    /// Caller-owned opaque context forwarded to callbacks.
    context: ?*anyopaque,
    /// Connection target and parameters.
    request: Request,
    /// Completion callback on the GTK main loop.
    callback: Callback,
    /// Optional install progress callback.
    progress: ?ProgressCallback = null,
    /// True only for direct user-triggered Default dsh requests.
    interactive: bool = false,
};

/// Takes ownership of `opts.request`; startup failures are reported synchronously.
pub fn start(opts: StartOpts) void {
    const widget = opts.widget;
    const context = opts.context;
    const request = opts.request;
    const callback = opts.callback;
    const progress = opts.progress;
    const cancel = acquireCancellation() orelse {
        freeRequest(request);
        if (request == .reconnect) callback(context, &.{ .failed = error.Offline });
        return;
    };
    const work = allocator.create(Work) catch {
        cancel.unref();
        freeRequest(request);
        callback(context, &.{ .failed = error.OutOfMemory });
        return;
    };
    work.* = .{
        .cancel = cancel,
        .owner = gobject.ext.as(gobject.Object, widget).ref(),
        .host = opts.host,
        .context = context,
        .callback = callback,
        .progress = progress,
        .request = request,
        .interactive = opts.interactive,
        .epoch = coordinator.epoch,
        .binding_limit = watch.bindingLimit(),
    };
    if (gio.Application.getDefault()) |app| gio.Application.hold(app);
    if (flight(request)) |pending| {
        if (pending.*) |first| return join(first, work);
        const source: coordinator.Source = if (pending == &builtin_work) .builtin else .user;
        if (source == .user) work.builtin_port = builtinPort();
        if (coordinator.live(source)) |target| {
            work.reuse = coordinator.Target.init(source, target.generation, target.uri) catch {
                callback(context, &.{ .failed = error.OutOfMemory });
                release(work);
                return;
            };
        }
        pending.* = work;
        if (source == .builtin) {
            if (work.reuse != null) updates.verifyingBuiltin(true) else work.managed = updates.beginLaunch(work.cancel);
        }
    }
    const thread = std.Thread.spawn(.{}, run, .{work}) catch {
        clearFlight(work);
        if (work.managed) |request_info| updates.endLaunch(request_info, false);
        callback(context, &.{ .failed = error.SpawnFailed });
        release(work);
        return;
    };
    thread.detach();
}

/// Only share a result across requests for the same service and generation.
fn join(first: *Work, work: *Work) void {
    if (first.epoch != work.epoch or !compatible(work.request, first.request)) {
        work.callback(work.context, &.{ .failed = error.Offline });
        release(work);
        return;
    }
    work.next = first.next;
    first.next = work;
}

/// Finds an unverified Default dsh version, or returns null to allow silently.
fn detectDefaultIncompatible(work: *Work) ?[:0]u8 {
    const deadline_us = glib.getMonotonicTime() + 3 * std.time.us_per_s;
    const version = defaultDshVersion(work, deadline_us) orelse return null;
    if (!catalog.validVersion(version)) {
        allocator.free(version);
        return null;
    }
    var view = matrix.loadLocal(allocator) orelse {
        allocator.free(version);
        return null;
    };
    defer view.deinit();
    if (matrix.isAllowed(&view, options.version, version)) {
        allocator.free(version);
        return null;
    }
    return version;
}

/// Resolves the Default dsh version from local package.json or running instance HTTP.
fn defaultDshVersion(work: *Work, deadline_us: i64) ?[:0]u8 {
    if (localDefaultDshVersion()) |version| return version;
    return httpDefaultDshVersion(work, deadline_us);
}

/// Walks up from the configured/discovered `dsh` binary to its package.json.
fn localDefaultDshVersion() ?[:0]u8 {
    var holder = coordinator.DshPathStore{};
    defer holder.deinit();
    const cmd = dsh_path.findCommand(allocator, holder.pathStore()) catch null orelse return null;
    defer allocator.free(cmd);
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const real = std.Io.Dir.cwd().realPathFileAlloc(threaded.io(), cmd, allocator) catch return probe.packageDshVersion(allocator, std.fs.path.dirname(cmd) orelse cmd);
    defer allocator.free(real);
    return probe.packageDshVersion(allocator, std.fs.path.dirname(real) orelse real);
}

/// Fetches `__DSH_BOOT__.release.version` from the running Default dsh web with a minted cookie.
fn httpDefaultDshVersion(work: *Work, deadline_us: i64) ?[:0]u8 {
    const inst_val = user_dsh.findInstance(allocator, work.cancel) catch null orelse return null;
    var inst = inst_val;
    defer inst.deinit(allocator);
    const path = user_dsh.credentialsPath(allocator) catch return null;
    defer allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return null;
    defer glib.free(contents);
    const authority = std.fmt.allocPrintSentinel(allocator, "127.0.0.1:{d}", .{user_dsh.portOf(inst.url)}, 0) catch return null;
    defer allocator.free(authority);
    const minted = cookie.mint(allocator, contents[0..length], authority, @divTrunc(glib.getRealTime(), 1000)) catch return null;
    defer minted.deinit(allocator);
    const header = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0) catch return null;
    defer allocator.free(header);
    return probe.fetchBootVersion(allocator, inst.url, header, .{ .cancel = work.cancel, .deadline_us = deadline_us });
}

/// Performs the request and hands the outcome to the main loop.
fn run(work: *Work) void {
    if (work.request == .user and work.interactive and !work.confirmed_incompatible and work.cancel.isCancelled() == 0) {
        if (detectDefaultIncompatible(work)) |version| {
            work.outcome = .{ .user_incompatible = version };
            _ = glib.idleAddOnce(&deliver, work);
            return;
        }
    }
    work.outcome = wrap(resolve(work));
    // Progress idles are queued before this one, and GLib dispatches equal
    // priority sources in order, so the page is still alive for each report.
    _ = glib.idleAddOnce(&deliver, work);
}

/// An attachment can be rediscovered after refusal or known private port reuse.
fn resolve(work: *Work) coordinator.Failure!coordinator.Link {
    if (work.cancel.isCancelled() != 0) return error.Offline;
    if (work.request == .reconnect) {
        const target = work.request.reconnect.target;
        switch (target.source) {
            .manual => return coordinator.retryManual(target.uri, work.request.reconnect.session, work.cancel),
            .attached => {
                if (work.builtin_port == user_dsh.portOf(target.uri)) return startOrReuse(work);
                return coordinator.verifyAttachment(target.uri, work.cancel, &work.rejected) catch |err| switch (err) {
                    error.Refused => try startOrReuse(work),
                    else => return err,
                };
            },
            else => {},
        }
    }
    if (work.request == .manual) return coordinator.manual(work.request.manual, work.cancel);
    return startOrReuse(work);
}

/// Verifies the saved child or starts a connection when none was running.
fn startOrReuse(work: *Work) coordinator.Failure!coordinator.Link {
    if (work.reuse) |target| return coordinator.verified(target.uri, target.source, target.generation, .{ .cancel = work.cancel });
    if (flight(work.request).? == &builtin_work) return coordinator.builtinDsh(&work.managed.?, reporter(work));
    return coordinator.userDsh(work.cancel, work.builtin_port, &work.rejected);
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
    if (!stopped) report.callback(report.context, &report.progress);
    allocator.destroy(report);
}

/// Turns a `Failure!Link` into an outcome.
fn wrap(result: coordinator.Failure!coordinator.Link) Outcome {
    return if (result) |link| .{ .link = link } else |failure| .{ .failed = failure };
}

/// Adopts a current link or reaps its proposed child without blocking GTK.
fn adoptCurrent(link: *coordinator.Link, epoch: u64) coordinator.Failure!void {
    errdefer {
        if (link.child) |process| {
            if (gio.Application.getDefault()) |app| gio.Application.hold(app);
            process.waitAsync(null, &discarded, process);
            process.forceExit();
        }
        link.deinit();
    }
    if (stopped or epoch != coordinator.epoch) return error.Offline;
    // The built-in server may have been adopted while discovery was in flight.
    if (link.source == .attached and builtinPort() == user_dsh.portOf(link.uri)) return error.Offline;
    if (link.generation != 0) {
        const current = coordinator.live(link.source) orelse return error.Offline;
        if (current.generation != link.generation) return error.Offline;
    }
    try coordinator.adopt(link);
}

/// Release the launch slot and any restart exclusion together on every exit.
fn clearFlight(work: *Work) void {
    const pending = flight(work.request) orelse return;
    if (pending.* != work) return;
    pending.* = null;
    if (pending == &builtin_work and work.reuse != null) updates.verifyingBuiltin(false);
}

/// Shares the outcome on the main loop and releases each waiting caller.
fn deliver(data: ?*anyopaque) callconv(.c) void {
    const work: *Work = @ptrCast(@alignCast(data.?));
    clearFlight(work);
    const outcome = work.outcome orelse Outcome{ .canceled = {} };
    if (outcome == .user_incompatible) return queuePrompt(work);
    work.outcome = null;
    deliverFinish(work, outcome);
}

/// Adopts any link and delivers one final outcome to all waiting callers.
fn deliverFinish(work: *Work, outcome: Outcome) void {
    var result = outcome;
    if (result == .link) {
        adoptCurrent(&result.link, work.epoch) catch |err| {
            result = .{ .failed = err };
        };
    }
    if (work.managed) |request| updates.endLaunch(request, result == .link);
    const shared = result;
    defer if (shared == .link) shared.link.deinit();
    if (shared == .failed and shared.failed == error.NotDshWeb and !stopped and work.epoch == coordinator.epoch) {
        revokeRejected(work);
    }
    var next: ?*Work = work;
    while (next) |waiting| {
        next = waiting.next;
        defer release(waiting);
        if (waiting.closed()) continue;
        if (!stopped and waiting.epoch == coordinator.epoch) {
            waiting.callback(waiting.context, &shared);
        } else if (waiting.request == .reconnect) waiting.callback(waiting.context, &.{ .failed = error.Offline });
    }
}

/// The original chain owns the result even if a different caller hosts the dialog.
const Prompt = struct {
    /// Chain head, also used when resuming the worker.
    work: *Work,
    /// Rooted interactive request providing the dialog parent.
    parent: *Work,
    /// Borrowed until choose completes, cleared before forceClose can reenter.
    dialog: ?*adw.AlertDialog = null,

    /// Use a distinct close response so an explicit Cancel remains final.
    fn dismiss(self: *Prompt) void {
        const dialog = self.dialog orelse return;
        self.dialog = null;
        adw.AlertDialog.setCloseResponse(dialog, "transfer");
        adw.Dialog.forceClose(gobject.ext.as(adw.Dialog, dialog));
    }

    /// Only Continue consumes the version before handing work back to a thread.
    fn respond(self: Prompt, response: []const u8) void {
        const work = self.work;
        if (std.mem.eql(u8, response, "transfer")) return queuePrompt(work);
        if (!work.current() or !std.mem.eql(u8, response, "continue")) return deliverFinish(work, .{ .canceled = {} });
        if (self.parent.closed()) return queuePrompt(work);
        allocator.free(work.outcome.?.user_incompatible);
        work.outcome = null;
        work.confirmed_incompatible = true;
        const thread = std.Thread.spawn(.{}, run, .{work}) catch return deliverFinish(work, .{ .failed = error.SpawnFailed });
        thread.detach();
    }
};

/// Preserve the single Default confirmation while its parent changes windows.
fn queuePrompt(work: *Work) void {
    if (pending_prompt != null or active_prompt != null) return deliverFinish(work, .{ .canceled = {} });
    pending_prompt = work;
    showPending();
}

/// Wait only for transferable callers. A non-tab request still requires a root now.
fn takePrompt() ?Prompt {
    const work = pending_prompt orelse return null;
    if (work.current() and active_prompt == null) {
        var waiting = false;
        var next: ?*Work = work;
        while (next) |caller| : (next = caller.next) {
            switch (caller.promptHost()) {
                .closed => {},
                .waiting => waiting = true,
                .ready => {
                    pending_prompt = null;
                    return .{ .work = work, .parent = caller };
                },
            }
        }
        if (waiting) return null;
    }
    pending_prompt = null;
    deliverFinish(work, .{ .canceled = {} });
    return null;
}

/// Choose once from a live widget after its host has finished attaching.
fn showPending() void {
    var prompt = takePrompt() orelse return;
    const parent = gobject.ext.cast(gtk.Widget, prompt.parent.owner) orelse return prompt.respond("cancel");
    if (gtk.Widget.getRoot(parent) == null) {
        const host = prompt.parent.host orelse return prompt.respond("cancel");
        host.set(.waiting);
        return queuePrompt(prompt.work);
    }
    const body = std.fmt.allocPrintSentinel(
        allocator,
        "{s}: {s}",
        .{ i18n._("This dsh version is not verified with this app version and may be incompatible"), prompt.work.outcome.?.user_incompatible },
        0,
    ) catch return prompt.respond("cancel");
    defer allocator.free(body);
    const dialog = adw.AlertDialog.new(i18n._("Unverified dsh version"), body.ptr);
    adw.AlertDialog.addResponse(dialog, "cancel", i18n._("_Cancel"));
    adw.AlertDialog.addResponse(dialog, "continue", i18n._("_Continue"));
    adw.AlertDialog.setResponseAppearance(dialog, "continue", .suggested);
    adw.AlertDialog.setDefaultResponse(dialog, "cancel");
    adw.AlertDialog.setCloseResponse(dialog, "cancel");
    prompt.dialog = dialog;
    active_prompt = prompt;
    adw.AlertDialog.choose(dialog, parent, null, &onDefaultDialogResponse, null);
}

/// Only the async callback may finish a presented dialog.
fn onDefaultDialogResponse(object: ?*gobject.Object, result: *gio.AsyncResult, _: ?*anyopaque) callconv(.c) void {
    const source = object orelse return finishPrompt("cancel");
    const dialog = gobject.ext.cast(adw.AlertDialog, source) orelse return finishPrompt("cancel");
    finishPrompt(std.mem.span(adw.AlertDialog.chooseFinish(dialog, result)));
}

/// Release the modal slot before responding, including programmatic transfers.
fn finishPrompt(response: []const u8) void {
    const prompt = active_prompt.?;
    active_prompt = null;
    prompt.respond(response);
}

/// Revoke the actual endpoint checked, which may differ from the requesting tab.
fn revokeRejected(work: *Work) void {
    if (work.rejected) |uri| return watch.rejectAddress(uri, .attached, work.binding_limit);
    if (work.reuse) |target| return watch.revoke(target, work.binding_limit);
    if (work.request == .reconnect and work.request.reconnect.target.source == .manual) {
        watch.revoke(work.request.reconnect.target, work.binding_limit);
    }
}

/// Late workers own only their proposed child. Never wait synchronously on GTK.
fn discarded(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const process: *gio.Subprocess = @ptrCast(@alignCast(data.?));
    _ = process.waitFinish(result, null);
    gobject.Object.unref(@ptrCast(@alignCast(process)));
    if (gio.Application.getDefault()) |app| gio.Application.release(app);
}

/// Frees the work item, its URL copy, and the widget reference.
fn release(work: *Work) void {
    if (work.outcome) |o| {
        if (o == .user_incompatible) allocator.free(o.user_incompatible);
    }
    work.cancel.unref();
    if (work.rejected) |uri| allocator.free(uri);
    if (work.reuse) |target| target.deinit();
    if (gio.Application.getDefault()) |app| gio.Application.release(app);
    freeRequest(work.request);
    work.owner.unref();
    allocator.destroy(work);
}

/// Releases copied addresses and any one-use session cookie.
fn freeRequest(request: Request) void {
    if (request == .manual) allocator.free(request.manual);
    if (request == .reconnect) {
        request.reconnect.target.deinit();
        if (request.reconnect.session) |session| allocator.free(session);
    }
}

test "shutdown cancels every connection, rejects new jobs and cannot adopt a late link" {
    defer stopped = false;
    const first = acquireCancellation().?;
    defer first.unref();
    const second = acquireCancellation().?;
    defer second.unref();
    shutdown();
    shutdown();
    try std.testing.expect(first.isCancelled() != 0 and second.isCancelled() != 0);
    try std.testing.expect(acquireCancellation() == null);
    const argv = [_]?[*:0]const u8{ "/bin/sleep", "5", null };
    const process = gio.Subprocess.newv(@ptrCast(&argv), .{}, null) orelse return error.SpawnFailed;
    defer process.unref();
    var link = coordinator.Link{ .uri = try allocator.dupeSentinel(u8, "http://localhost/", 0), .child = process, .source = .user };
    process.ref();
    try std.testing.expectError(error.Offline, adoptCurrent(&link, coordinator.epoch));
    const deadline = glib.getMonotonicTime() + 1_000_000;
    while (process.getIdentifier() != null and glib.getMonotonicTime() < deadline) {
        if (glib.MainContext.iteration(null, 0) == 0) glib.usleep(1000);
    }
    try std.testing.expect(process.getIdentifier() == null);
    while (glib.MainContext.iteration(null, 0) != 0) {}
}

/// Observes real work delivery and finalization without creating a GTK display.
const TestReceiver = struct {
    /// Weak pointer cleared on final release.
    owner: ?*gobject.Object = null,
    /// Current main-loop host for this request.
    host: Host = .waiting,
    /// Number of final deliveries.
    calls: usize = 0,
    /// Whether the last result was a cancellation.
    canceled: bool = false,
    /// Whether the last result was a connection.
    connected: bool = false,

    /// Builds the waiting caller normally created by start().
    fn waiting(self: *TestReceiver) !*Work {
        const work = try allocator.create(Work);
        errdefer allocator.destroy(work);
        const cancel = acquireCancellation() orelse return error.UnexpectedShutdown;
        const owner = gobject.ext.newInstance(gobject.Object, .{});
        self.owner = owner;
        owner.addWeakPointer(@ptrCast(&self.owner));
        work.* = .{
            .owner = owner,
            .host = &self.host,
            .context = self,
            .callback = &receive,
            .progress = null,
            .request = .user,
            .cancel = cancel,
            .interactive = true,
            .epoch = coordinator.epoch,
            .binding_limit = watch.bindingLimit(),
        };
        return work;
    }

    /// Supply the worker's outcome after any other request has joined.
    fn requireConfirmation(self: *TestReceiver, other: ?*TestReceiver) !void {
        const work = try self.waiting();
        if (other) |peer| join(work, try peer.waiting());
        work.outcome = .{ .user_incompatible = try allocator.dupeSentinel(u8, "0.0.1", 0) };
        deliver(work);
    }

    /// Records the callback without retaining its borrowed result.
    fn receive(data: ?*anyopaque, outcome: *const Outcome) callconv(.c) void {
        const self: *TestReceiver = @ptrCast(@alignCast(data.?));
        self.calls += 1;
        self.canceled = outcome.* == .canceled;
        self.connected = outcome.* == .link;
    }
};

/// Drop the shared cancellation reference between tests.
fn finishTestJobs() void {
    shutdown();
    stopped = false;
}

test "a rootless Default prompt follows the surviving requester and Cancel finishes it once" {
    var first = TestReceiver{};
    var other = TestReceiver{};
    defer finishTestJobs();
    try first.requireConfirmation(&other);
    try std.testing.expect(first.calls == 0 and other.calls == 0);
    try std.testing.expect(first.owner != null and other.owner != null);
    try std.testing.expect(takePrompt() == null);
    first.host.close();
    try std.testing.expect(takePrompt() == null and other.owner != null);
    other.host = .ready;
    const prompt = takePrompt() orelse return error.MissingConfirmation;
    {
        defer prompt.respond("cancel");
        try std.testing.expectEqualStrings("0.0.1", prompt.work.outcome.?.user_incompatible);
        try std.testing.expect(prompt.parent.owner == other.owner);
        try std.testing.expect(takePrompt() == null);
    }
    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expect(other.canceled and other.calls == 1);
    try std.testing.expect(first.owner == null and other.owner == null);
}

test "closing one shared requester leaves the connection available to its peer" {
    var first = TestReceiver{ .host = .ready };
    var other = TestReceiver{ .host = .ready };
    defer finishTestJobs();
    const work = try first.waiting();
    join(work, try other.waiting());
    first.host.close();
    try std.testing.expect(work.cancel.isCancelled() == 0);
    work.outcome = .{ .link = .{ .source = .user, .uri = try allocator.dupeSentinel(u8, "http://localhost/", 0) } };
    deliver(work);
    try std.testing.expectEqual(@as(usize, 0), first.calls);
    try std.testing.expect(other.connected and other.calls == 1);
    try std.testing.expect(first.owner == null and other.owner == null);
}

test "a deferred Default prompt releases its receiver on last close or shutdown" {
    for ([_]bool{ false, true }) |quit| {
        var receiver = TestReceiver{};
        defer finishTestJobs();
        try receiver.requireConfirmation(null);
        try std.testing.expect(receiver.owner != null);
        if (quit) shutdown() else receiver.host.close();
        try std.testing.expect(receiver.owner == null and receiver.calls == 0);
        try std.testing.expect(takePrompt() == null);
    }
}

test "Default prompt rechecks cancellation and service epoch before it can be shown" {
    for ([_]bool{ false, true }) |cancel| {
        var receiver = TestReceiver{};
        defer finishTestJobs();
        const epoch = coordinator.epoch;
        defer coordinator.epoch = epoch;
        try receiver.requireConfirmation(null);
        try std.testing.expect(receiver.owner != null);
        if (cancel) lifetime.?.cancel() else coordinator.epoch +%= 1;
        receiver.host = .ready;
        try std.testing.expect(takePrompt() == null);
        try std.testing.expect(receiver.owner == null and !receiver.connected);
    }
}

test "a transferred Default dialog keeps its original chain until the next host is ready" {
    var first = TestReceiver{};
    var other = TestReceiver{};
    defer finishTestJobs();
    try first.requireConfirmation(&other);
    first.host = .ready;
    const original = takePrompt() orelse return error.MissingConfirmation;
    first.host.set(.waiting);
    original.respond("transfer");
    try std.testing.expect(first.calls == 0 and other.calls == 0);
    other.host = .ready;
    const moved = takePrompt() orelse return error.MissingConfirmation;
    try std.testing.expect(moved.work == original.work and moved.parent.owner == other.owner);
    moved.respond("cancel");
    try std.testing.expect(first.canceled and other.canceled);
    try std.testing.expect(first.owner == null and other.owner == null);
}

test "completion after Continue cannot clear a newer Default flight" {
    var first = TestReceiver{};
    var other = TestReceiver{};
    defer finishTestJobs();
    const resumed = try first.waiting();
    resumed.confirmed_incompatible = true;
    const current = try other.waiting();
    user_work = current;
    defer deliver(current);
    deliver(resumed);
    try std.testing.expect(user_work == current);
    try std.testing.expect(first.owner == null and other.owner != null);
}

test "an outstanding Default response excludes a second prompt and drains on shutdown" {
    var first = TestReceiver{};
    var other = TestReceiver{};
    defer finishTestJobs();
    try first.requireConfirmation(null);
    first.host = .ready;
    active_prompt = takePrompt() orelse return error.MissingConfirmation;
    try other.requireConfirmation(null);
    try std.testing.expect(other.canceled and other.owner == null);
    shutdown();
    try std.testing.expect(first.owner != null and first.calls == 0);
    finishPrompt("transfer");
    try std.testing.expect(first.owner == null and first.calls == 0);
    try std.testing.expect(active_prompt == null and takePrompt() == null);
}

test "closing the only Default prompt host cancels a joined web retry once" {
    var chooser = TestReceiver{};
    var page = TestReceiver{};
    defer finishTestJobs();
    const work = try chooser.waiting();
    const retry = try page.waiting();
    retry.host = null;
    retry.interactive = false;
    retry.request = .{ .reconnect = .{ .target = try coordinator.Target.init(.user, 1, "http://localhost/") } };
    try std.testing.expect(flight(retry.request) == flight(work.request));
    join(work, retry);
    work.outcome = .{ .user_incompatible = try allocator.dupeSentinel(u8, "0.0.1", 0) };
    deliver(work);
    chooser.host = .ready;
    active_prompt = takePrompt() orelse return error.MissingConfirmation;
    chooser.host.close();
    try std.testing.expect(page.calls == 0 and page.owner != null);
    finishPrompt("transfer");
    try std.testing.expect(chooser.calls == 0 and page.calls == 1 and page.canceled);
    try std.testing.expect(chooser.owner == null and page.owner == null);
    try std.testing.expect(active_prompt == null and pending_prompt == null);
}
