//! Native gettext catalog for the GTK client. The catalog lives under the
//! executable's install prefix, so `just app::build` and installed copies agree.
const std = @import("std");
const glib = @import("glib");
const names = @import("names.zig");
const domain = names.gettext_domain;

/// Binds the catalog before GTK starts, using the current locale.
pub fn init() !void {
    // Linux locale.h: LC_ALL = 6. Initialize before GTK reads translated strings.
    if (setlocale(6, "") == null) _ = setlocale(6, "C.UTF-8");
    const executable = glib.fileReadLink("/proc/self/exe", null) orelse return error.NoExecutablePath;
    defer glib.free(executable);
    const bin = std.fs.path.dirname(std.mem.span(executable)) orelse return error.NoExecutableDirectory;
    const prefix = std.fs.path.dirname(bin) orelse return error.NoInstallPrefix;
    const path = try std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/share/locale", .{prefix}, 0);
    defer std.heap.page_allocator.free(path);
    _ = bindtextdomain(domain, path) orelse return error.TranslationInitFailed;
    _ = bind_textdomain_codeset(domain, "UTF-8") orelse return error.TranslationInitFailed;
    _ = textdomain(domain) orelse return error.TranslationInitFailed;
}

/// Returns borrowed gettext storage (or msgid at comptime); callers must not free it.
pub fn _(msgid: [:0]const u8) [:0]const u8 {
    if (@inComptime()) return msgid;
    return std.mem.sliceTo(dgettext(domain, msgid), 0);
}

/// Marks static metadata for extraction; translate it when displaying it.
pub fn N_(msgid: [:0]const u8) [:0]const u8 {
    return msgid;
}

/// C `setlocale`: picks a category (`LC_ALL` is 6) and returns the resulting
/// locale name, or null when the locale is unavailable.
extern fn setlocale(c_int, ?[*:0]const u8) ?[*:0]const u8;
/// C `bindtextdomain`: points `domain` at the compiled catalog directory.
extern fn bindtextdomain([*:0]const u8, [*:0]const u8) ?[*:0]const u8;
/// C `bind_textdomain_codeset`: forces the catalog encoding to UTF-8.
extern fn bind_textdomain_codeset([*:0]const u8, [*:0]const u8) ?[*:0]const u8;
/// C `textdomain`: selects the default catalog for `gettext`.
extern fn textdomain([*:0]const u8) ?[*:0]const u8;
/// C `dgettext`: translates `msgid` in an explicit domain, falling back to `msgid`.
extern fn dgettext([*:0]const u8, [*:0]const u8) [*:0]const u8;
