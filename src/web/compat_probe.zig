//! WebKit compatibility probes scoped to the page that initiated them.
const std = @import("std");
const gio = @import("gio");
const gobject = @import("gobject");
const glib = @import("glib");
const webkit = @import("webkit_abi");
const actions = @import("../actions.zig");
const ManualCompat = @import("../update/matrix_compat.zig").ManualCompat;
const allocator = std.heap.page_allocator;

/// WebKit retains its engine during evaluation, but the page may be destroyed.
const Pending = struct {
    /// Weak reference initialized at its final address.
    owner: gobject.WeakRef,
    /// Navigation that requested the boot version.
    generation: u64,

    /// Captures the owner without extending the page's lifetime.
    fn create(owner: *gobject.Object, generation: u64) !*Pending {
        const pending = try allocator.create(Pending);
        pending.owner.init(owner);
        pending.generation = generation;
        return pending;
    }

    /// Consumes the context and returns a temporary strong reference, if still alive.
    fn take(self: *Pending) ?*gobject.Object {
        defer allocator.destroy(self);
        defer self.owner.clear();
        return self.owner.get();
    }
};

/// Installs the page's property, action and WebKit callbacks using its private state.
pub fn Probe(comptime Self: type, comptime private: anytype) type {
    return struct {
        /// Only the selected page's warning is mirrored by the window.
        pub const title = gobject.ext.defineProperty("compat-title", Self, ?[:0]const u8, .{
            .default = null,
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getTitle }),
        });
        /// Action registered on the page's view group.
        pub const dismiss = actions.Def(Self){ .name = "dismiss-compat", .callback = &onDismiss };

        /// Returns the page's current warning for the property getter.
        fn getTitle(self: *Self) ?[:0]const u8 {
            return private(self).compat.title();
        }

        /// Keeps a dismissed warning hidden across transfers.
        fn onDismiss(_: *gio.SimpleAction, _: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
            const self: *Self = @ptrCast(@alignCast(data.?));
            private(self).compat.dismiss();
            gobject.ext.as(gobject.Object, self).notify("compat-title");
        }

        /// Only navigation and unbinding invalidate a probe. A transfer keeps it alive.
        pub fn reset(self: *Self) void {
            const state = private(self);
            const visible = state.compat.title() != null;
            state.compat.reset();
            if (visible and !state.disposed) gobject.ext.as(gobject.Object, self).notify("compat-title");
        }

        /// Evaluates the boot version on the engine that finished loading.
        pub fn start(self: *Self, engine: *webkit.WebView) void {
            const state = private(self);
            const target = state.target orelse return;
            if (state.disposed or target.source != .manual) return;
            const pending = Pending.create(gobject.ext.as(gobject.Object, self), state.compat.generation) catch return;
            webkit.evalBootVersion(engine, pending, &onVersion);
        }

        /// Keeps the page alive through notification and copies the borrowed version.
        fn onVersion(context: ?*anyopaque, version: ?[*:0]const u8) callconv(.c) void {
            const pending: *Pending = @ptrCast(@alignCast(context.?));
            const generation = pending.generation;
            const owner = pending.take() orelse return;
            defer owner.unref();
            const raw = version orelse return;
            const state = private(@as(*Self, @ptrCast(@alignCast(owner))));
            if (state.disposed or raw[0] == 0) return;
            const source = if (state.target) |target| target.source else null;
            if (!state.compat.accepts(generation, source)) return;
            if (state.compat.apply(generation, source, ManualCompat.unverified(std.mem.span(raw)))) {
                owner.notify("compat-title");
            }
        }
    };
}

test "Pending holds the owner only while delivering a result" {
    const late = blk: {
        const owner = gobject.ext.as(gobject.Object, gio.Cancellable.new());
        defer owner.unref();
        const first = try Pending.create(owner, 1);
        const held = first.take() orelse return error.MissingOwner;
        defer held.unref();
        try std.testing.expect(held == owner);
        break :blk try Pending.create(owner, 1);
    };
    try std.testing.expect(late.take() == null);
}
