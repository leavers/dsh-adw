const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

pub fn Def(comptime T: type) type {
    _ = T;
    return struct {
        name: [:0]const u8,
        callback: *const fn (*gio.SimpleAction, ?*glib.Variant, ?*anyopaque) callconv(.c) void,
        parameter_type: ?*const glib.VariantType = null,
        state: ?*glib.Variant = null,
    };
}

pub fn add(comptime T: type, self: *T, map: *gio.ActionMap, def: Def(T)) void {
    const action = if (def.state) |state|
        gio.SimpleAction.newStateful(def.name, def.parameter_type, state)
    else
        gio.SimpleAction.new(def.name, def.parameter_type);
    _ = gobject.signalConnectData(@ptrCast(@alignCast(action)), "activate", @ptrCast(def.callback), self, null, .{});
    map.addAction(gobject.ext.as(gio.Action, action));
    gobject.Object.unref(@ptrCast(@alignCast(action)));
}
