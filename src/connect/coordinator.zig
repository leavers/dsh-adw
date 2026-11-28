//! Resolves the three connection modes into a URL the web view can open, and
//! remembers the servers that this application started. Every entry point
//! blocks, so callers run them on a worker thread.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const builtin_dsh = @import("builtin_dsh.zig");
const cookie = @import("cookie.zig");
const i18n = @import("../i18n.zig");
const probe = @import("probe.zig");
const settings = @import("../preferences/settings.zig");
const url = @import("url.zig");
const user_dsh = @import("user_dsh.zig");

const allocator = std.heap.page_allocator;
const poll_interval_us: c_ulong = 200_000;
const spawn_attempts: u32 = 20_000 * 1000 / 200_000;

/// A resolved connection: where to navigate and which cookie to install first.
pub const Link = struct {
    /// Target URL to load in the WebView (may carry a launch token).
    uri: [:0]u8,
    /// Base URL without a launch token, set when the user typed the address.
    clean: ?[:0]u8 = null,
    /// Cookie to install before loading `uri`, when the server has no token.
    cookie: ?cookie.Minted = null,

    /// Frees the URL and cookie.
    pub fn deinit(self: Link) void {
        allocator.free(self.uri);
        if (self.clean) |clean| allocator.free(clean);
        if (self.cookie) |minted| minted.deinit(allocator);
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

/// Verifies a URL typed by the user and returns the page to load. A launch
/// token is kept so the server can set its own cookie.
pub fn manual(raw: []const u8) Failure!Link {
    const parsed = url.parse(allocator, raw) catch return error.NotDshWeb;
    defer url.deinit(allocator, parsed);

    const result = probe.run(allocator, parsed.full, null);
    defer result.deinit(allocator);
    switch (result.verdict) {
        .ok => return .{
            .uri = try copy(if (parsed.has_token) parsed.full else parsed.clean),
            .clean = try copy(parsed.clean),
        },
        .auth_required => return error.AuthenticationRequired,
        .not_dsh_web => return error.NotDshWeb,
        .offline => return error.Offline,
    }
}

/// Attaches to the user's `dsh web` on `~/.dsh`, starting it when no instance
/// is running. A running instance has no readable token, so the shared secret
/// mints an equivalent cookie instead.
pub fn userDsh() Failure!Link {
    switch (user_dsh.Prereq.check()) {
        .ready => {},
        .missing_command => return error.MissingCommand,
        .missing_home => return error.MissingDataDirectory,
    }
    if (try user_dsh.findInstance(allocator)) |instance| {
        defer instance.deinit(allocator);
        return attachTo(instance);
    }
    const log_path = user_dsh.logPath(allocator) catch return error.SpawnFailed;
    defer allocator.free(log_path);
    const spawned = user_dsh.spawnDetached(allocator, log_path) catch return error.SpawnFailed;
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
            return link;
        },
        error.DaemonExited => {
            spawned.deinit(allocator);
            return error.SpawnFailed;
        },
    };
    if (daemon) |previous| previous.deinit(allocator);
    daemon = spawned;
    return .{ .uri = uri };
}

/// Builds a link for a running default instance: its URL plus a cookie minted
/// from the shared secret, since a running server never reveals its token.
fn attachTo(instance: user_dsh.Instance) Failure!Link {
    const minted = try mintFromDefaultHome(instance.url);
    return .{ .uri = try copy(instance.url), .cookie = minted };
}

/// Runs the private runtime, installing it first when it is missing.
pub fn builtinDsh(reporter: ?builtin_dsh.Reporter) Failure!Link {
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
    return .{ .uri = try copy(running.url) };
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

/// Returns the pid of the daemon this application started, if any.
pub fn daemonPid() ?i32 {
    return if (daemon) |spawned| spawned.pid else null;
}

/// Terminates the daemon this application started.
pub fn stopDaemon() void {
    const spawned = daemon orelse return;
    daemon = null;
    user_dsh.stop(spawned.pid);
    spawned.deinit(allocator);
}

/// Stops the private server and releases the handles. Leaves a daemon running.
pub fn release() void {
    if (server) |running| running.deinit(allocator);
    server = null;
    if (daemon) |spawned| spawned.deinit(allocator);
    daemon = null;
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
        error.NoFreePort => i18n._("There is no free port between 13080 and 13179."),
        error.SpawnFailed => i18n._("The dsh web server did not start."),
        error.InstallFailed => i18n._("The built-in runtime could not be installed."),
        error.NoCookie => i18n._("The credentials in ~/.dsh could not be read."),
        error.OutOfMemory => i18n._("Not enough memory."),
    };
}

test "Link.cookiePair joins the minted halves" {
    const minted = try cookie.mint(
        std.testing.allocator,
        cookie.credentials_sample,
        "127.0.0.1:3080",
        1_765_000_000_000,
    );
    const link = Link{
        .uri = try std.testing.allocator.dupeZ(u8, "http://127.0.0.1:3080/"),
        .cookie = minted,
    };
    const pair = link.cookiePair().?;
    defer std.testing.allocator.free(pair);
    try std.testing.expect(std.mem.startsWith(u8, pair, "dsh-auth-"));
    try std.testing.expect(std.mem.indexOfScalar(u8, pair, '=') != null);
    link.deinit();
}
