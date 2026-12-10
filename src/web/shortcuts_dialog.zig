//! The window's shortcut reference. Titles live here; accelerators are looked
//! up from the actions, so `application.zig` stays the only place that sets them.
const adw = @import("adw");
const gobject = @import("gobject");
const i18n = @import("../i18n.zig");

/// One row of a section: its title and the action whose accelerator it shows.
const Entry = struct {
    /// Row title, translated when the dialog is built.
    title: [:0]const u8,
    /// Fully qualified action name; `Adw.ShortcutsItem` looks the accelerator up.
    action: [:0]const u8,
};

/// A titled section of the dialog.
const Group = struct {
    /// Section title, translated when the dialog is built.
    title: [:0]const u8,
    /// Rows shown under the section title.
    entries: []const Entry,
};

/// The dialog contents, in display order.
const groups = [_]Group{
    .{
        .title = i18n.N_("General"),
        .entries = &.{
            .{ .title = i18n.N_("New Window"), .action = "win.new-window" },
            .{ .title = i18n.N_("Preferences"), .action = "win.preferences" },
            .{ .title = i18n.N_("Keyboard Shortcuts"), .action = "win.shortcuts" },
            .{ .title = i18n.N_("About dsh-adw"), .action = "win.about" },
            .{ .title = i18n.N_("Quit"), .action = "app.quit" },
        },
    },
    .{
        .title = i18n.N_("Navigation"),
        .entries = &.{
            .{ .title = i18n.N_("Reload"), .action = "win.reload" },
            .{ .title = i18n.N_("Reload Bypassing Cache"), .action = "win.reload-bypass-cache" },
        },
    },
    .{
        .title = i18n.N_("Tabs"),
        .entries = &.{
            .{ .title = i18n.N_("New Tab"), .action = "win.new-tab" },
            .{ .title = i18n.N_("Close Current Tab"), .action = "win.close-current-view" },
            .{ .title = i18n.N_("Reopen Closed Tab"), .action = "win.restore-tab" },
            .{ .title = i18n.N_("View Open Tabs"), .action = "win.open-tab-overview" },
            .{ .title = i18n.N_("Move Current Tab Left"), .action = "win.tab-move-left" },
            .{ .title = i18n.N_("Move Current Tab Right"), .action = "win.tab-move-right" },
        },
    },
    .{
        .title = i18n.N_("View"),
        .entries = &.{
            .{ .title = i18n.N_("Zoom In"), .action = "win.zoom-in" },
            .{ .title = i18n.N_("Zoom Out"), .action = "win.zoom-out" },
            .{ .title = i18n.N_("Reset Zoom"), .action = "win.zoom-reset" },
            .{ .title = i18n.N_("Fullscreen"), .action = "win.fullscreen" },
        },
    },
};

/// Presents the shortcut reference modally within `window`.
pub fn present(window: *adw.ApplicationWindow) void {
    if (adw.ApplicationWindow.getVisibleDialog(window) != null) return;
    const dialog = adw.ShortcutsDialog.new();
    const object = gobject.ext.as(gobject.Object, dialog);
    _ = gobject.Object.refSink(object);
    defer gobject.Object.unref(object);
    for (groups) |group| {
        const section = adw.ShortcutsSection.new(i18n._(group.title));
        for (group.entries) |entry| {
            adw.ShortcutsSection.add(section, adw.ShortcutsItem.newFromAction(i18n._(entry.title), entry.action));
        }
        adw.ShortcutsDialog.add(dialog, section);
    }
    adw.Dialog.present(adw.ShortcutsDialog.as(dialog, adw.Dialog), @ptrCast(window));
}
