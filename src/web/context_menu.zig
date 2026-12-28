//! The menu WebKit shows on a right click, rebuilt as the official desktop
//! client's menu: editing actions inside an editor, copy on a selection, and
//! no menu anywhere else.
const gio = @import("gio");
const gobject = @import("gobject");
const i18n = @import("../shared/i18n.zig");
const menu = @import("menu.zig");
const std = @import("std");
const webkit = @import("webkit_abi");

/// Translated label of `action`.
fn label(action: menu.Action) [:0]const u8 {
    return switch (action) {
        .undo => i18n._("Undo"),
        .redo => i18n._("Redo"),
        .cut => i18n._("Cut"),
        .copy => i18n._("Copy"),
        .paste => i18n._("Paste"),
        .select_all => i18n._("Select All"),
    };
}

/// Rebuilds `context` for the click that produced `hit`. Returns TRUE when the
/// click has nothing to offer, which keeps WebKit from showing any menu.
pub fn populate(view: *webkit.WebView, context: *webkit.ContextMenu, hit: *webkit.HitTestResult, group: *gio.ActionGroup) c_int {
    const editable = webkit.webkit_hit_test_result_context_is_editable(hit) != 0;
    const selection = webkit.webkit_hit_test_result_context_is_selection(hit) != 0;
    const rows = menu.layout(editable, selection);
    if (rows.len == 0) return 1;
    const state = webkit.webkit_web_view_get_editor_state(view);
    webkit.webkit_context_menu_remove_all(context);
    for (rows) |row| switch (row) {
        .separator => webkit.webkit_context_menu_append(context, webkit.webkit_context_menu_item_new_separator()),
        .action => |action| if (editable) {
            appendAction(context, group, action, state);
        } else {
            // Outside an editor the only row is copy, and WebKit's own copy
            // handles the document selection.
            std.debug.assert(action == .copy);
            webkit.webkit_context_menu_append(
                context,
                webkit.webkit_context_menu_item_new_from_stock_action_with_label(webkit.context_menu_copy, label(menu.Action.copy)),
            );
        },
    };
    return 0;
}

/// Appends `action` with the enabled state the editor reports.
fn appendAction(context: *webkit.ContextMenu, group: *gio.ActionGroup, action: menu.Action, state: *webkit.EditorState) void {
    const map: *gio.ActionMap = @ptrCast(@alignCast(group));
    const gaction = gio.ActionMap.lookupAction(map, action.name()) orelse return;
    const simple: *gio.SimpleAction = @ptrCast(@alignCast(gaction));
    const yes = enabled(action, state);
    gio.SimpleAction.setEnabled(simple, @intFromBool(yes));
    webkit.webkit_context_menu_append(context, webkit.webkit_context_menu_item_new_from_gaction(@ptrCast(gaction), label(action), null));
}

/// Whether the editor currently allows `action`.
fn enabled(action: menu.Action, state: *webkit.EditorState) bool {
    const flag: c_int = switch (action) {
        // The page keeps its own undo history, which WebKit cannot report and
        // which the accelerators use too, so these two stay enabled.
        .undo, .redo => 1,
        .cut => webkit.webkit_editor_state_is_cut_available(state),
        .copy => webkit.webkit_editor_state_is_copy_available(state),
        .paste => webkit.webkit_editor_state_is_paste_available(state),
        // WebKit has no query for it; every editor can select all.
        .select_all => 1,
    };
    return flag != 0;
}

/// Runs `action` on the focused editor of `view`. Undo and redo are keydowns the
/// page handles itself, because WebKit's own history ignores the edits the page
/// makes in JavaScript and would undo a different document.
pub fn run(view: *webkit.WebView, action: menu.Action) void {
    switch (action) {
        .undo => press(view, undo),
        .redo => press(view, redo),
        else => webkit.webkit_web_view_execute_editing_command(view, action.command()),
    }
}

/// A Ctrl+Z keydown, which the page turns into its own undo.
const undo = "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'z', code: 'KeyZ', ctrlKey: true, bubbles: true, cancelable: true }))";
/// The same keydown with Shift held, which the page turns into its own redo.
const redo = "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'z', code: 'KeyZ', ctrlKey: true, shiftKey: true, bubbles: true, cancelable: true }))";

/// Sends `script` to the page and drops the value it evaluates to.
fn press(view: *webkit.WebView, script: [:0]const u8) void {
    // The running evaluation keeps `view` alive for the callback.
    webkit.webkit_web_view_evaluate_javascript(view, script.ptr, @intCast(script.len), null, null, null, &onPressed, view);
}

/// Releases the value a press evaluated to.
fn onPressed(_: ?*anyopaque, result: *anyopaque, data: ?*anyopaque) callconv(.c) void {
    const view: *webkit.WebView = @ptrCast(@alignCast(data.?));
    const value = webkit.webkit_web_view_evaluate_javascript_finish(view, result, null) orelse return;
    gobject.Object.unref(@ptrCast(@alignCast(value)));
}
