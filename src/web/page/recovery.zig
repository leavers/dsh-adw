//! Web process recovery belongs to a single page, independent of its dsh service.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const actions = @import("../../shared/actions.zig");
const webkit = @import("webkit_abi");

/// Values exposed by the read-only recovery property.
const Cause = enum(c_uint) {
    /// No prompt.
    none,
    /// The web process remained unresponsive throughout the grace period.
    unresponsive,
    /// The web process crashed.
    crashed,
    /// WebKit stopped the process for exceeding its memory limit.
    exceeded_memory_limit,
};

/// A dismissed cause stays latched until recovery, navigation or a different cause.
pub const State = struct {
    /// Pending one-shot source on the GTK main context.
    timer: c_uint = 0,
    /// Failure currently reported by WebKit.
    cause: Cause = .none,
    /// Whether the user dismissed this failure.
    dismissed: bool = false,

    /// Only visible changes need property notifications.
    fn visible(self: State) c_uint {
        return if (self.dismissed) 0 else @backingInt(self.cause);
    }

    /// Repeated notifications must not restart the five-second grace period.
    fn wait(self: *State, callback: glib.SourceOnceFunc, data: *anyopaque) void {
        if (self.timer == 0 and self.cause == .none) self.timer = glib.timeoutAddOnce(5000, callback, data);
    }

    /// The source removes itself after dispatch.
    fn expire(self: *State, responsive: bool) bool {
        if (self.timer == 0) return false;
        self.timer = 0;
        if (responsive) return false;
        self.cause = .unresponsive;
        return true;
    }

    /// Cancels the borrowed callback before releasing the page.
    fn reset(self: *State) bool {
        const changed = self.visible() != 0;
        if (self.timer != 0) _ = glib.Source.remove(self.timer);
        self.* = .{};
        return changed;
    }

    /// An explicit exit cancels any stall without reporting a crash.
    fn terminated(self: *State, reason: webkit.WebProcessTerminationReason) bool {
        const cause: Cause = switch (reason) {
            .crashed => .crashed,
            .exceeded_memory_limit => .exceeded_memory_limit,
            else => return self.reset(),
        };
        if (self.cause == cause) return false;
        _ = self.reset();
        self.cause = cause;
        return true;
    }

    /// Suppresses repeats for the same incident only.
    fn dismiss(self: *State) bool {
        if (self.visible() == 0) return false;
        self.dismissed = true;
        return true;
    }
};

/// Connects a page's process signals to its native recovery controls.
pub fn Recovery(comptime Self: type, comptime private: anytype, comptime childView: anytype) type {
    return struct {
        /// Mirrored by the window for its selected page.
        pub const property = gobject.ext.defineProperty("recovery", Self, c_uint, .{
            .minimum = 0,
            .maximum = @backingInt(Cause.exceeded_memory_limit),
            .default = 0,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .getter = &getRecovery }),
        });
        /// Action installed on the page's view group.
        pub const dismiss = actions.Def(Self){ .name = "dismiss-recovery", .callback = &onDismiss };

        /// Returns zero when the current incident is hidden.
        fn getRecovery(self: *Self) c_uint {
            return private(self).recovery.visible();
        }

        /// Both signal handlers disconnect with the owning page.
        pub fn connect(self: *Self, engine: *gobject.Object) void {
            const owner = gobject.ext.as(gobject.Object, self);
            _ = gobject.signalConnectObject(@ptrCast(engine), "notify::is-web-process-responsive", @ptrCast(&onResponsive), owner, .{});
            _ = gobject.signalConnectObject(@ptrCast(engine), "web-process-terminated", @ptrCast(&onTerminated), owner, .{});
        }

        /// Cancel pending work even when disposal has already started.
        pub fn reset(self: *Self) void {
            const state = private(self);
            if (state.recovery.reset() and !state.disposed) gobject.ext.as(gobject.Object, self).notify("recovery");
        }

        /// Recovery during the grace period needs no prompt.
        fn onResponsive(engine: *webkit.WebView, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
            const state = private(self);
            if (state.disposed) return;
            if (webkit.webkit_web_view_get_is_web_process_responsive(engine) != 0) return reset(self);
            state.recovery.wait(&onTimeout, self);
        }

        /// Check WebKit again in case a property notification is still queued.
        fn onTimeout(data: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data.?));
            const state = private(self);
            const responsive = state.disposed or if (childView(self)) |engine|
                webkit.webkit_web_view_get_is_web_process_responsive(engine) != 0
            else
                true;
            if (state.recovery.expire(responsive)) gobject.ext.as(gobject.Object, self).notify("recovery");
        }

        /// Process exits supersede the grace period immediately.
        fn onTerminated(_: *webkit.WebView, reason: webkit.WebProcessTerminationReason, self: *Self) callconv(.c) void {
            const state = private(self);
            if (!state.disposed and state.recovery.terminated(reason)) gobject.ext.as(gobject.Object, self).notify("recovery");
        }

        /// Dismissing a prompt leaves the document untouched.
        fn onDismiss(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data.?));
            if (private(self).recovery.dismiss()) gobject.ext.as(gobject.Object, self).notify("recovery");
        }
    };
}

/// Simulates a web process still unresponsive at dispatch.
fn expireUnresponsive(data: ?*anyopaque) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(data.?));
    _ = state.expire(false);
}

test "Recovery waits five seconds once and cancels the source on a short stall" {
    var page: State = .{};
    defer _ = page.reset();
    const start = glib.getMonotonicTime();
    page.wait(&expireUnresponsive, &page);
    const source = glib.MainContext.findSourceById(null, page.timer).ref();
    defer source.unref();
    try std.testing.expect(source.getReadyTime() >= start + 5_000_000);
    try std.testing.expect(source.getReadyTime() <= glib.getMonotonicTime() + 5_000_000);
    page.wait(&expireUnresponsive, &page);
    try std.testing.expectEqual(source.getId(), page.timer);
    try std.testing.expectEqual(0, page.visible());
    try std.testing.expect(!page.reset());
    try std.testing.expect(source.isDestroyed() != 0);
    try std.testing.expect(!page.expire(false));
    try std.testing.expectEqual(0, page.visible());
}

test "Recovery rechecks responsiveness at dispatch before showing a prompt" {
    var page: State = .{ .timer = 1 };
    try std.testing.expect(!page.expire(true));
    try std.testing.expectEqual(0, page.timer);
    try std.testing.expectEqual(0, page.visible());
}

test "Recovery dismisses one sustained stall per page until responsiveness returns" {
    var page: State = .{};
    defer _ = page.reset();
    page.wait(&expireUnresponsive, &page);
    glib.MainContext.findSourceById(null, page.timer).setReadyTime(0);
    _ = glib.MainContext.iteration(null, 0);
    try std.testing.expectEqual(1, page.visible());
    try std.testing.expect(page.dismiss());
    try std.testing.expect(!page.dismiss());
    page.wait(&expireUnresponsive, &page);
    try std.testing.expectEqual(0, page.timer);
    try std.testing.expectEqual(0, page.visible());
    try std.testing.expect(!page.reset());
    page.wait(&expireUnresponsive, &page);
    try std.testing.expect(page.timer != 0);
}

test "Recovery supersedes pending stalls on termination and ignores intentional exits" {
    var page: State = .{};
    defer _ = page.reset();
    page.wait(&expireUnresponsive, &page);
    try std.testing.expect(page.terminated(.crashed));
    try std.testing.expectEqual(0, page.timer);
    try std.testing.expectEqual(2, page.visible());
    try std.testing.expect(!page.terminated(.crashed));
    try std.testing.expect(page.dismiss());
    try std.testing.expect(!page.terminated(.crashed));
    try std.testing.expectEqual(0, page.visible());
    try std.testing.expect(page.terminated(.exceeded_memory_limit));
    try std.testing.expectEqual(3, page.visible());
    try std.testing.expect(page.reset());
    try std.testing.expectEqual(0, page.visible());
    page.wait(&expireUnresponsive, &page);
    try std.testing.expect(!page.terminated(.terminated_by_api));
    try std.testing.expectEqual(0, page.timer);
    try std.testing.expectEqual(0, page.visible());
}
