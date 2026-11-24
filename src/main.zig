const std = @import("std");
const gio = @import("gio");
const application = @import("application.zig");

pub fn main(init: std.process.Init) !void {
    const app = try application.Application.create();
    defer app.release();

    const argv = init.minimal.args.vector;
    const status = app.run(@intCast(argv.len), @ptrCast(@constCast(argv.ptr)));
    if (status != 0) return error.ApplicationFailed;
}
