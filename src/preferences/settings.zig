//! GSettings access for application preferences. The schema ships next to the
//! executable and is copied into `XDG_DATA_HOME` when the installed copy is
//! older than the app.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const names = @import("../names.zig");

const key_mode = "default-mode";
const key_manual_url = "manual-url";
const key_remember = "remember-connection";

pub const hide_header_bar = "hide-header-bar";
pub const system_tray = "system-tray";
pub const custom_fonts = "use-custom-fonts";
pub const serif_font = "serif-font";
pub const sans_font = "sans-serif-font";
pub const mono_font = "monospace-font";

/// Every key the schema must carry; an installed copy can be older than the app.
const required_keys = [_][:0]const u8{ key_mode, key_manual_url, key_remember, hide_header_bar, system_tray, custom_fonts, serif_font, sans_font, mono_font };

/// Returns whether `schema` carries every key in `keys`.
fn schemaHasAllKeys(schema: *gio.SettingsSchema, keys: []const [:0]const u8) bool {
    for (keys) |key| {
        if (gio.SettingsSchema.hasKey(schema, key) == 0) return false;
    }
    return true;
}

/// Returns whether the main schema carries every key this version reads.
fn schemaHasKeys(schema: *gio.SettingsSchema) bool {
    return schemaHasAllKeys(schema, &required_keys);
}

/// Opens `schema_id` from the default schema source, installing the bundled
/// schema under `XDG_DATA_HOME` when missing or lacking any `keys`.
/// Caller owns the returned `SettingsSchema` reference.
pub fn openSchema(schema_id: [*:0]const u8, keys: []const [:0]const u8) !*gio.SettingsSchema {
    const default_source = gio.SettingsSchemaSource.getDefault();
    const system = if (default_source) |source| gio.SettingsSchemaSource.lookup(source, schema_id, 1) else null;
    if (system) |schema| {
        if (schemaHasAllKeys(schema, keys)) return schema;
        installSchema();
    }
    if (lookupInstalledSchema(default_source, schema_id)) |local| {
        if (system) |schema| gio.SettingsSchema.unref(schema);
        return local;
    } else |err| {
        if (system) |schema| return schema;
        return err;
    }
}

/// Looks up `schema_id` in the schema directory next to `/proc/self/exe`.
fn lookupInstalledSchema(parent: ?*gio.SettingsSchemaSource, schema_id: [*:0]const u8) !*gio.SettingsSchema {
    const directory = try installedSchemaDirectory();
    defer std.heap.page_allocator.free(directory);
    const source = gio.SettingsSchemaSource.newFromDirectory(directory, parent, 0, null) orelse
        return error.MissingSchemaSource;
    defer gio.SettingsSchemaSource.unref(source);
    return gio.SettingsSchemaSource.lookup(source, schema_id, 0) orelse return error.MissingSchema;
}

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

/// Reads and writes the application settings.
pub const Store = struct {
    /// Underlying GSettings instance for `io.github.leavers.dsh-adw`.
    settings: *gio.Settings,
    /// Whether the schema carries the custom-font keys.
    fonts_available: bool,
    /// Whether the schema carries the saved-connection key.
    remember_available: bool,
    /// Whether the schema carries the header-bar key.
    header_available: bool,
    /// Whether the schema carries the system-tray key.
    tray_available: bool,

    /// Reads the system schema and installs the bundled copy when it is older.
    pub fn open() !Store {
        const schema = try openSchema(names.app_id, &required_keys);
        defer gio.SettingsSchema.unref(schema);
        return fromSchema(schema);
    }

    /// Wraps a schema and records which optional key sets it carries.
    fn fromSchema(schema: *gio.SettingsSchema) Store {
        return .{
            .settings = gio.Settings.newFull(schema, null, null),
            .fonts_available = schemaHasKeys(schema),
            .remember_available = gio.SettingsSchema.hasKey(schema, key_remember) != 0,
            .header_available = gio.SettingsSchema.hasKey(schema, hide_header_bar) != 0,
            .tray_available = gio.SettingsSchema.hasKey(schema, system_tray) != 0,
        };
    }

    /// Releases the settings object; callers can sync before shutdown.
    pub fn deinit(self: *Store) void {
        gobject.Object.unref(@ptrCast(@alignCast(self.settings)));
        self.* = undefined;
    }

    /// Returns the stored startup mode.
    pub fn readMode(self: *const Store) Mode {
        const value = gio.Settings.getString(self.settings, key_mode);
        defer glib.free(value);
        return Mode.fromName(std.mem.span(value));
    }

    /// Stores the startup mode.
    pub fn writeMode(self: *const Store, mode: Mode) bool {
        return gio.Settings.setString(self.settings, key_mode, mode.name()) != 0;
    }

    /// Stores the address as typed, valid or not.
    pub fn writeManualUrl(self: *const Store, value: [*:0]const u8) bool {
        return gio.Settings.setString(self.settings, key_manual_url, value) != 0;
    }

    /// Returns the stored manual URL without its launch token, or an empty string.
    pub fn readManualUrl(self: *const Store) [:0]u8 {
        const value = gio.Settings.getString(self.settings, key_manual_url);
        defer glib.free(value);
        return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{std.mem.span(value)}, 0) catch unreachable;
    }

    /// Saves the tokenless URL and selects manual mode as one settings batch.
    pub fn saveManual(url: [:0]const u8) bool {
        var batch = open() catch return false;
        defer batch.deinit();
        gio.Settings.delay(batch.settings);
        if (gio.Settings.setString(batch.settings, key_manual_url, url) == 0 or !batch.writeMode(.manual)) {
            gio.Settings.revert(batch.settings);
            return false;
        }
        gio.Settings.apply(batch.settings);
        return true;
    }

    /// Returns whether the chosen connection is saved for the next start.
    pub fn readRemember(self: *const Store) bool {
        return self.remember_available and gio.Settings.getBoolean(self.settings, key_remember) != 0;
    }

    /// Stores whether the chosen connection is saved for the next start.
    pub fn writeRemember(self: *const Store, enabled: bool) void {
        if (self.remember_available) _ = gio.Settings.setBoolean(self.settings, key_remember, @intFromBool(enabled));
    }

    /// Returns whether the header bar should hide until the pointer reaches the top.
    pub fn readHideHeader(self: *const Store) bool {
        return self.header_available and gio.Settings.getBoolean(self.settings, hide_header_bar) != 0;
    }

    /// Returns whether the tray icon is enabled, storing `false` when absent.
    pub fn readTray(self: *const Store) bool {
        return self.tray_available and gio.Settings.getBoolean(self.settings, system_tray) != 0;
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

/// Copies the bundled schema over a stale one under `XDG_DATA_HOME`.
///
/// The installer publishes it there for `gsettings`; an upgrade that skipped
/// the installer, or one installed before a key existed, leaves it behind.
fn installSchema() void {
    const allocator = std.heap.page_allocator;
    const directory = installedSchemaDirectory() catch return;
    defer allocator.free(directory);
    const name = names.app_id ++ ".gschema.xml";
    const source_path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ directory, name }, 0) catch return;
    defer allocator.free(source_path);
    var bundled: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(source_path, &bundled, &length, null) == 0) return;
    defer glib.free(bundled);

    // Owned by GLib; never freed.
    const data = glib.getUserDataDir();
    const target_directory = std.fmt.allocPrintSentinel(allocator, "{s}/glib-2.0/schemas", .{std.mem.span(data)}, 0) catch return;
    defer allocator.free(target_directory);
    if (glib.mkdirWithParents(target_directory, 0o755) != 0) return;
    const target_path = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ target_directory, name }, 0) catch return;
    defer allocator.free(target_path);
    if (glib.fileSetContents(target_path, bundled, @intCast(length), null) == 0) return;
    const argv = [_]?[*:0]u8{ @constCast("glib-compile-schemas"), target_directory, null };
    const list: [*:null]?[*:0]u8 = @ptrCast(@constCast(&argv));
    var err: ?*glib.Error = null;
    defer if (err) |detail| detail.free();
    if (glib.spawnSync(null, list, null, .{ .search_path = true }, null, null, null, null, null, &err) != 0) return;
    std.debug.print("Cannot compile the updated settings schema: {s}\n", .{if (err) |detail| detail.f_message orelse "unknown error" else "unknown error"});
}
