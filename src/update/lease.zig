//! A Linux advisory lock held until the last descriptor closes, including any child's.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const c = std.c;
const Lease = @This();

/// Owned descriptor carrying the advisory lock.
fd: c_int,

/// Takes ownership of fd, even on contention.
pub fn lock(fd: c_int, mode: c_int) !Lease {
    errdefer _ = c.close(fd);
    if (c.flock(fd, mode | c.LOCK.NB) != 0) return if (std.posix.errno(-1) == .AGAIN) error.Busy else error.LockFailed;
    return .{ .fd = fd };
}

/// Transfer this duplicate to SubprocessLauncher.takeFd for explicit mapping.
pub fn childFd(self: Lease) !c_int {
    const fd = c.fcntl(self.fd, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (fd < 0) return error.DupFailed;
    return fd;
}

/// Drop the parent's reference without unlocking a surviving child.
pub fn deinit(self: Lease) void {
    _ = c.close(self.fd);
}

/// One actual dsh-home owner, even when starting the baseline.
pub fn home(root: std.Io.Dir, io: std.Io) !Lease {
    const fd = c.openat(root.handle, "home.lock", .{ .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return error.LockFailed;
    const lease = try Lease.lock(fd, c.LOCK.EX);
    errdefer lease.deinit();
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidFile;
    return lease;
}

/// Retry only the short root lock, never a live process or staging lease.
pub fn transaction(root: std.Io.Dir, io: std.Io, cancel: ?*gio.Cancellable, cancellable: bool) !Lease {
    const deadline = glib.getMonotonicTime() + 1_000_000;
    var delay: c_ulong = 1_000;
    while (true) {
        if (cancellable and cancel != null and cancel.?.isCancelled() != 0) return error.Canceled;
        const dir = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        return Lease.lock(dir.handle, c.LOCK.EX) catch |err| {
            if (err != error.Busy or cancel == null or glib.getMonotonicTime() >= deadline) return err;
            glib.usleep(delay);
            delay = @min(40_000, delay * 2);
            continue;
        };
    }
}
