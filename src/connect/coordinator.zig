//! Resolves the three connection modes into a URL the web view can open, and
//! remembers the servers that this application started. Every entry point
//! blocks, so callers run them on a worker thread.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const builtin_dsh = @import("builtin_dsh.zig");
const cookie = @import("cookie.zig");
const dsh_path = @import("dsh_path.zig");
const i18n = @import("../i18n.zig");
const probe = @import("probe.zig");
const settings = @import("../preferences/settings.zig");
const url = @import("url.zig");
const user_dsh = @import("user_dsh.zig");
const permission_store = @import("../web/permission_store.zig");

const allocator = std.heap.page_allocator;
const poll_interval_us: c_ulong = 200_000;
const spawn_attempts: u32 = 20_000 * 1000 / 200_000;

/// Permission scope metadata attached to a resolved `dsh web` connection.
pub const PermissionScope = struct {
    /// Origin on which `scope_key` applies (e.g. `http://127.0.0.1:13080`).
    origin: [:0]u8,
    /// Persistent permission key (`dsh-home:<abs_path>`).
    key: [:0]u8,
    /// Human-readable label shown in permission dialogs and Preferences.
    label: [:0]u8,

    /// Frees the scope strings.
    pub fn deinit(self: PermissionScope) void {
        allocator.free(self.origin);
        allocator.free(self.key);
        allocator.free(self.label);
    }
};

/// A resolved connection: where to navigate and which cookie to install first.
pub const Link = struct {
    /// Target URL to load in the WebView (may carry a launch token).
    uri: [:0]u8,
    /// Base URL without a launch token, set when the user typed the address.
    clean: ?[:0]u8 = null,
    /// Cookie to install before loading `uri`, when the server has no token.
    cookie: ?cookie.Minted = null,
    /// Local `dsh-home` scope bound to this connection's origin, if any.
    scope: ?PermissionScope = null,

    /// Frees the URL, cookie, and scope metadata.
    pub fn deinit(self: Link) void {
        allocator.free(self.uri);
        if (self.clean) |clean| allocator.free(clean);
        if (self.cookie) |minted| minted.deinit(allocator);
        if (self.scope) |scope| scope.deinit();
    }

    /// Returns the `name=value` pair to hand to the web view.
    pub fn cookiePair(self: Link) ?[:0]u8 {
        const minted = self.cookie orelse return null;
        return std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0) catch null;
    }
};

/// Failures that the connection page turns into messages.
pub const Failure = error{
    AuthenticationRequired,
    NotDshWeb,
    Offline,
    MissingCommand,
    MissingDataDirectory,
    UnsupportedArchitecture,
    NoFreePort,
    SpawnFailed,
    InstallFailed,
    NoCookie,
    OutOfMemory,
};

/// A `dsh web` process started by this application on the default data directory.
var daemon: ?user_dsh.Spawned = null;
/// The private runtime server owned by this application.
var server: ?builtin_dsh.Server = null;
/// Loopback target of the current connection, once resolved; absent while the
/// configured server is not on this machine.
var origin: ?Origin = null;

/// Where sharing can forward to, and what it takes to sign a cookie for it.
const Origin = struct {
    /// Loopback port of the local `dsh web`.
    port: u16,
    /// Authority the server answers for, e.g. `127.0.0.1:13080`.
    authority: [:0]u8,
    /// Path of the credentials file holding the cookie secret.
    credentials: [:0]u8,

    /// Frees both strings.
    fn deinit(self: Origin) void {
        allocator.free(self.authority);
        allocator.free(self.credentials);
    }
};

/// Returns the loopback port a share would forward to, if any.
pub fn localServer() ?u16 {
    return if (origin) |value| value.port else null;
}

/// Mints the cookie that makes a forwarded request look like a local browser.
pub fn mintLoopback() ?cookie.Minted {
    const value = origin orelse return null;
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(value.credentials, &contents, &length, null) == 0) return null;
    defer glib.free(contents);
    return cookie.mint(allocator, contents[0..length], value.authority, @divTrunc(glib.getRealTime(), 1000)) catch null;
}

/// Replaces the remembered local target; a non-loopback target clears it.
fn setOrigin(authority: [:0]const u8, host: []const u8, credentials: [:0]const u8) void {
    const port = portOf(authority) orelse return clearOrigin();
    if (!isLoopback(host)) return clearOrigin();
    if (origin) |previous| previous.deinit();
    origin = .{
        .port = port,
        .authority = copy(authority) catch return clearOrigin(),
        .credentials = copy(credentials) catch return clearOrigin(),
    };
}

/// Forgets the remembered local target.
fn clearOrigin() void {
    if (origin) |previous| previous.deinit();
    origin = null;
}

/// Returns whether a host name reaches this machine.
fn isLoopback(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.mem.eql(u8, host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

/// Returns the port at the end of an authority.
fn portOf(authority: []const u8) ?u16 {
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    return std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch null;
}

/// Windows using the servers above. The processes are process-wide, so the
/// records stay here and each window holds one count; the last window stops
/// them. Guards against one window closing the servers another one still uses.
var holders: usize = 0;

/// Counts one more window as a user of the shared servers.
pub fn retain() void {
    holders += 1;
}

/// Returns how many windows share the servers.
pub fn holderCount() usize {
    return holders;
}

/// Verifies a URL typed by the user and returns the page to load. A launch
/// token is kept so the server can set its own cookie.
pub fn manual(raw: []const u8) Failure!Link {
    const parsed = url.parse(allocator, raw) catch return error.NotDshWeb;
    defer url.deinit(allocator, parsed);

    const result = probe.run(allocator, parsed.full, null);
    defer result.deinit(allocator);
    switch (result.verdict) {
        .ok => {
            const credentials = user_dsh.credentialsPath(allocator) catch null;
            defer if (credentials) |path| allocator.free(path);
            if (credentials) |path| setOrigin(parsed.authority, parsed.host, path);
            return .{
                .uri = try copy(if (parsed.has_token) parsed.full else parsed.clean),
                .clean = try copy(parsed.clean),
                .scope = manualScope(parsed),
            };
        },
        .auth_required => return error.AuthenticationRequired,
        .not_dsh_web => return error.NotDshWeb,
        .offline => return error.Offline,
    }
}

/// Lazy GSettings holder backing `dsh-path` overrides for `user_dsh`.
const DshPathStore = struct {
    /// Opened GSettings store, initialized on first read/write.
    store: ?settings.Store = null,
    /// Prevents retrying `Store.open` after an error.
    attempted: bool = false,

    /// Returns the open store or null when schemas are unavailable.
    fn get(self: *DshPathStore) ?*settings.Store {
        if (!self.attempted) {
            self.attempted = true;
            self.store = settings.Store.open() catch null;
        }
        return if (self.store) |*s| s else null;
    }

    /// Closes the store if opened.
    fn deinit(self: *DshPathStore) void {
        if (self.store) |*s| s.deinit();
        self.store = null;
    }

    /// Reads `key` from GSettings into `allocator`.
    fn readFn(ctx: ?*anyopaque, alloc: std.mem.Allocator, key: dsh_path.PathKey) ?[:0]u8 {
        const self: *DshPathStore = @ptrCast(@alignCast(ctx.?));
        const store = self.get() orelse return null;
        const raw = switch (key) {
            .user => store.readUserDshPath(),
            .detected => store.readDetectedDshPath(),
        };
        defer allocator.free(raw);
        return alloc.dupeSentinel(u8, raw, 0) catch null;
    }

    /// Persists `value` for `key` to GSettings.
    fn writeFn(ctx: ?*anyopaque, key: dsh_path.PathKey, value: [:0]const u8) void {
        const self: *DshPathStore = @ptrCast(@alignCast(ctx.?));
        const store = self.get() orelse return;
        _ = switch (key) {
            .user => store.writeUserDshPath(value),
            .detected => store.writeDetectedDshPath(value),
        };
    }

    /// Returns a `dsh_path.PathStore` view backed by this holder.
    fn pathStore(self: *DshPathStore) dsh_path.PathStore {
        return .{ .context = self, .read = &readFn, .write = &writeFn };
    }
};

/// Checks whether the user's default `dsh web` mode is ready to connect.
pub fn userDshPrereq() user_dsh.Prereq {
    var holder = DshPathStore{};
    defer holder.deinit();
    return user_dsh.Prereq.check(holder.pathStore());
}

/// Attaches to the user's `dsh web` on `~/.dsh`, starting it when no instance
/// is running. A running instance has no readable token, so the shared secret
/// mints an equivalent cookie instead.
pub fn userDsh() Failure!Link {
    var holder = DshPathStore{};
    defer holder.deinit();
    const path_store = holder.pathStore();
    switch (user_dsh.Prereq.check(path_store)) {
        .ready => {},
        .missing_command => return error.MissingCommand,
        .missing_home => return error.MissingDataDirectory,
    }
    // Inside the sandbox the host process is invisible to `/proc`, but the
    // network namespace is shared, so a listening port answers directly.
    if (user_dsh.flatpak) {
        if (try attachToRunning()) |link| return link;
    }
    if (try user_dsh.findInstance(allocator)) |instance| {
        defer instance.deinit(allocator);
        const link = try attachTo(instance);
        rememberDefaultHome(instance.url);
        return link;
    }
    const launch = try launchCommand(path_store);
    defer launch.deinit(allocator);
    const log_path = user_dsh.logPath(allocator) catch return error.SpawnFailed;
    defer allocator.free(log_path);
    const spawned = user_dsh.spawnDetached(allocator, log_path, launch) catch return error.SpawnFailed;
    const uri = waitForDaemon(log_path, spawned.pid) catch |failure| switch (failure) {
        // The process kept running but never printed its URL: locate the
        // listener it opened and mint the cookie from the shared secret.
        error.NoDaemonUrl => {
            const instance = (user_dsh.findInstance(allocator) catch null) orelse {
                user_dsh.stop(spawned.pid);
                spawned.deinit(allocator);
                return error.SpawnFailed;
            };
            defer instance.deinit(allocator);
            const link = attachTo(instance) catch |err| {
                user_dsh.stop(spawned.pid);
                spawned.deinit(allocator);
                return err;
            };
            if (daemon) |previous| previous.deinit(allocator);
            daemon = spawned;
            rememberDefaultHome(link.uri);
            return link;
        },
        error.DaemonExited => {
            spawned.deinit(allocator);
            return error.SpawnFailed;
        },
    };
    if (daemon) |previous| previous.deinit(allocator);
    daemon = spawned;
    rememberDefaultHome(uri);
    return .{ .uri = uri, .scope = defaultHomeScope(uri) };
}

/// Attaches to a server this application can see without `/proc`: the daemon
/// it started earlier (its URL is still in the log) or one the user runs on the
/// default port. `/proc` is useless inside the sandbox, so without this every
/// start would add another daemon on the next free port.
fn attachToRunning() Failure!?Link {
    const log_path = user_dsh.logPath(allocator) catch null;
    if (log_path) |path| {
        defer allocator.free(path);
        if (user_dsh.readDaemonUrl(allocator, path) catch null) |found| {
            defer allocator.free(found);
            if (try attachToVerified(found)) |link| return link;
        }
    }
    return attachToVerified("http://127.0.0.1:3080/");
}

// shortcut: a server on 3080 started with another DSH_HOME mints a cookie that
// will not validate; `/proc` cannot tell whose it is. Revisit if that shows up.

/// Attaches to `target` after confirming that it really is a `dsh web`.
fn attachToVerified(target: [:0]const u8) Failure!?Link {
    const result = probe.run(allocator, target, null);
    defer result.deinit(allocator);
    switch (result.verdict) {
        // Already authorized: the page loads without a cookie.
        .ok => {
            rememberDefaultHome(target);
            return .{ .uri = try copy(target), .scope = defaultHomeScope(target) };
        },
        .auth_required => {
            const minted = try mintFromDefaultHome(target);
            rememberDefaultHome(target);
            return .{ .uri = try copy(target), .cookie = minted, .scope = defaultHomeScope(target) };
        },
        .not_dsh_web, .offline => return null,
    }
}

/// Picks what starts `dsh web`: the host command, or the runtime that ships in
/// the image. Both bind the first free loopback port from 13080 upward.
fn launchCommand(path_store: dsh_path.PathStore) Failure!user_dsh.Launch {
    const port = builtin_dsh.pickPort() orelse return error.NoFreePort;
    if (!user_dsh.flatpak) {
        return user_dsh.hostLaunch(allocator, path_store, port) catch |err| switch (err) {
            error.MissingCommand => return error.MissingCommand,
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    const paths = builtin_dsh.runtime(allocator) catch return error.InstallFailed;
    defer paths.deinit(allocator);
    return .{
        .command = .{ .runtime = .{
            .node = std.fmt.allocPrintSentinel(allocator, "{s}", .{paths.node}, 0) catch return error.OutOfMemory,
            .script = std.fmt.allocPrintSentinel(allocator, "{s}", .{paths.dsh}, 0) catch return error.OutOfMemory,
        } },
        .port = port,
    };
}

/// Remembers `~/.dsh` as the local target a share would forward to.
fn rememberDefaultHome(target: [:0]const u8) void {
    const parsed = url.parse(allocator, target) catch return clearOrigin();
    defer url.deinit(allocator, parsed);
    const credentials = user_dsh.credentialsPath(allocator) catch return clearOrigin();
    defer allocator.free(credentials);
    setOrigin(parsed.authority, parsed.host, credentials);
}

/// Builds a link for a running default instance: its URL plus a cookie minted
/// from the shared secret, since a running server never reveals its token.
fn attachTo(instance: user_dsh.Instance) Failure!Link {
    const minted = try mintFromDefaultHome(instance.url);
    return .{ .uri = try copy(instance.url), .cookie = minted, .scope = defaultHomeScope(instance.url) };
}

/// Runs the private runtime, installing it first when it is missing.
pub fn builtinDsh(reporter: ?builtin_dsh.Reporter) Failure!Link {
    // A second window reuses the running server instead of replacing it.
    if (server) |running| {
        const paths = builtin_dsh.runtime(allocator) catch return .{ .uri = try copy(running.url) };
        defer paths.deinit(allocator);
        return .{ .uri = try copy(running.url), .scope = builtinScope(running.url, paths.home) };
    }
    if (!builtin_dsh.isInstalled(allocator)) {
        const report = reporter orelse builtin_dsh.Reporter{ .context = null, .report = &ignoreProgress };
        builtin_dsh.install(allocator, report) catch return error.InstallFailed;
    }
    const paths = builtin_dsh.runtime(allocator) catch return error.InstallFailed;
    defer paths.deinit(allocator);
    const port = builtin_dsh.pickPort() orelse return error.NoFreePort;
    const running = builtin_dsh.start(allocator, paths, port) catch return error.SpawnFailed;
    if (server) |previous| previous.deinit(allocator);
    server = running;
    const link = Link{ .uri = try copy(running.url), .scope = builtinScope(running.url, paths.home) };
    setOriginForPrivate(paths.home, port);
    return link;
}

/// Builds a `PermissionScope` for a known `dsh-home` directory and URL.
fn makeHomeScope(target_uri: []const u8, home_path: []const u8, label: []const u8) ?PermissionScope {
    return makeHomeScopeFallible(target_uri, home_path, label) catch null;
}

/// Fallible helper ensuring partial allocations unwind cleanly on OOM.
fn makeHomeScopeFallible(target_uri: []const u8, home_path: []const u8, label: []const u8) !PermissionScope {
    const origin_str = (try permission_store.normalizeOrigin(allocator, target_uri)) orelse return error.OutOfMemory;
    errdefer allocator.free(origin_str);
    const key = try permission_store.formatHomeKey(allocator, home_path);
    errdefer allocator.free(key);
    const label_copy = try allocator.dupeSentinel(u8, label, 0);
    return .{ .origin = origin_str, .key = key, .label = label_copy };
}

/// Returns the `~/.dsh` permission scope for `target_uri`.
fn defaultHomeScope(target_uri: []const u8) ?PermissionScope {
    const home = user_dsh.defaultHomePath();
    defer user_dsh.freePath(home);
    return makeHomeScope(target_uri, home, "dsh");
}

/// Returns the built-in runtime's permission scope for `target_uri`.
fn builtinScope(target_uri: []const u8, home_path: []const u8) ?PermissionScope {
    return makeHomeScope(target_uri, home_path, "Built-in dsh web");
}

/// Resolves the `DSH_HOME` scope of a manually entered loopback `dsh web` URL.
fn manualScope(parsed: url.Parsed) ?PermissionScope {
    if (!isLoopback(parsed.host) or user_dsh.flatpak) return null;
    const port = portOf(parsed.authority) orelse return null;
    const resolved_home = (user_dsh.dshHomeForLoopbackPort(allocator, port) catch null) orelse return null;
    defer allocator.free(resolved_home);
    const label: []const u8 = if (user_dsh.isDefaultHome(resolved_home)) "dsh" else resolved_home;
    return makeHomeScope(parsed.clean, resolved_home, label);
}

/// Remembers the private runtime as the local target a share would forward to.
fn setOriginForPrivate(home: [:0]const u8, port: u16) void {
    const authority = std.fmt.allocPrintSentinel(allocator, "127.0.0.1:{d}", .{port}, 0) catch return clearOrigin();
    defer allocator.free(authority);
    const credentials = std.fmt.allocPrintSentinel(allocator, "{s}/.credentials.yaml", .{home}, 0) catch
        return clearOrigin();
    defer allocator.free(credentials);
    setOrigin(authority, "127.0.0.1", credentials);
}

/// Mints a cookie for a loopback port of the default data directory.
fn mintFromDefaultHome(target: [:0]const u8) Failure!cookie.Minted {
    const path = user_dsh.credentialsPath(allocator) catch return error.NoCookie;
    defer allocator.free(path);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(path, &contents, &length, null) == 0) return error.NoCookie;
    defer glib.free(contents);
    // The cookie is bound to the authority the server answers for.
    const parsed = url.parse(allocator, target) catch return error.NoCookie;
    defer url.deinit(allocator, parsed);
    return cookie.mint(allocator, contents[0..length], parsed.authority, @divTrunc(glib.getRealTime(), 1000)) catch
        error.NoCookie;
}

/// Why a spawned daemon produced no URL.
const WaitError = error{
    /// The process is gone without printing a URL.
    DaemonExited,
    /// The process is still running but printed no URL before the timeout.
    NoDaemonUrl,
};

/// Waits for a detached daemon to print its URL, giving up as soon as the
/// process is gone: a failed start would otherwise spin for the full timeout.
fn waitForDaemon(path: [:0]const u8, pid: i32) WaitError![:0]u8 {
    var attempt: u32 = 0;
    while (attempt < spawn_attempts) : (attempt += 1) {
        if (user_dsh.readDaemonUrl(allocator, path) catch null) |found| return found;
        if (!user_dsh.isRunning(pid)) return error.DaemonExited;
        glib.usleep(poll_interval_us);
    }
    return error.NoDaemonUrl;
}

/// Copies a NUL-terminated string with the page allocator.
fn copy(value: [:0]const u8) Failure![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{value}, 0) catch error.OutOfMemory;
}

/// Drops progress updates when no reporter is configured.
fn ignoreProgress(_: ?*anyopaque, _: *const builtin_dsh.Progress) callconv(.c) void {}

/// Terminates the daemon this application started, if any.
fn stopDaemon() void {
    const spawned = daemon orelse return;
    daemon = null;
    user_dsh.stop(spawned.pid);
    spawned.deinit(allocator);
}

/// Drops one window's claim on the servers. The last window stops both the
/// private server and any `dsh web` daemon this application started, leaving
/// externally attached instances untouched.
pub fn release() void {
    holders -|= 1;
    if (holders > 0) return;
    stopOwnedServers();
}

/// Drops all window claims and stops any servers started by this application.
/// Used when the application exits directly (e.g. Ctrl+Q or tray Quit).
pub fn releaseAll() void {
    holders = 0;
    stopOwnedServers();
}

/// Stops the private server and self-started daemon, leaving external servers alone.
fn stopOwnedServers() void {
    if (server) |running| running.deinit(allocator);
    server = null;
    stopDaemon();
    clearOrigin();
}

/// Returns the stored connection preference.
pub fn storedMode(store: *const settings.Store) settings.Mode {
    return store.readMode();
}

/// Describes a failure for the connection page.
pub fn failureText(failure: Failure) [:0]const u8 {
    return switch (failure) {
        error.AuthenticationRequired => i18n._("This dsh web needs a token. Copy the URL with ?token= and paste it here."),
        error.NotDshWeb => i18n._("That address is not a dsh web server."),
        error.Offline => i18n._("That address could not be reached."),
        error.MissingCommand => i18n._("The dsh command is not installed."),
        error.MissingDataDirectory => i18n._("There is no ~/.dsh directory yet."),
        error.UnsupportedArchitecture => i18n._("The built-in runtime does not support this processor."),
        error.NoFreePort => i18n._("No free port available to start."),
        error.SpawnFailed => i18n._("The dsh web server did not start."),
        error.InstallFailed => i18n._("The built-in runtime could not be installed."),
        error.NoCookie => i18n._("The credentials in ~/.dsh could not be read."),
        error.OutOfMemory => i18n._("Not enough memory."),
    };
}

test "Link.cookiePair joins the minted halves" {
    const minted = try cookie.mint(
        allocator,
        cookie.credentials_sample,
        "127.0.0.1:3080",
        1_765_000_000_000,
    );
    const link = Link{
        .uri = try allocator.dupeSentinel(u8, "http://127.0.0.1:3080/", 0),
        .cookie = minted,
    };
    const pair = link.cookiePair().?;
    defer allocator.free(pair);
    try std.testing.expect(std.mem.startsWith(u8, pair, "dsh-auth-"));
    try std.testing.expect(std.mem.indexOfScalar(u8, pair, '=') != null);
    link.deinit();
}

test "release and releaseAll clear window claims without failing when no servers are owned" {
    holders = 0;
    retain();
    retain();
    try std.testing.expectEqual(@as(usize, 2), holderCount());

    release();
    try std.testing.expectEqual(@as(usize, 1), holderCount());

    release();
    try std.testing.expectEqual(@as(usize, 0), holderCount());

    retain();
    retain();
    releaseAll();
    try std.testing.expectEqual(@as(usize, 0), holderCount());
}
