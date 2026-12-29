const std = @import("std");
const gobject = @import("gobject");
const application = @import("application.zig");
const i18n = @import("shared/i18n.zig");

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
    _ = @import("session/coordinator.zig");
    _ = @import("session/job.zig");
    _ = @import("session/background.zig");
    _ = @import("session/monitor.zig");
    _ = @import("session/watch.zig");
    _ = @import("share/proxy.zig");
    _ = @import("share/relay.zig");
    _ = @import("ui/window/chrome/chrome.zig");
    _ = @import("ui/window/connect_content/connect_content.zig");
    _ = @import("web/page/compat_probe.zig");
    _ = @import("web/page/connection.zig");
    _ = @import("web/page/web_view.zig");
    _ = @import("web/page/matrix_compat.zig");
    _ = @import("web/page/recovery.zig");
    _ = @import("connect/builtin_dsh.zig");
    _ = @import("npm/installer.zig");
    _ = @import("update/launch.zig");
    _ = @import("update/slots.zig");
    _ = @import("update/manager.zig");
    _ = @import("update/matrix.zig");
    _ = @import("update/matrix_verify.zig");
}
