//! GSettings access for application preferences. The schema ships next to the
//! executable and is copied into `XDG_DATA_HOME` when the installed copy is
//! older than the app.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

const app_id = build_options.app_id;

const key_mode = "default-mode";
const key_manual_url = "manual-url";
const key_remember = "remember-connection";
const key_user_dsh_path = "user-dsh-path";
const key_detected_dsh_path = "detected-dsh-path";
const key_recent_urls = "recent-urls";
const recent_capacity = 5;

pub const hide_header_bar = "hide-header-bar";
pub const system_tray = "system-tray";
pub const shortcut_bindings = "shortcut-bindings";
pub const background_portal = "background-portal";
pub const custom_fonts = "use-custom-fonts";
pub const serif_font = "serif-font";
pub const sans_font = "sans-serif-font";
pub const mono_font = "monospace-font";
const font_keys = [_][:0]const u8{ custom_fonts, serif_font, sans_font, mono_font };

pub const builtin_auto_update = "builtin-auto-update";
pub const update_channel = "update-channel";
const update_keys = [_][:0]const u8{ builtin_auto_update, update_channel };

/// Every key the schema must carry; an installed copy can be older than the app.
const required_keys = [_][:0]const u8{
    key_mode,
    key_manual_url,
    key_remember,
    key_user_dsh_path,
    key_detected_dsh_path,
    key_recent_urls,
    hide_header_bar,
    system_tray,
    shortcut_bindings,
} ++ font_keys ++ update_keys ++ (if (build_options.flatpak) [_][:0]const u8{background_portal} else [_][:0]const u8{});

/// Returns whether `schema` carries every key in `keys`.
fn schemaHasAllKeys(schema: *gio.SettingsSchema, keys: []const [:0]const u8) bool {
    for (keys) |key| {
        if (gio.SettingsSchema.hasKey(schema, key) == 0) return false;
    }
    return true;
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
    /// Whether the schema carries the background-portal key.
    background_available: bool,
    /// Whether the schema carries the user-dsh-path key.
    user_dsh_path_available: bool,
    /// Whether the schema carries the detected-dsh-path key.
    detected_dsh_path_available: bool,
    /// Whether both built-in update preferences are present.
    updates_available: bool,
    /// Whether the schema carries the recent-URLs key.
    recent_available: bool,
    /// Whether the schema carries the shortcut-bindings key.
    shortcuts_available: bool,

    /// Reads the system schema and installs the bundled copy when it is older.
    pub fn open() !Store {
        const schema = try openSchema(app_id, &required_keys);
        defer gio.SettingsSchema.unref(schema);
        return fromSchema(schema);
    }

    /// Wraps a schema and records which optional key sets it carries.
    fn fromSchema(schema: *gio.SettingsSchema) Store {
        return fromSettings(schema, gio.Settings.newFull(schema, null, null));
    }

    /// Wraps an already-constructed `GSettings` instance against `schema`.
    fn fromSettings(schema: *gio.SettingsSchema, settings_obj: *gio.Settings) Store {
        return .{
            .settings = settings_obj,
            .fonts_available = schemaHasAllKeys(schema, &font_keys),
            .updates_available = schemaHasAllKeys(schema, &update_keys),
            .recent_available = gio.SettingsSchema.hasKey(schema, key_recent_urls) != 0,
            .shortcuts_available = gio.SettingsSchema.hasKey(schema, shortcut_bindings) != 0,
            .remember_available = gio.SettingsSchema.hasKey(schema, key_remember) != 0,
            .header_available = gio.SettingsSchema.hasKey(schema, hide_header_bar) != 0,
            .tray_available = gio.SettingsSchema.hasKey(schema, system_tray) != 0,
            .background_available = gio.SettingsSchema.hasKey(schema, background_portal) != 0,
            .user_dsh_path_available = gio.SettingsSchema.hasKey(schema, key_user_dsh_path) != 0,
            .detected_dsh_path_available = gio.SettingsSchema.hasKey(schema, key_detected_dsh_path) != 0,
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
        return self.readStringKey(key_manual_url, true);
    }

    /// Returns recent tokenless URLs, newest first. Caller frees each entry and the slice.
    pub fn readRecentUrls(self: *const Store) [][:0]u8 {
        if (!self.recent_available) return std.heap.page_allocator.alloc([:0]u8, 0) catch unreachable;
        const raw = gio.Settings.getStrv(self.settings, key_recent_urls);
        const list: [*:null]?[*:0]u8 = @ptrCast(raw);
        var count: usize = 0;
        while (list[count]) |_| count += 1;
        const urls = std.heap.page_allocator.alloc([:0]u8, count) catch unreachable;
        for (0..count) |i| {
            urls[i] = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{std.mem.span(list[i].?)}, 0) catch unreachable;
            glib.free(list[i]);
        }
        glib.free(@ptrCast(raw));
        return urls;
    }

    /// Records a tokenless URL as most recent, parented; at most five are kept.
    pub fn recordRecentUrl(self: *const Store, url: [:0]const u8) bool {
        if (!self.recent_available or url.len == 0) return false;
        const old = self.readRecentUrls();
        defer freeRecentUrls(old);
        var entries: [recent_capacity][*:0]const u8 = undefined;
        var count: usize = 0;
        entries[count] = url.ptr;
        count += 1;
        for (old) |entry| {
            if (count >= recent_capacity) break;
            if (std.mem.eql(u8, entry, url)) continue;
            entries[count] = entry.ptr;
            count += 1;
        }
        var terminated: [recent_capacity + 1]?[*:0]const u8 = undefined;
        for (0..count) |i| terminated[i] = entries[i];
        terminated[count] = null;
        const ok = gio.Settings.setStrv(self.settings, key_recent_urls, @ptrCast(&terminated)) != 0;
        if (ok) gio.Settings.sync();
        return ok;
    }

    /// Removes all exact matches and keeps the first five remaining URLs.
    /// Returns true on success or no match (without writing), and false for a
    /// missing key, an empty URL or a failed write.
    pub fn removeRecentUrl(self: *const Store, url: [:0]const u8) bool {
        if (!self.recent_available or url.len == 0) return false;
        const old = self.readRecentUrls();
        defer freeRecentUrls(old);
        var entries: [recent_capacity + 1]?[*:0]const u8 = undefined;
        var count: usize = 0;
        var matched = false;
        for (old) |entry| {
            if (std.mem.eql(u8, entry, url)) {
                matched = true;
            } else if (count < recent_capacity) {
                entries[count] = entry.ptr;
                count += 1;
            }
        }
        if (!matched) return true;
        entries[count] = null;
        const ok = gio.Settings.setStrv(self.settings, key_recent_urls, @ptrCast(&entries)) != 0;
        if (ok) gio.Settings.sync();
        return ok;
    }

    /// Frees the recent URL strings and the slice returned by `readRecentUrls`.
    pub fn freeRecentUrls(urls: [][:0]u8) void {
        for (urls) |url| std.heap.page_allocator.free(url);
        std.heap.page_allocator.free(urls);
    }

    /// Returns the user-configured `dsh` path, or an empty string when unset.
    pub fn readUserDshPath(self: *const Store) [:0]u8 {
        return self.readStringKey(key_user_dsh_path, self.user_dsh_path_available);
    }

    /// Stores the user-configured `dsh` path when it differs from the current value.
    pub fn writeUserDshPath(self: *const Store, value: [:0]const u8) bool {
        return self.writeStringKeyIfChanged(key_user_dsh_path, self.user_dsh_path_available, value);
    }

    /// Returns the last `dsh` path detected from an interactive shell, or empty string.
    pub fn readDetectedDshPath(self: *const Store) [:0]u8 {
        return self.readStringKey(key_detected_dsh_path, self.detected_dsh_path_available);
    }

    /// Stores the detected `dsh` path when it differs from the current value.
    pub fn writeDetectedDshPath(self: *const Store, value: [:0]const u8) bool {
        return self.writeStringKeyIfChanged(key_detected_dsh_path, self.detected_dsh_path_available, value);
    }

    /// Reads a string key with the page allocator, returning `""` when unavailable.
    fn readStringKey(self: *const Store, key: [*:0]const u8, available: bool) [:0]u8 {
        if (!available) return std.heap.page_allocator.dupeSentinel(u8, "", 0) catch unreachable;
        const value = gio.Settings.getString(self.settings, key);
        defer glib.free(value);
        return std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{std.mem.span(value)}, 0) catch unreachable;
    }

    /// Writes `value` to `key` and flushes via `gio.Settings.sync` only on change.
    fn writeStringKeyIfChanged(self: *const Store, key: [*:0]const u8, available: bool, value: [:0]const u8) bool {
        if (!available) return false;
        const current = self.readStringKey(key, true);
        defer std.heap.page_allocator.free(current);
        if (std.mem.eql(u8, current, value)) return true;
        if (gio.Settings.setString(self.settings, key, value.ptr) == 0) return false;
        gio.Settings.sync();
        return true;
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

    /// Flatpak updates its runtime with the image.
    pub fn updatesSupported(self: *const Store) bool {
        return !build_options.flatpak and self.updates_available;
    }

    /// Whether to prepare and apply built-in dsh updates automatically.
    pub fn readAutoUpdate(self: *const Store) bool {
        return self.updatesSupported() and gio.Settings.getBoolean(self.settings, builtin_auto_update) != 0;
    }

    /// Returns the update channel: "stable", "rc", or "development".
    pub fn readUpdateChannel(self: *const Store) [:0]const u8 {
        if (!self.updatesSupported()) return "rc";
        const value = gio.Settings.getString(self.settings, update_channel);
        defer glib.free(value);
        const text = std.mem.span(value);
        if (std.mem.eql(u8, text, "stable")) return "stable";
        if (std.mem.eql(u8, text, "development")) return "development";
        return "rc";
    }

    /// Returns whether the tray icon is enabled, storing `false` when absent.
    pub fn readTray(self: *const Store) bool {
        return self.tray_available and gio.Settings.getBoolean(self.settings, system_tray) != 0;
    }

    /// Returns whether GNOME Background Apps support can be requested.
    pub fn backgroundSupported(self: *const Store) bool {
        return build_options.flatpak and self.background_available;
    }

    /// Returns whether background running is enabled.
    pub fn readBackground(self: *const Store) bool {
        return self.backgroundSupported() and gio.Settings.getBoolean(self.settings, background_portal) != 0;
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
    const name = app_id ++ ".gschema.xml";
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

test "Store persists dsh paths and built-in update preferences" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const embedded = if (builtin.is_test) @import("test_schemas").compiled else "";
    try tmp.dir.writeFile(io, .{ .sub_path = "gschemas.compiled", .data = embedded });

    const source = gio.SettingsSchemaSource.newFromDirectory(dir, null, 0, null) orelse
        return error.MissingSchemaSource;
    defer gio.SettingsSchemaSource.unref(source);
    const schema = gio.SettingsSchemaSource.lookup(source, app_id, 0) orelse
        return error.MissingSchema;
    defer gio.SettingsSchema.unref(schema);

    const ini_path = try std.fmt.allocPrintSentinel(allocator, "{s}/settings.ini", .{dir}, 0);
    defer allocator.free(ini_path);
    const backend = gio.keyfileSettingsBackendNew(ini_path, "/", null);
    defer gobject.Object.unref(@ptrCast(@alignCast(backend)));

    var store = Store.fromSettings(schema, gio.Settings.newFull(schema, backend, null));
    defer store.deinit();

    try std.testing.expectEqual(!build_options.flatpak, store.updatesSupported());
    try std.testing.expectEqual(!build_options.flatpak, store.readAutoUpdate());
    try std.testing.expectEqualStrings("rc", store.readUpdateChannel());
    try std.testing.expect(gio.Settings.setBoolean(store.settings, "builtin-auto-update", 0) != 0);
    try std.testing.expect(gio.Settings.setString(store.settings, update_channel, "stable") != 0);
    try std.testing.expectEqualStrings("stable", store.readUpdateChannel());
    try std.testing.expect(gio.Settings.setString(store.settings, update_channel, "development") != 0);

    try std.testing.expect(store.user_dsh_path_available);
    try std.testing.expect(store.detected_dsh_path_available);

    const initial_user = store.readUserDshPath();
    defer std.heap.page_allocator.free(initial_user);
    try std.testing.expectEqualStrings("", initial_user);

    try std.testing.expect(store.writeUserDshPath("/home/me/bin/dsh"));
    try std.testing.expect(store.writeUserDshPath("/home/me/bin/dsh"));
    try std.testing.expect(store.writeDetectedDshPath("/home/me/.local/share/pnpm/bin/dsh"));

    var reloaded = Store.fromSettings(schema, gio.Settings.newFull(schema, backend, null));
    defer reloaded.deinit();

    try std.testing.expect(!reloaded.readAutoUpdate());
    if (build_options.flatpak) {
        try std.testing.expectEqualStrings("rc", reloaded.readUpdateChannel());
    } else {
        try std.testing.expectEqualStrings("development", reloaded.readUpdateChannel());
    }

    const user_path = reloaded.readUserDshPath();
    defer std.heap.page_allocator.free(user_path);
    const detected_path = reloaded.readDetectedDshPath();
    defer std.heap.page_allocator.free(detected_path);
    try std.testing.expectEqualStrings("/home/me/bin/dsh", user_path);
    try std.testing.expectEqualStrings("/home/me/.local/share/pnpm/bin/dsh", detected_path);

    try std.testing.expect(reloaded.writeUserDshPath(""));
    const cleared = reloaded.readUserDshPath();
    defer std.heap.page_allocator.free(cleared);
    try std.testing.expectEqualStrings("", cleared);

    try std.testing.expect(!reloaded.removeRecentUrl(""));
    try std.testing.expect(reloaded.removeRecentUrl("missing"));
    try std.testing.expect(gio.Settings.getUserValue(reloaded.settings, key_recent_urls) == null);
    for ([_][:0]const u8{ "a", "b", "c", "d", "e", "f", "d" }) |url| {
        try std.testing.expect(reloaded.recordRecentUrl(url));
    }
    try expectRecentUrls(&reloaded, &.{ "d", "f", "e", "c", "b" });
    try std.testing.expect(reloaded.removeRecentUrl("c"));
    try std.testing.expect(reloaded.removeRecentUrl("missing"));

    var reopened = Store.fromSettings(schema, gio.Settings.newFull(schema, backend, null));
    defer reopened.deinit();
    const remaining = [_][:0]const u8{ "d", "f", "e", "b" };
    try expectRecentUrls(&reopened, &remaining);
    for (remaining, 0..) |url, i| {
        try std.testing.expect(reopened.removeRecentUrl(url));
        try expectRecentUrls(&reopened, remaining[i + 1 ..]);
    }

    const oversized = [_]?[*:0]const u8{ "a", "b", "c", "d", "e", "f", "g", null };
    try std.testing.expect(gio.Settings.setStrv(reopened.settings, key_recent_urls, @ptrCast(&oversized)) != 0);
    try std.testing.expect(reopened.removeRecentUrl("c"));
    try expectRecentUrls(&reopened, &.{ "a", "b", "d", "e", "f" });
}

/// Checks every saved address in display order, including the empty list.
fn expectRecentUrls(store: *const Store, expected: []const [:0]const u8) !void {
    const recent = store.readRecentUrls();
    defer Store.freeRecentUrls(recent);
    try std.testing.expectEqual(expected.len, recent.len);
    for (expected, recent) |url, actual| try std.testing.expectEqualStrings(url, actual);
}

test "Store keeps fonts available when the schema lacks an update key" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "old.gschema.xml", .data =
        \\<schemalist><schema id="io.github.leavers.dsh-adw" path="/io/github/leavers/dsh-adw/">
        \\  <key name="use-custom-fonts" type="b"><default>false</default></key>
        \\  <key name="serif-font" type="s"><default>'Serif 12'</default></key>
        \\  <key name="sans-serif-font" type="s"><default>'Sans 12'</default></key>
        \\  <key name="monospace-font" type="s"><default>'Monospace 10'</default></key>
        \\  <key name="builtin-auto-update" type="b"><default>true</default></key>
        \\</schema></schemalist>
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(dir);
    const compile = try std.process.run(allocator, io, .{ .argv = &.{ "glib-compile-schemas", "--strict", dir } });
    defer allocator.free(compile.stdout);
    defer allocator.free(compile.stderr);
    try std.testing.expect(compile.term == .exited and compile.term.exited == 0);
    const source = gio.SettingsSchemaSource.newFromDirectory(dir, null, 0, null) orelse return error.MissingSchemaSource;
    defer gio.SettingsSchemaSource.unref(source);
    const schema = gio.SettingsSchemaSource.lookup(source, app_id, 0) orelse return error.MissingSchema;
    defer gio.SettingsSchema.unref(schema);
    const backend = gio.memorySettingsBackendNew();
    defer gobject.Object.unref(@ptrCast(@alignCast(backend)));
    var store = Store.fromSettings(schema, gio.Settings.newFull(schema, backend, null));
    defer store.deinit();
    try std.testing.expect(!store.updatesSupported());
    try std.testing.expect(!store.readAutoUpdate());
    try std.testing.expect(!store.updates_available);
    try std.testing.expectEqualStrings("rc", store.readUpdateChannel());
    try std.testing.expect(store.fonts_available);
    try std.testing.expect(!store.removeRecentUrl("missing"));
    try std.testing.expect(!schemaHasAllKeys(schema, &required_keys));
}
