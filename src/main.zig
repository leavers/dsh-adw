const std = @import("std");
const gobject = @import("gobject");
const application = @import("application.zig");
const i18n = @import("i18n.zig");

/// Creates the application, initializes translations, and runs it.
pub fn main(init: std.process.Init) !void {
    const app = try application.Application.create();
    defer gobject.Object.unref(@ptrCast(@alignCast(app)));

    i18n.init() catch {};

    const argv = init.minimal.args.vector;
    const status = app.run(@intCast(argv.len), @ptrCast(@constCast(argv.ptr)));
    if (status != 0) return error.ApplicationFailed;
}

test {
    _ = @import("connect/coordinator.zig");
}
