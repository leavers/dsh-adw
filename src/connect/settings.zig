//! GSettings access for the startup connection choice. The schema is installed
//! next to the executable so `zig-out` runs work without a system install.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const names = @import("../names.zig");

const key_mode = "default-mode";
const key_manual_url = "manual-url";

/// How dsh-adw connects to a `dsh web` instance at startup.
pub const Mode = enum {
    /// No saved startup mode; show the setup page.
    none,
    /// Connect to a user-specified HTTP(S) URL.
    manual,
    /// Connect to or start the user's local `dsh web` installation.
    user_dsh,
    /// Connect to or install the application's built-in `dsh web` runtime.
    builtin_dsh,

    /// Returns the string that the schema stores for this mode.
    pub fn name(self: Mode) [:0]const u8 {
        return switch (self) {
            .none => "none",
            .manual => "manual",
            .user_dsh => "user-dsh",
            .builtin_dsh => "builtin-dsh",
        };
    }

    /// Parses a stored mode, falling back to `none` for unknown values.
    pub fn fromName(value: []const u8) Mode {
        inline for (comptime std.enums.values(Mode)) |mode| {
            if (std.mem.eql(u8, value, mode.name())) return mode;
        }
        return .none;
    }
};

/// Reads and writes the startup connection choice.
pub const Store = struct {
    /// Underlying GSettings instance for `io.github.leavers.DshAdw`.
    settings: *gio.Settings,
    /// Optional non-default schema source loaded from the install prefix.
    source: ?*gio.SettingsSchemaSource = null,

    /// Opens the schema, loading it from the install prefix when unknown.
    pub fn open() !Store {
        const default_source = gio.SettingsSchemaSource.getDefault() orelse return error.MissingSchemaSource;
        const found = if (gio.SettingsSchemaSource.lookup(default_source, names.app_id, 1) != null)
            .{ default_source, null }
        else blk: {
            const directory = try installedSchemaDirectory();
            defer std.heap.page_allocator.free(directory);
            const source = gio.SettingsSchemaSource.newFromDirectory(directory, default_source, 0, null) orelse
                return error.MissingSchemaSource;
            break :blk .{ source, source };
        };
        const schema = gio.SettingsSchemaSource.lookup(found[0], names.app_id, 1) orelse {
            if (found[1]) |source| gio.SettingsSchemaSource.unref(source);
            return error.MissingSchema;
        };
        return .{ .settings = gio.Settings.newFull(schema, null, null), .source = found[1] };
    }

    /// Flushes pending writes, then releases the settings object and its source.
    pub fn deinit(self: *Store) void {
        gio.Settings.sync();
        gobject.Object.unref(@ptrCast(@alignCast(self.settings)));
        if (self.source) |source| gio.SettingsSchemaSource.unref(source);
        self.* = undefined;
    }

    /// Returns the stored startup mode.
    pub fn readMode(self: *const Store) Mode {
        const value = gio.Settings.getString(self.settings, key_mode);
        defer glib.free(value);
        return Mode.fromName(std.mem.span(value));
    }

    /// Stores the startup mode.
    pub fn writeMode(self: *const Store, mode: Mode) void {
        _ = gio.Settings.setString(self.settings, key_mode, mode.name());
    }

    /// Returns the stored manual URL without its launch token, or an empty string.
    pub fn readManualUrl(self: *const Store) [:0]u8 {
        const value = gio.Settings.getString(self.settings, key_manual_url);
        defer glib.free(value);
        return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{std.mem.span(value)}, 0) catch unreachable;
    }

    /// Stores the manual URL; callers pass it without the launch token.
    pub fn writeManualUrl(self: *const Store, url: [:0]const u8) void {
        _ = gio.Settings.setString(self.settings, key_manual_url, url);
    }
};

/// Builds `<install prefix>/share/glib-2.0/schemas` from the executable path.
fn installedSchemaDirectory() ![:0]u8 {
    const executable = glib.fileReadLink("/proc/self/exe", null) orelse return error.NoExecutablePath;
    defer glib.free(executable);
    const bin = std.fs.path.dirname(std.mem.span(executable)) orelse return error.NoExecutableDirectory;
    const prefix = std.fs.path.dirname(bin) orelse return error.NoInstallPrefix;
    return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}/share/glib-2.0/schemas", .{prefix}, 0);
}
