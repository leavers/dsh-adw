//! Persistent per-origin and per-dsh-home permission store backed by
//! relocatable GSettings (`io.github.leavers.dsh-adw.permissions`) on a
//! `GKeyFileSettingsBackend`.
const std = @import("std");
const builtin = @import("builtin");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");

/// Relocatable GSettings schema ID storing per-scope permissions.
pub const schema_id: [*:0]const u8 = "io.github.leavers.dsh-adw.permissions";

const path_prefix = "/io/github/leavers/dsh-adw/permissions/";
const keyfile_group_prefix = "io/github/leavers/dsh-adw/permissions/";
const key_scope_key = "scope-key";
const key_scope_label = "scope-label";

/// Keys checked when verifying whether an installed schema supports permissions.
pub const required_keys = [_][:0]const u8{
    key_scope_key,
    key_scope_label,
    "microphone",
    "camera",
    "screen",
    "clipboard-read",
    "notifications",
};

/// WebKit permission categories managed by dsh-adw.
pub const Permission = enum {
    /// Audio input (microphone).
    microphone,
    /// Video input (camera).
    camera,
    /// Display capture (screen sharing; allows once, never persisted as allow).
    screen,
    /// Async Clipboard API read access.
    clipboard_read,
    /// Web desktop notifications.
    notifications,

    /// Returns the GSettings key name storing decisions for this permission.
    pub fn key(self: Permission) [:0]const u8 {
        return switch (self) {
            .microphone => "microphone",
            .camera => "camera",
            .screen => "screen",
            .clipboard_read => "clipboard-read",
            .notifications => "notifications",
        };
    }

    /// Maps a W3C Permissions API feature name to a `Permission`.
    pub fn fromQueryName(text: []const u8) ?Permission {
        if (std.mem.eql(u8, text, "microphone")) return .microphone;
        if (std.mem.eql(u8, text, "camera")) return .camera;
        if (std.mem.eql(u8, text, "display-capture")) return .screen;
        if (std.mem.eql(u8, text, "clipboard-read")) return .clipboard_read;
        if (std.mem.eql(u8, text, "notifications")) return .notifications;
        return null;
    }

    /// Screen sharing is never stored as permanently allowed.
    pub fn canStore(self: Permission, decision: Decision) bool {
        return switch (self) {
            .screen => decision != .allow,
            else => true,
        };
    }

    /// Whether "Always Allow" may be offered for this permission.
    pub fn canPersistAllow(self: Permission) bool {
        return self != .screen;
    }
};

/// Unified UI/prompt target mapping one decision or row to one or two permissions.
pub const Target = enum {
    /// Audio input (microphone).
    microphone,
    /// Video input (camera).
    camera,
    /// Combined camera and microphone decided/revoked together.
    camera_and_microphone,
    /// Display capture (screen sharing).
    screen,
    /// Async Clipboard API read access.
    clipboard_read,
    /// Web desktop notifications.
    notifications,

    /// Maps a single stored permission to its `Target`.
    pub fn fromPermission(perm: Permission) Target {
        return switch (perm) {
            .microphone => .microphone,
            .camera => .camera,
            .screen => .screen,
            .clipboard_read => .clipboard_read,
            .notifications => .notifications,
        };
    }

    /// Underlying store permissions affected when deciding or revoking this target.
    pub fn permissions(self: Target) []const Permission {
        return switch (self) {
            .microphone => &.{.microphone},
            .camera => &.{.camera},
            .camera_and_microphone => &.{ .microphone, .camera },
            .screen => &.{.screen},
            .clipboard_read => &.{.clipboard_read},
            .notifications => &.{.notifications},
        };
    }

    /// Whether "Always Allow" may be offered for this target.
    pub fn canPersistAllow(self: Target) bool {
        return self != .screen;
    }
};

/// Saved user decision for a scope and permission.
pub const Decision = enum {
    /// Always allowed without re-prompting.
    allow,
    /// Previously denied; prompts again on later requests with "Deny and Do Not Ask Again".
    deny,
    /// Permanently denied without re-prompting.
    deny_forever,

    /// Returns the GSettings choice string for this decision.
    pub fn name(self: Decision) [:0]const u8 {
        return switch (self) {
            .allow => "allow",
            .deny => "deny",
            .deny_forever => "deny-forever",
        };
    }

    /// Parses a stored GSettings choice string (`null` for `"undecided"` or unknown).
    pub fn fromString(text: []const u8) ?Decision {
        if (std.mem.eql(u8, text, "allow")) return .allow;
        if (std.mem.eql(u8, text, "deny")) return .deny;
        if (std.mem.eql(u8, text, "deny-forever")) return .deny_forever;
        return null;
    }

    /// Whether incoming requests resolve automatically without presenting a prompt.
    pub fn isAutoResolved(self: Decision) bool {
        return self == .allow or self == .deny_forever;
    }
};

/// Scope under which a permission is keyed and shown in dialogs/Preferences.
pub const Scope = struct {
    /// Stable unique key (`scheme://host[:port]` or `dsh-home:<path>`).
    key: []const u8,
    /// Human-readable label shown in dialogs and Preferences.
    label: []const u8,
};

/// Permission binding carried by navigation actions and tab snapshots.
pub const BoundScope = struct {
    /// Origin for which the scope overrides the default site permissions.
    origin: []const u8 = "",
    /// Stable permission key, empty when unbound.
    key: []const u8 = "",
    /// Optional display name, which may contain newlines.
    label: []const u8 = "",

    /// Return an owned string. Never truncate a home path into a different key.
    pub fn encode(allocator: std.mem.Allocator, origin: []const u8, key: []const u8, label: []const u8) ![:0]u8 {
        if (origin.len == 0 or key.len == 0 or origin[0] == '@' or std.mem.indexOfScalar(u8, origin, '\n') != null) return error.InvalidScope;
        // Only multiline Linux paths need a byte count. HTTP origins never start with '@'.
        if (std.mem.indexOfScalar(u8, key, '\n') != null) {
            return std.fmt.allocPrintSentinel(allocator, "@{d}\n{s}\n{s}\n{s}", .{ key.len, origin, key, label }, 0);
        }
        return std.fmt.allocPrintSentinel(allocator, "{s}\n{s}\n{s}", .{ origin, key, label }, 0);
    }

    /// Borrow the fields from text. A missing identity clears the previous binding.
    pub fn decode(text: []const u8) BoundScope {
        var parts = std.mem.splitScalar(u8, text, '\n');
        var origin = parts.next() orelse return .{};
        if (std.mem.startsWith(u8, origin, "@")) {
            const len = std.fmt.parseInt(usize, origin[1..], 10) catch return .{};
            origin = parts.next() orelse return .{};
            const rest = parts.rest();
            if (origin.len == 0 or len == 0 or len >= rest.len or rest[len] != '\n') return .{};
            return .{ .origin = origin, .key = rest[0..len], .label = rest[len + 1 ..] };
        }
        const key = parts.next() orelse return .{};
        if (origin.len == 0 or key.len == 0) return .{};
        return .{ .origin = origin, .key = key, .label = parts.rest() };
    }
};

/// One saved permission record.
pub const Entry = struct {
    /// Stable scope key (`scheme://host[:port]` or `dsh-home:<path>`).
    scope_key: [:0]u8,
    /// Friendly scope label shown in dialogs and Preferences.
    scope_label: [:0]u8,
    /// Permission category.
    permission: Permission,
    /// Persisted user decision.
    decision: Decision,

    /// Releases the owned strings of this entry.
    pub fn deinit(self: Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.scope_key);
        allocator.free(self.scope_label);
    }
};

/// Change observer notified whenever the store mutates.
pub const Listener = struct {
    /// Opaque observer context passed to `callback`.
    context: ?*anyopaque,
    /// Invoked after any store mutation.
    callback: *const fn (?*anyopaque) void,
};

/// Parsed host and optional port from a URI authority.
const HostPort = struct {
    /// Hostname or bracketed IPv6 literal.
    host: []const u8,
    /// Optional non-zero TCP port.
    port: ?u16,
};

/// Splits `authority` (after userinfo removal) into host and optional port.
fn splitAuthorityHostPort(authority: []const u8) ?HostPort {
    if (authority.len == 0) return null;
    if (authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        if (close == 1) return null;
        const tail = authority[close + 1 ..];
        if (tail.len == 0) return .{ .host = authority[0 .. close + 1], .port = null };
        if (tail[0] != ':') return null;
        return .{ .host = authority[0 .. close + 1], .port = parsePort(tail[1..]) orelse return null };
    }
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        if (colon == 0) return null;
        return .{ .host = authority[0..colon], .port = parsePort(authority[colon + 1 ..]) orelse return null };
    }
    return .{ .host = authority, .port = null };
}

/// Normalizes an HTTP(S) URI or serialized origin into `scheme://host[:port]`.
/// Returns `null` for opaque or non-HTTP(S) origins.
pub fn normalizeOrigin(allocator: std.mem.Allocator, raw: []const u8) !?[:0]u8 {
    if (raw.len == 0 or std.mem.eql(u8, raw, "null")) return null;
    const scheme_sep = std.mem.indexOf(u8, raw, "://") orelse return null;
    const scheme_raw = raw[0..scheme_sep];
    const is_https = isAsciiCaseInsensitive(scheme_raw, "https");
    if (!is_https and !isAsciiCaseInsensitive(scheme_raw, "http")) return null;
    const scheme: []const u8 = if (is_https) "https" else "http";

    const rest = raw[scheme_sep + 3 ..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    var authority = rest[0..authority_end];
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        authority = authority[at + 1 ..];
    }
    const parsed = splitAuthorityHostPort(authority) orelse return null;

    const default_port: u16 = if (is_https) 443 else 80;
    const lower_host = try allocator.alloc(u8, parsed.host.len);
    defer allocator.free(lower_host);
    for (parsed.host, 0..) |ch, i| {
        lower_host[i] = std.ascii.toLower(ch);
    }

    if (parsed.port) |port| {
        if (port != default_port) {
            return try std.fmt.allocPrintSentinel(allocator, "{s}://{s}:{d}", .{ scheme, lower_host, port }, 0);
        }
    }
    return try std.fmt.allocPrintSentinel(allocator, "{s}://{s}", .{ scheme, lower_host }, 0);
}

/// Parses a non-zero TCP port.
fn parsePort(text: []const u8) ?u16 {
    if (text.len == 0) return null;
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port == 0) null else port;
}

/// Compares `a` against lowercase ASCII `expected`.
fn isAsciiCaseInsensitive(a: []const u8, expected: []const u8) bool {
    if (a.len != expected.len) return false;
    for (a, expected) |ca, ce| {
        if (std.ascii.toLower(ca) != ce) return false;
    }
    return true;
}

/// Formats a `dsh-home:<abs_path>` scope key, trimming trailing slashes.
pub fn formatHomeKey(allocator: std.mem.Allocator, home_path: []const u8) ![:0]u8 {
    const trimmed = std.mem.trimEnd(u8, home_path, "/");
    const effective = if (trimmed.len == 0) "/" else trimmed;
    return try std.fmt.allocPrintSentinel(allocator, "dsh-home:{s}", .{effective}, 0);
}

/// Classified display label for a saved or active scope.
pub const DisplayLabel = union(enum) {
    /// Synthetic built-in `dsh web` runtime (localized by UI callers).
    builtin: void,
    /// Literal site origin or friendly name (`dsh` for legacy `~/.dsh`).
    text: [:0]const u8,
};

/// Normalizes synthetic scope labels (`~/.dsh` -> `dsh`) for user-visible display.
pub fn displayLabel(label: [:0]const u8) DisplayLabel {
    if (std.mem.eql(u8, label, "Built-in dsh web")) return .builtin;
    if (std.mem.eql(u8, label, "~/.dsh")) return .{ .text = "dsh" };
    return .{ .text = label };
}

/// Formats a deterministic GSettings path for `scope_key` via SHA-256 hex.
fn scopeGSettingsPath(allocator: std.mem.Allocator, scope_key: []const u8) ![:0]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(scope_key, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return try std.fmt.allocPrintSentinel(allocator, "{s}{s}/", .{ path_prefix, hex }, 0);
}

/// Process-wide and test-isolated permission store backed by GSettings.
pub const Store = struct {
    /// Allocator owning `keyfile_path`, `entries`, and `listeners`.
    allocator: std.mem.Allocator,
    /// Relocatable `io.github.leavers.dsh-adw.permissions` schema, if available.
    schema: ?*gio.SettingsSchema = null,
    /// Backing GSettings backend (`keyfile` or `memory`), if available.
    backend: ?*gio.SettingsBackend = null,
    /// Backing `permissions.ini` path for `GKeyFile` enumeration, or `null`.
    keyfile_path: ?[:0]u8 = null,
    /// Saved permission entries.
    entries: std.ArrayList(Entry) = .empty,
    /// Registered mutation listeners.
    listeners: std.ArrayList(Listener) = .empty,

    /// Creates an in-memory store with no persistence backend.
    pub fn initMemory(allocator: std.mem.Allocator) Store {
        return .{ .allocator = allocator };
    }

    /// Opens a GSettings-backed store using `schema`, `backend`, and optional `keyfile_path`.
    /// Retains new references to `schema` and `backend`.
    pub fn openWithBackend(
        allocator: std.mem.Allocator,
        schema: *gio.SettingsSchema,
        backend: *gio.SettingsBackend,
        keyfile_path: ?[:0]const u8,
    ) !Store {
        const owned_path = if (keyfile_path) |path| try allocator.dupeSentinel(u8, path, 0) else null;
        errdefer if (owned_path) |path| allocator.free(path);
        var store = Store{
            .allocator = allocator,
            .schema = gio.SettingsSchema.ref(schema),
            .backend = @ptrCast(@alignCast(gobject.Object.ref(@ptrCast(@alignCast(backend))))),
            .keyfile_path = owned_path,
        };
        errdefer store.deinit();
        try store.load();
        return store;
    }

    /// Opens a `GKeyFileSettingsBackend`-backed store at `keyfile_path` using `schema`.
    pub fn openKeyfileAt(
        allocator: std.mem.Allocator,
        schema: *gio.SettingsSchema,
        keyfile_path: [:0]const u8,
    ) !Store {
        const backend = gio.keyfileSettingsBackendNew(keyfile_path, "/", null);
        defer gobject.Object.unref(@ptrCast(@alignCast(backend)));
        return try openWithBackend(allocator, schema, backend, keyfile_path);
    }

    /// Releases GSettings references, entries, listeners, and the keyfile path.
    pub fn deinit(self: *Store) void {
        for (self.entries.items) |entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.listeners.deinit(self.allocator);
        if (self.keyfile_path) |path| self.allocator.free(path);
        if (self.backend) |backend| gobject.Object.unref(@ptrCast(@alignCast(backend)));
        if (self.schema) |schema| gio.SettingsSchema.unref(schema);
        self.* = undefined;
    }

    /// Returns the saved decision for `(scope_key, perm)`, or `null` if unset.
    pub fn lookup(self: *const Store, scope_key: []const u8, perm: Permission) ?Decision {
        for (self.entries.items) |entry| {
            if (entry.permission == perm and std.mem.eql(u8, entry.scope_key, scope_key)) {
                return entry.decision;
            }
        }
        return null;
    }

    /// Saves or updates a permission decision in GSettings and notifies listeners.
    pub fn set(self: *Store, scope: Scope, perm: Permission, decision: Decision) !void {
        if (!perm.canStore(decision)) return;
        const label_text = if (scope.label.len > 0) scope.label else scope.key;
        try self.persistDecision(scope.key, label_text, perm, decision);

        for (self.entries.items) |*entry| {
            if (entry.permission == perm and std.mem.eql(u8, entry.scope_key, scope.key)) {
                if (!std.mem.eql(u8, entry.scope_label, label_text)) {
                    const next_label = try self.allocator.dupeSentinel(u8, label_text, 0);
                    self.allocator.free(entry.scope_label);
                    entry.scope_label = next_label;
                }
                entry.decision = decision;
                self.notify();
                return;
            }
        }
        try self.appendEntry(.{ .key = scope.key, .label = label_text }, perm, decision);
        self.notify();
    }

    /// Revoke the whole row before notifying listeners, which may free scope_key.
    pub fn revokeTarget(self: *Store, scope_key: []const u8, target: Target) !void {
        if (try self.removePermissions(scope_key, target.permissions())) self.notify();
    }

    /// Clear one scope at a time and publish any completed removals even on error.
    pub fn clearAll(self: *Store) !void {
        const before = self.entries.items.len;
        defer if (self.entries.items.len != before) self.notify();
        while (self.entries.last()) |entry| {
            _ = try self.removePermissions(entry.scope_key, std.enums.values(Permission));
        }
    }

    /// Collect matching indices before freeing any key that may alias scope_key.
    fn removePermissions(self: *Store, scope_key: []const u8, perms: []const Permission) !bool {
        var indices: [std.enums.values(Permission).len]usize = undefined;
        var count: usize = 0;
        var reset_metadata = true;
        for (self.entries.items, 0..) |entry, idx| {
            if (!std.mem.eql(u8, entry.scope_key, scope_key)) continue;
            if (std.mem.indexOfScalar(Permission, perms, entry.permission) == null) {
                reset_metadata = false;
                continue;
            }
            indices[count] = idx;
            count += 1;
        }
        if (count == 0) return false;
        const matches = indices[0..count];
        try self.resetPermissions(scope_key, matches, reset_metadata);
        for (matches) |idx| self.entries.items[idx].deinit(self.allocator);
        self.entries.orderedRemoveMany(matches);
        return true;
    }

    /// Registers a callback invoked after any mutation.
    pub fn addListener(self: *Store, context: ?*anyopaque, callback: *const fn (?*anyopaque) void) !void {
        try self.listeners.append(self.allocator, .{ .context = context, .callback = callback });
    }

    /// Unregisters a previously added listener.
    pub fn removeListener(self: *Store, context: ?*anyopaque, callback: *const fn (?*anyopaque) void) void {
        var idx: usize = self.listeners.items.len;
        while (idx > 0) {
            idx -= 1;
            const item = self.listeners.items[idx];
            if (item.context == context and item.callback == callback) {
                _ = self.listeners.orderedRemove(idx);
            }
        }
    }

    /// Notifies every registered observer.
    fn notify(self: *const Store) void {
        for (self.listeners.items) |listener| {
            listener.callback(listener.context);
        }
    }

    /// Appends an owned entry without notifying listeners.
    fn appendEntry(self: *Store, scope: Scope, perm: Permission, decision: Decision) !void {
        const key_copy = try self.allocator.dupeSentinel(u8, scope.key, 0);
        errdefer self.allocator.free(key_copy);
        const label_text = if (scope.label.len > 0) scope.label else scope.key;
        const label_copy = try self.allocator.dupeSentinel(u8, label_text, 0);
        errdefer self.allocator.free(label_copy);
        try self.entries.append(self.allocator, .{
            .scope_key = key_copy,
            .scope_label = label_copy,
            .permission = perm,
            .decision = decision,
        });
    }

    /// Opens a `GSettings` instance for an explicit relocatable `path`.
    fn openSettingsAtPath(self: *const Store, path: [:0]const u8) ?*gio.Settings {
        const schema = self.schema orelse return null;
        return gio.Settings.newFull(schema, self.backend, path);
    }

    /// Opens a `GSettings` instance at the hashed path for `scope_key`.
    fn openSettingsForScope(self: *const Store, scope_key: []const u8) !?*gio.Settings {
        if (self.schema == null) return null;
        const path = try scopeGSettingsPath(self.allocator, scope_key);
        defer self.allocator.free(path);
        return self.openSettingsAtPath(path);
    }

    /// Ensures the parent directory exists before `GKeyFileSettingsBackend` writes.
    fn ensureParentDirectory(self: *const Store) !void {
        const path = self.keyfile_path orelse return;
        const dir = std.fs.path.dirname(path) orelse return;
        const dir_z = try self.allocator.dupeSentinel(u8, dir, 0);
        defer self.allocator.free(dir_z);
        if (glib.mkdirWithParents(dir_z, 0o700) != 0) return error.DirectoryCreateFailed;
    }

    /// Restricts `permissions.ini` to owner read/write once created.
    fn restrictKeyfilePermissions(self: *const Store) void {
        const path = self.keyfile_path orelse return;
        if (glib.fileTest(path, .{ .exists = true }) != 0) {
            _ = glib.chmod(path, 0o600);
        }
    }

    /// Writes `scope` and `(perm, decision)` to GSettings and flushes the backend.
    fn persistDecision(self: *const Store, scope_key: []const u8, label: []const u8, perm: Permission, decision: Decision) !void {
        try self.ensureParentDirectory();
        const gs = (try self.openSettingsForScope(scope_key)) orelse return;
        defer gobject.Object.unref(@ptrCast(@alignCast(gs)));

        const key_z = try self.allocator.dupeSentinel(u8, scope_key, 0);
        defer self.allocator.free(key_z);
        const label_z = try self.allocator.dupeSentinel(u8, label, 0);
        defer self.allocator.free(label_z);

        gio.Settings.delay(gs);
        if (gio.Settings.setString(gs, key_scope_key, key_z) == 0 or
            gio.Settings.setString(gs, key_scope_label, label_z) == 0 or
            gio.Settings.setString(gs, perm.key(), decision.name()) == 0)
        {
            gio.Settings.revert(gs);
            return error.SaveFailed;
        }
        gio.Settings.apply(gs);
        gio.Settings.sync();
        self.restrictKeyfilePermissions();
    }

    /// Discard cached decisions when the backend no longer mirrors the file.
    fn reopenBackend(self: *Store, file: [:0]const u8) void {
        gobject.Object.unref(@ptrCast(@alignCast(self.backend.?)));
        self.backend = gio.keyfileSettingsBackendNew(file, "/", null);
    }

    /// Apply all resets for this scope in one GSettings batch.
    fn resetPermissions(self: *Store, scope_key: []const u8, indices: []const usize, reset_metadata: bool) !void {
        if (self.schema == null) return;
        if (self.keyfile_path) |file| {
            if (glib.fileTest(file, .{ .is_regular = true }) == 0) {
                if (std.posix.errno(std.c.access(file, std.posix.F_OK)) != .NOENT) return error.SaveFailed;
                // Nothing remains on disk. Don't rewrite the old cache on the next save.
                return self.reopenBackend(file);
            }
        }
        const path = try scopeGSettingsPath(self.allocator, scope_key);
        defer self.allocator.free(path);
        const gs = self.openSettingsAtPath(path) orelse return;
        defer gobject.Object.unref(@ptrCast(@alignCast(gs)));

        gio.Settings.delay(gs);
        for (indices) |idx| gio.Settings.reset(gs, self.entries.items[idx].permission.key());
        if (reset_metadata) {
            gio.Settings.reset(gs, key_scope_key);
            gio.Settings.reset(gs, key_scope_label);
        }
        gio.Settings.apply(gs);
        gio.Settings.sync();
        self.restrictKeyfilePermissions();

        // A failed write still clears GSettings' cache. Verify the file before notifying.
        if (self.keyfile_path) |file| {
            errdefer self.reopenBackend(file);
            const kf = glib.KeyFile.new();
            defer glib.KeyFile.unref(kf);
            if (glib.KeyFile.loadFromFile(kf, file, .{}, null) == 0) return error.SaveFailed;
            path[path.len - 1] = 0;
            const group = path[1 .. path.len - 1 :0];
            for (indices) |idx| {
                if (glib.KeyFile.hasKey(kf, group, self.entries.items[idx].permission.key(), null) != 0) return error.SaveFailed;
            }
        }
    }

    /// Enumerates existing groups in `keyfile_path` via `GKeyFile` and reads
    /// each group's values through `GSettings`.
    fn load(self: *Store) !void {
        const path = self.keyfile_path orelse return;
        const kf = glib.KeyFile.new();
        defer glib.KeyFile.unref(kf);
        if (glib.KeyFile.loadFromFile(kf, path, .{}, null) == 0) return;

        var group_count: usize = 0;
        const groups = glib.KeyFile.getGroups(kf, &group_count);
        defer glib.strfreev(@ptrCast(groups));

        for (0..group_count) |idx| {
            const raw_group = groups[idx] orelse continue;
            const group = std.mem.span(raw_group);
            if (!std.mem.startsWith(u8, group, keyfile_group_prefix)) continue;
            const trimmed = std.mem.trimEnd(u8, group, "/");
            const settings_path = try std.fmt.allocPrintSentinel(self.allocator, "/{s}/", .{trimmed}, 0);
            defer self.allocator.free(settings_path);
            try self.loadScopeGroup(settings_path);
        }
    }

    /// Loads saved decisions for one GSettings `settings_path`.
    fn loadScopeGroup(self: *Store, settings_path: [:0]const u8) !void {
        const gs = self.openSettingsAtPath(settings_path) orelse return;
        defer gobject.Object.unref(@ptrCast(@alignCast(gs)));

        const raw_key = gio.Settings.getString(gs, key_scope_key);
        defer glib.free(raw_key);
        const scope_key = std.mem.span(raw_key);
        if (scope_key.len == 0) return;

        const raw_label = gio.Settings.getString(gs, key_scope_label);
        defer glib.free(raw_label);
        const scope_label = std.mem.span(raw_label);

        inline for (comptime std.enums.values(Permission)) |perm| {
            const raw_decision = gio.Settings.getString(gs, perm.key());
            defer glib.free(raw_decision);
            if (Decision.fromString(std.mem.span(raw_decision))) |decision| {
                if (perm.canStore(decision) and self.lookup(scope_key, perm) == null) {
                    try self.appendEntry(.{ .key = scope_key, .label = scope_label }, perm, decision);
                }
            }
        }
    }
};

var shared_schema: ?*gio.SettingsSchema = null;
var shared_store: ?Store = null;

/// Installs an explicit GSettings schema for `shared()` (typically called at startup
/// via `settings.openSchema` so upgraded schemas under `XDG_DATA_HOME` are used).
pub fn setSharedSchema(schema: *gio.SettingsSchema) void {
    if (shared_schema) |prev| gio.SettingsSchema.unref(prev);
    shared_schema = gio.SettingsSchema.ref(schema);
}

/// Resolves the permissions GSettings schema from `setSharedSchema` or default sources.
fn resolveSharedSchema() ?*gio.SettingsSchema {
    if (shared_schema) |schema| return gio.SettingsSchema.ref(schema);
    const default_source = gio.SettingsSchemaSource.getDefault() orelse return null;
    return gio.SettingsSchemaSource.lookup(default_source, schema_id, 1);
}

/// Returns the process-wide permission store backed by `$XDG_DATA_HOME/dsh-adw/data/permissions.ini`.
pub fn shared() *Store {
    if (shared_store) |*store| return store;
    const allocator = std.heap.page_allocator;
    const schema = resolveSharedSchema() orelse {
        shared_store = Store.initMemory(allocator);
        return &shared_store.?;
    };
    defer gio.SettingsSchema.unref(schema);

    const base = std.mem.span(glib.getUserDataDir());
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw/data/permissions.ini", .{base}, 0) catch {
        shared_store = Store.initMemory(allocator);
        return &shared_store.?;
    };
    defer allocator.free(path);

    shared_store = Store.openKeyfileAt(allocator, schema, path) catch Store.initMemory(allocator);
    return &shared_store.?;
}

test "bound scope keeps the wire format and borrows the entire multiline label" {
    const alloc = std.testing.allocator;
    const origin = "http://localhost:3080";
    const key = "dsh-home:/tmp/site";
    const label = "Team\nWorkspace";
    const encoded = try BoundScope.encode(alloc, origin, key, label);
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("http://localhost:3080\ndsh-home:/tmp/site\nTeam\nWorkspace", encoded);
    const decoded = BoundScope.decode(encoded);
    try std.testing.expectEqualStrings(origin, decoded.origin);
    try std.testing.expectEqualStrings(key, decoded.key);
    try std.testing.expectEqualStrings(label, decoded.label);
}

test "bound scope clears missing identities and leaves optional labels to the controller" {
    for ([_][]const u8{
        "",
        "http://host",
        "\nkey\nlabel",
        "http://host\n\nlabel",
        "@bad\nhttp://host\nkey",
        "@99\nhttp://host\nkey",
        "@2\nhttp://host\nkey\nlabel",
    }) |text| {
        const decoded = BoundScope.decode(text);
        try std.testing.expectEqualStrings("", decoded.origin);
        try std.testing.expectEqualStrings("", decoded.key);
    }
    for ([_][]const u8{ "http://host\nkey", "http://host\nkey\n" }) |text| {
        const decoded = BoundScope.decode(text);
        try std.testing.expectEqualStrings("key", decoded.key);
        try std.testing.expectEqualStrings("", decoded.label);
    }
}

test "a newline in a Linux home path does not truncate the permission key" {
    const alloc = std.testing.allocator;
    const key = "dsh-home:/one\ntwo";
    const encoded = try BoundScope.encode(alloc, "http://host", key, "A\nB");
    defer alloc.free(encoded);
    const decoded = BoundScope.decode(encoded);
    try std.testing.expectEqualStrings("http://host", decoded.origin);
    try std.testing.expectEqualStrings(key, decoded.key);
    try std.testing.expectEqualStrings("A\nB", decoded.label);
    try std.testing.expectError(error.InvalidScope, BoundScope.encode(alloc, "http://host\nother", "key", "label"));
}

test "normalizeOrigin standardizes scheme, host, and default ports" {
    const alloc = std.testing.allocator;
    const a = (try normalizeOrigin(alloc, "HTTPS://Example.COM:443/chat?x=1")).?;
    defer alloc.free(a);
    try std.testing.expectEqualStrings("https://example.com", a);

    const b = (try normalizeOrigin(alloc, "http://127.0.0.1:13080/session")).?;
    defer alloc.free(b);
    try std.testing.expectEqualStrings("http://127.0.0.1:13080", b);

    const c = (try normalizeOrigin(alloc, "http://[::1]:80/")).?;
    defer alloc.free(c);
    try std.testing.expectEqualStrings("http://[::1]", c);

    try std.testing.expectEqual(@as(?[:0]u8, null), try normalizeOrigin(alloc, "about:blank"));
    try std.testing.expectEqual(@as(?[:0]u8, null), try normalizeOrigin(alloc, "null"));
}

/// Test listener counting store notifications.
const TestCounter = struct {
    /// Number of observed store mutations.
    count: usize = 0,
    /// Simulate disposal of a row that owns the borrowed key.
    row_key: ?[]u8 = null,
    /// Invalidate the row on the first notification and count every mutation.
    fn onChange(ctx: ?*anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx.?));
        if (self.row_key) |key| @memset(key, 0);
        self.count += 1;
    }
};

test "revoking a combined row finishes before a listener invalidates its key" {
    var store = Store.initMemory(std.testing.allocator);
    defer store.deinit();
    var key = "site".*;
    var counter = TestCounter{ .row_key = &key };
    const scope = Scope{ .key = &key, .label = "Site" };
    try store.set(scope, .camera, .allow);
    try store.set(scope, .microphone, .allow);
    try store.set(.{ .key = "other", .label = "Other" }, .camera, .allow);
    try store.addListener(&counter, TestCounter.onChange);
    try store.revokeTarget(scope.key, .camera_and_microphone);
    try std.testing.expectEqual(null, store.lookup("site", .microphone));
    try std.testing.expectEqual(null, store.lookup("site", .camera));
    try std.testing.expectEqual(.allow, store.lookup("other", .camera));
    try std.testing.expectEqual(1, counter.count);
    try store.revokeTarget("site", .camera_and_microphone);
    try std.testing.expectEqual(1, counter.count);
}

/// Temporary directory and compiled `GSettingsSchema` fixture for unit tests.
const LoadedTestSchema = struct {
    /// Temporary schema directory path owned by caller.
    dir: [:0]u8,
    /// Loaded relocatable permission `GSettingsSchema`.
    schema: *gio.SettingsSchema,
};

/// Loads the compiled schema embedded for unit tests from a temporary directory.
fn openTestSchema(alloc: std.mem.Allocator) !LoadedTestSchema {
    const embedded = if (builtin.is_test) @import("test_schemas").compiled else "";
    const tmp = std.mem.span(glib.getTmpDir());
    const dir = try std.fmt.allocPrintSentinel(alloc, "{s}/dsh-adw-schema-test-{d}", .{ tmp, std.os.linux.getpid() }, 0);
    errdefer alloc.free(dir);
    if (glib.mkdirWithParents(dir, 0o700) != 0) return error.DirectoryCreateFailed;
    const compiled_path = try std.fmt.allocPrintSentinel(alloc, "{s}/gschemas.compiled", .{dir}, 0);
    defer alloc.free(compiled_path);
    if (glib.fileSetContents(compiled_path, embedded.ptr, @intCast(embedded.len), null) == 0) {
        return error.SaveFailed;
    }
    const source = gio.SettingsSchemaSource.newFromDirectory(dir, null, 0, null) orelse return error.MissingSchemaSource;
    defer gio.SettingsSchemaSource.unref(source);
    const schema = gio.SettingsSchemaSource.lookup(source, schema_id, 0) orelse return error.MissingSchema;
    return .{ .dir = dir, .schema = schema };
}

test "GSettings Store persists allow, deny, deny-forever, revokes, and ignores screen allow" {
    const alloc = std.testing.allocator;
    const loaded = try openTestSchema(alloc);
    defer {
        const compiled_path = std.fmt.allocPrintSentinel(alloc, "{s}/gschemas.compiled", .{loaded.dir}, 0) catch null;
        if (compiled_path) |p| {
            _ = glib.unlink(p);
            alloc.free(p);
        }
        _ = glib.rmdir(loaded.dir);
        alloc.free(loaded.dir);
        gio.SettingsSchema.unref(loaded.schema);
    }

    const dir = std.mem.span(glib.getTmpDir());
    const ini_path = try std.fmt.allocPrintSentinel(alloc, "{s}/dsh-adw-perm-test-{d}.ini", .{ dir, std.os.linux.getpid() }, 0);
    defer alloc.free(ini_path);
    defer _ = glib.unlink(ini_path);

    var counter = TestCounter{};

    {
        var store = try Store.openKeyfileAt(alloc, loaded.schema, ini_path);
        defer store.deinit();
        try store.addListener(&counter, &TestCounter.onChange);
        const scope = Scope{ .key = "https://dsh.example.com", .label = "https://dsh.example.com" };
        const scope2 = Scope{ .key = "http://127.0.0.1:36373", .label = "http://127.0.0.1:36373" };
        try store.set(scope, .microphone, .allow);
        try store.set(scope, .camera, .deny);
        try store.set(scope, .notifications, .deny_forever);
        try store.set(scope, .screen, .allow);
        try store.set(scope, .screen, .deny);
        try store.set(scope2, .notifications, .deny_forever);
        try std.testing.expectEqual(@as(?Decision, .allow), store.lookup(scope.key, .microphone));
        try std.testing.expectEqual(@as(?Decision, .deny), store.lookup(scope.key, .camera));
        try std.testing.expectEqual(@as(?Decision, .deny_forever), store.lookup(scope.key, .notifications));
        try std.testing.expectEqual(@as(?Decision, .deny), store.lookup(scope.key, .screen));
        try std.testing.expectEqual(@as(?Decision, .deny_forever), store.lookup(scope2.key, .notifications));
        try std.testing.expectEqual(@as(usize, 5), counter.count);
        store.removeListener(&counter, &TestCounter.onChange);
    }

    {
        // A backend writing a private copy simulates a reset visible only in its cache.
        const copy = try std.fmt.allocPrintSentinel(alloc, "{s}/copy.ini", .{loaded.dir}, 0);
        defer alloc.free(copy);
        try std.Io.Dir.cwd().copyFile(ini_path, .cwd(), copy, std.testing.io, .{});
        defer _ = glib.unlink(copy);
        const backend = gio.keyfileSettingsBackendNew(copy, "/", null);
        defer gobject.Object.unref(@ptrCast(@alignCast(backend)));
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        var reloaded = try Store.openWithBackend(failing.allocator(), loaded.schema, backend, ini_path);
        defer reloaded.deinit();
        try std.testing.expectEqual(@as(usize, 5), reloaded.entries.items.len);
        try std.testing.expectEqual(@as(?Decision, .allow), reloaded.lookup("https://dsh.example.com", .microphone));
        try std.testing.expectEqual(@as(?Decision, .deny), reloaded.lookup("https://dsh.example.com", .camera));
        try std.testing.expectEqual(@as(?Decision, .deny_forever), reloaded.lookup("https://dsh.example.com", .notifications));
        try std.testing.expectEqual(@as(?Decision, .deny), reloaded.lookup("https://dsh.example.com", .screen));
        try std.testing.expectEqual(@as(?Decision, .deny_forever), reloaded.lookup("http://127.0.0.1:36373", .notifications));

        const key = "https://dsh.example.com";
        counter.count = 0;
        try reloaded.addListener(&counter, TestCounter.onChange);
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, reloaded.revokeTarget(key, .camera_and_microphone));
        try std.testing.expectEqual(0, counter.count);
        try std.testing.expectEqual(.allow, reloaded.lookup(key, .microphone));
        try std.testing.expectEqual(.deny, reloaded.lookup(key, .camera));
        failing.fail_index = std.math.maxInt(usize);

        try std.testing.expectError(error.SaveFailed, reloaded.revokeTarget(key, .camera_and_microphone));
        try std.testing.expectEqual(0, counter.count);
        try std.testing.expectEqual(.allow, reloaded.lookup(key, .microphone));
        try std.testing.expectEqual(.deny, reloaded.lookup(key, .camera));
        try reloaded.revokeTarget(key, .camera_and_microphone);
        try std.testing.expectEqual(1, counter.count);
    }

    {
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        var reloaded = try Store.openKeyfileAt(failing.allocator(), loaded.schema, ini_path);
        defer reloaded.deinit();
        const key = "https://dsh.example.com";
        try std.testing.expectEqual(null, reloaded.lookup(key, .microphone));
        try std.testing.expectEqual(null, reloaded.lookup(key, .camera));
        try std.testing.expectEqual(.deny_forever, reloaded.lookup(key, .notifications));
        try reloaded.revokeTarget(key, .notifications);
        try std.testing.expectEqual(null, reloaded.lookup(key, .notifications));
        try std.testing.expectEqual(.deny, reloaded.lookup(key, .screen));
        counter.count = 0;
        try reloaded.addListener(&counter, TestCounter.onChange);
        // Move the failure point until one scope has been committed.
        var budget: usize = 0;
        while (reloaded.entries.items.len == 2) : (budget += 1) {
            try std.testing.expectEqual(0, counter.count);
            failing.fail_index = failing.alloc_index + budget;
            try std.testing.expectError(error.OutOfMemory, reloaded.clearAll());
        }
        try std.testing.expectEqual(1, counter.count);
        try std.testing.expectEqual(1, reloaded.entries.items.len);
        var partial = try Store.openKeyfileAt(alloc, loaded.schema, ini_path);
        defer partial.deinit();
        const remaining = reloaded.entries.items[0];
        try std.testing.expectEqual(1, partial.entries.items.len);
        try std.testing.expectEqual(remaining.decision, partial.lookup(remaining.scope_key, remaining.permission));
        failing.fail_index = std.math.maxInt(usize);
        try reloaded.clearAll();
        try std.testing.expectEqual(2, counter.count);
        try std.testing.expectEqual(@as(usize, 0), reloaded.entries.items.len);
    }

    {
        var after_clear = try Store.openKeyfileAt(alloc, loaded.schema, ini_path);
        defer after_clear.deinit();
        try std.testing.expectEqual(@as(usize, 0), after_clear.entries.items.len);

        // An externally removed file must not leave active grants in memory or cache.
        const site = Scope{ .key = "https://example.com", .label = "Site" };
        try after_clear.set(site, .camera, .allow);
        try after_clear.set(site, .microphone, .allow);
        try std.testing.expectEqual(0, glib.unlink(ini_path));
        counter.count = 0;
        try after_clear.addListener(&counter, TestCounter.onChange);
        try after_clear.revokeTarget(site.key, .camera_and_microphone);
        try std.testing.expectEqual(1, counter.count);
        try std.testing.expectEqual(0, after_clear.entries.items.len);
        try after_clear.set(site, .notifications, .deny);
        var reopened = try Store.openKeyfileAt(alloc, loaded.schema, ini_path);
        defer reopened.deinit();
        try std.testing.expectEqual(1, reopened.entries.items.len);
        try std.testing.expectEqual(.deny, reopened.lookup(site.key, .notifications));
    }
}

test "displayLabel normalizes legacy ~/.dsh and identifies built-in runtime" {
    try std.testing.expect(displayLabel("Built-in dsh web") == .builtin);
    try std.testing.expectEqualStrings("dsh", displayLabel("~/.dsh").text);
    try std.testing.expectEqualStrings("dsh", displayLabel("dsh").text);
    try std.testing.expectEqualStrings("https://example.com", displayLabel("https://example.com").text);
}
