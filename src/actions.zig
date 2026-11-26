const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

/// Describes a SimpleAction callback and its optional parameter and state.
pub fn Def(comptime T: type) type {
    _ = T;
    return struct {
        /// GSimpleAction name registered on the action map.
        name: [:0]const u8,
        /// Callback invoked when the action is activated.
        callback: *const fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void,
        /// Optional GVariant parameter type string for the action.
        parameter_type: ?[:0]const u8 = null,
        /// Optional initial state making the action stateful.
        state: ?*glib.Variant = null,
    };
}

/// Creates an action, connects its callback, and adds it to the map.
pub fn add(comptime T: type, self: *T, map: *gio.ActionMap, def: Def(T)) void {
    const param_type = if (def.parameter_type) |value| glib.VariantType.checked(value) else null;
    const action = if (def.state) |state|
        gio.SimpleAction.newStateful(def.name, param_type, state)
    else
        gio.SimpleAction.new(def.name, param_type);
    _ = gobject.signalConnectData(@ptrCast(@alignCast(action)), "activate", @ptrCast(def.callback), self, null, .{});
    map.addAction(gobject.ext.as(gio.Action, action));
    gobject.Object.unref(@ptrCast(@alignCast(action)));
}
