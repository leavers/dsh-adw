//! Maps Pango font choices to the WebKit settings supported by the engine.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const pango = @import("pango");
const settings = @import("../preferences/settings.zig");
const webkit = @import("webkit_abi");

/// Applies the stored font choices to a view's WebKit settings, or clears them.
pub fn apply(view: *webkit.WebView, store: *gio.Settings) void {
    const target: *gobject.Object = @ptrCast(@alignCast(webkit.webkit_web_view_get_settings(view)));
    if (gio.Settings.getBoolean(store, settings.custom_fonts) == 0) {
        inline for (.{ "default-font-family", "serif-font-family", "sans-serif-font-family", "monospace-font-family", "default-font-size", "default-monospace-font-size" }) |property| {
            reset(target, property);
        }
        return;
    }

    const serif = description(store, settings.serif_font);
    defer pango.FontDescription.free(serif);
    const sans = description(store, settings.sans_font);
    defer pango.FontDescription.free(sans);
    const mono = description(store, settings.mono_font);
    defer pango.FontDescription.free(mono);

    setFamily(target, "default-font-family", serif);
    setFamily(target, "serif-font-family", serif);
    setFamily(target, "sans-serif-font-family", sans);
    setFamily(target, "monospace-font-family", mono);
    setSize(target, "default-font-size", serif);
    setSize(target, "default-monospace-font-size", mono);
}

/// Reads a stored font string as a `Pango.FontDescription`.
fn description(store: *gio.Settings, key: [*:0]const u8) *pango.FontDescription {
    const text = gio.Settings.getString(store, key);
    defer glib.free(text);
    return pango.FontDescription.fromString(text);
}

/// Restores a WebKit font property to its class default.
fn reset(target: *gobject.Object, property: [*:0]const u8) void {
    const class: *gobject.ObjectClass = @ptrCast(@alignCast(target.f_g_type_instance.f_g_class.?));
    const spec = gobject.ObjectClass.findProperty(class, property);
    gobject.Object.setProperty(target, property, gobject.ParamSpec.getDefaultValue(spec));
}

/// Sets the property to the description's family, or resets it when unset.
fn setFamily(target: *gobject.Object, property: [*:0]const u8, desc: *pango.FontDescription) void {
    const family = pango.FontDescription.getFamily(desc) orelse return reset(target, property);
    if (std.mem.span(family).len == 0) return reset(target, property);
    gobject.Object.set(target, property, family, @as(?[*:0]const u8, null));
}

/// Sets the property to the description's size in pixels, or resets it.
fn setSize(target: *gobject.Object, property: [*:0]const u8, desc: *pango.FontDescription) void {
    const size = @divTrunc(pango.FontDescription.getSize(desc), pango.SCALE);
    if (size <= 0) return reset(target, property);
    const pixels: c_uint = if (pango.FontDescription.getSizeIsAbsolute(desc) != 0)
        @intCast(size)
    else
        webkit.webkit_settings_font_size_to_pixels(@intCast(size));
    gobject.Object.set(target, property, pixels, @as(?[*:0]const u8, null));
}
