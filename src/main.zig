const std = @import("std");
const gobject = @import("gobject");
const application = @import("application.zig");
const build_options = @import("build_options");
const i18n = @import("i18n.zig");

/// Creates the application, initializes translations, and runs it.
pub fn main(init: std.process.Init) !void {
    // Answered before GTK starts: packaging smoke tests run it without a display.
    for (init.minimal.args.vector[1..]) |arg| {
        if (std.mem.eql(u8, std.mem.span(arg), "--version")) {
            try std.Io.File.stdout().writeStreamingAll(init.io, "dsh-adw " ++ build_options.version ++ "\n");
            return;
        }
    }

    const app = try application.Application.create();
    defer gobject.Object.unref(@ptrCast(@alignCast(app)));

    i18n.init() catch {};

    const argv = init.minimal.args.vector;
    const status = app.run(@intCast(argv.len), @ptrCast(@constCast(argv.ptr)));
    if (status != 0) return error.ApplicationFailed;
}
