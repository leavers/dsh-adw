//! Menu rows of the official desktop client, kept free of GTK so the layout
//! can be tested on its own.
const std = @import("std");

/// An entry that runs one of the view's editing actions.
pub const Action = enum {
    /// Reverse the last edit.
    undo,
    /// Repeat an undone edit.
    redo,
    /// Move the selection to the clipboard.
    cut,
    /// Copy the selection to the clipboard.
    copy,
    /// Insert the clipboard at the caret.
    paste,
    /// Select the whole editable region.
    select_all,

    /// Name of the matching `view.*` action.
    pub fn name(self: Action) [:0]const u8 {
        return switch (self) {
            .undo => "undo",
            .redo => "redo",
            .cut => "cut",
            .copy => "copy",
            .paste => "paste",
            .select_all => "select-all",
        };
    }

    /// WebKit editing command the action runs.
    pub fn command(self: Action) [:0]const u8 {
        return switch (self) {
            .undo => "Undo",
            .redo => "Redo",
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .select_all => "SelectAll",
        };
    }
};

/// One row of the menu.
pub const Item = union(enum) {
    /// A row that runs an editing action.
    action: Action,
    /// A line between groups of actions.
    separator,
};

/// Menu rows for a right click, matching the official client.
pub fn layout(editable: bool, selection: bool) []const Item {
    if (editable) return &editor;
    if (selection) return &selection_only;
    return &.{};
}

const editor = [_]Item{
    .{ .action = .undo },
    .{ .action = .redo },
    .separator,
    .{ .action = .cut },
    .{ .action = .copy },
    .{ .action = .paste },
    .separator,
    .{ .action = .select_all },
};

const selection_only = [_]Item{.{ .action = .copy }};

test "layout matches the official client" {
    try std.testing.expectEqual(@as(usize, 8), layout(true, false).len);
    try std.testing.expectEqual(@as(usize, 8), layout(true, true).len);
    try std.testing.expectEqual(@as(usize, 1), layout(false, true).len);
    try std.testing.expectEqual(@as(usize, 0), layout(false, false).len);
    try std.testing.expectEqual(Item{ .action = .undo }, layout(true, false)[0]);
    try std.testing.expectEqual(Item.separator, layout(true, false)[2]);
    try std.testing.expectEqual(Item{ .action = .copy }, layout(false, true)[0]);
}
