const std = @import("std");

/// Chromium's preset browser zoom factors, including exact fractional steps.
const levels = [_]f64{ 0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0, 5.0 };

/// A page-zoom request from a keyboard shortcut or the menu.
pub const Command = enum {
    /// Step to the next smaller preset.
    out,
    /// Return to 100%.
    reset,
    /// Step to the next larger preset.
    in,
};

/// Returns the zoom factor the command selects from `current`.
pub fn next(current: f64, command: Command) f64 {
    const epsilon = 0.000001;
    switch (command) {
        .reset => return 1.0,
        .in => {
            for (levels) |level| if (level > current + epsilon) return level;
            return levels[levels.len - 1];
        },
        .out => {
            var i = levels.len;
            while (i > 0) {
                i -= 1;
                if (levels[i] < current - epsilon) return levels[i];
            }
            return levels[0];
        },
    }
}

test "all zoom presets step in both directions and clamp" {
    for (levels, 0..) |level, i| {
        try std.testing.expectEqual(levels[@min(i + 1, levels.len - 1)], next(level, .in));
        try std.testing.expectEqual(levels[i -| 1], next(level, .out));
        try std.testing.expectEqual(1.0, next(level, .reset));
    }
    try std.testing.expectEqual(1.25, next(1.2, .in));
    try std.testing.expectEqual(1.1, next(1.2, .out));
    try std.testing.expectEqual(0.75, next(0.6666667, .in));
}
