//! Resolves the three connection modes into a URL the web view can open, and
//! remembers owned servers on the main loop. Workers only return proposed links.
const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const builtin_dsh = @import("../connect/builtin_dsh.zig");
const cookie = @import("../connect/cookie.zig");
const dsh_path = @import("../connect/dsh_path.zig");
const i18n = @import("../shared/i18n.zig");
const probe = @import("../connect/probe.zig");
const managed = @import("../update/launch.zig");
const updates = @import("../update/manager.zig");
const settings = @import("../shared/settings.zig");
const url = @import("../connect/url.zig");
const user_dsh = @import("../connect/user_dsh.zig");
const permission_store = @import("../shared/permission_store.zig");

const allocator = std.heap.page_allocator;
const gobject = @import("gobject");

/// Provenance is established by the launch, never inferred from a port number.
pub const Source = enum {
    /// Address entered by the user.
    manual,
    /// Existing `dsh web` started outside this application.
    attached,
    /// Child started by this application with the user's `~/.dsh`.
    user,
    /// Child started with the built-in runtime's private data directory.
    builtin,
};

/// Token-free identity copied into a tab, subscription or worker request.
pub const Target = struct {
    /// How the connection was established.
    source: Source,
    /// Child generation or the external binding created after verification.
    generation: u64,
    /// A new handshake can verify the same child while an older probe is in flight.
    binding: u64 = 0,
    /// External listener whose home was verified, when observable.
    listener: user_dsh.Listener = .{},
    /// A lost proof stays invalid across tab moves and restores.
    revoked: bool = false,
    /// Owned address without the launch token.
    uri: [:0]u8,

    /// Copies the address so the target can outlive its link.
    pub fn init(source: Source, generation: u64, uri: []const u8) !Target {
        return .{ .source = source, .generation = generation, .uri = try allocator.dupeSentinel(u8, uri, 0) };
    }

    /// Preserve the listener proof when another observer outlives the view.
    pub fn clone(self: Target) !Target {
        var target = self;
        target.uri = try allocator.dupeSentinel(u8, self.uri, 0);
        return target;
    }

    /// Frees the copied address.
    pub fn deinit(self: Target) void {
        allocator.free(self.uri);
    }
};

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
    /// Connection mode and ownership of the server.
    source: Source = .manual,
    /// Generation of a reused child, assigned to new children on adoption.
    generation: u64 = 0,
    /// External listener from which the permission scope was resolved.
    listener: user_dsh.Listener = .{},
    /// New process awaiting adoption or cleanup on the main loop.
    child: ?*gio.Subprocess = null,
    /// Full Set-Cookie header returned by the server during token exchange.
    set_cookie: ?[:0]u8 = null,
    /// Service address without query or fragment.
    uri: [:0]u8,
    /// Initial manual route without userinfo or launch tokens.
    route: ?[:0]u8 = null,
    /// Token-free service URL used for probes and reconnection.
    clean: ?[:0]u8 = null,
    /// Cookie to install before loading `uri`, when the server has no token.
    cookie: ?cookie.Minted = null,
    /// Local `dsh-home` scope bound to this connection's origin, if any.
    scope: ?PermissionScope = null,

    /// Initial document address for WebKit.
    pub fn navigation(self: Link) [:0]const u8 {
        return self.route orelse self.uri;
    }

    /// Frees the URL, cookie, and scope metadata.
    pub fn deinit(self: Link) void {
        allocator.free(self.uri);
        if (self.route) |address| allocator.free(address);
        if (self.set_cookie) |header| allocator.free(header);
        if (self.clean) |clean| allocator.free(clean);
        if (self.cookie) |minted| minted.deinit(allocator);
        if (self.scope) |scope| scope.deinit();
    }

    /// Returns the minted `name=value` pair for an authenticated probe.
    fn cookiePair(self: Link) ?[:0]u8 {
        const minted = self.cookie orelse return null;
        return std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0) catch null;
    }
};

/// Failures that the connection page turns into messages.
pub const Failure = error{
    AuthenticationRequired,
    TokenRejected,
    NotDshWeb,
    Offline,
    Refused,
    MissingCommand,
    MissingDataDirectory,
    UnsupportedArchitecture,
    NoFreePort,
    SpawnFailed,
    InstallFailed,
    RuntimeBusy,
    FallbackFailed,
    NoCookie,
    OutOfMemory,
};

/// Server owned by the application until its asynchronous wait completes.
const Child = struct {
    /// Identity of this particular launch.
    target: Target,
    /// Subprocess reference released by `exited`.
    process: *gio.Subprocess,
    /// Timeout source for forced termination, or zero when disarmed.
    force_timer: c_uint = 0,
};
var daemon: ?*Child = null;
var server: ?*Child = null;
var serial: u64 = 0;
pub var epoch: u64 = 0;
pub var changed: ?*const fn (Source, u64, ?*const Link) void = null;

/// Returns the slot holding the built-in or default-home child.
fn slot(source: Source) *?*Child {
    return if (source == .builtin) &server else &daemon;
}

/// The caller must copy this main-thread snapshot before starting a worker.
pub fn live(source: Source) ?Target {
    const child = slot(source).* orelse return null;
    return child.target;
}

/// Transfer a new handle only after checking the caller's epoch and service generation.
pub fn adopt(link: *Link) Failure!void {
    const process = link.child orelse return;
    if (slot(link.source).* != null or gio.Subprocess.getIdentifier(process) == null) return error.SpawnFailed;
    const child = try allocator.create(Child);
    errdefer allocator.destroy(child);
    serial += 1;
    link.generation = serial;
    child.* = .{ .target = try Target.init(link.source, serial, link.uri), .process = process };
    slot(link.source).* = child;
    link.child = null;
    gio.Subprocess.waitAsync(process, null, &exited, child);
    if (changed) |notify| notify(link.source, serial, link);
}

/// Releases the child and reports its exit unless `stop` already did.
fn exited(_: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
    const child: *Child = @ptrCast(@alignCast(data.?));
    _ = gio.Subprocess.waitFinish(child.process, result, null);
    const target = child.target;
    const expected = slot(target.source).* != child;
    if (!expected) slot(target.source).* = null;
    if (child.force_timer != 0) _ = glib.Source.remove(child.force_timer);
    gobject.Object.unref(@ptrCast(@alignCast(child.process)));
    if (!expected) {
        if (changed) |notify| notify(target.source, target.generation, null);
    } else if (gio.Application.getDefault()) |app| gio.Application.release(app);
    target.deinit();
    allocator.destroy(child);
}

/// Kills a child that outlasted the shutdown grace period.
fn force(data: ?*anyopaque) callconv(.c) void {
    const child: *Child = @ptrCast(@alignCast(data.?));
    child.force_timer = 0;
    gio.Subprocess.forceExit(child.process);
}

/// Retires the child immediately and allows five seconds for it to exit.
pub fn stop(source: Source) void {
    const child = slot(source).* orelse return;
    slot(source).* = null;
    if (gio.Application.getDefault()) |app| gio.Application.hold(app);
    child.force_timer = glib.timeoutAddOnce(5000, &force, child);
    gio.Subprocess.sendSignal(child.process, 15);
    if (changed) |notify| notify(source, child.target.generation, null);
}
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

/// Loopback forwarding target and signed cookie for one tab's local server.
pub const Forward = struct {
    /// Loopback port of the local `dsh web`.
    port: u16,
    /// Signed `dsh web` cookie installed on every forwarded request.
    cookie_pair: [:0]u8,

    /// Frees the signed cookie pair.
    pub fn deinit(self: Forward) void {
        allocator.free(self.cookie_pair);
    }
};

/// Resolves a local share target from the tab itself, independently of the
/// globally selected origin, so several origins can share at once.
pub fn forwardFor(target: Target) error{ NoLocalServer, NoCredentials, OutOfMemory }!Forward {
    const parsed = url.parse(allocator, target.uri) catch return error.NoLocalServer;
    defer url.deinit(allocator, parsed);
    if (parsed.secure or !std.mem.eql(u8, parsed.host, "127.0.0.1")) return error.NoLocalServer;
    const port = portOf(parsed.authority) orelse return error.NoLocalServer;
    const credentials = if (target.source == .builtin) blk: {
        const paths = builtin_dsh.runtime(allocator) catch return error.NoCredentials;
        defer paths.deinit(allocator);
        break :blk std.fmt.allocPrintSentinel(allocator, "{s}/.credentials.yaml", .{paths.home}, 0) catch return error.OutOfMemory;
    } else user_dsh.credentialsPath(allocator) catch return error.NoCredentials;
    defer allocator.free(credentials);
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents(credentials, &contents, &length, null) == 0) return error.NoCredentials;
    defer glib.free(contents);
    const minted = cookie.mint(allocator, contents[0..length], parsed.authority, @divTrunc(glib.getRealTime(), 1000)) catch return error.NoCredentials;
    defer minted.deinit(allocator);
    const pair = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0) catch return error.OutOfMemory;
    return .{ .port = port, .cookie_pair = pair };
}

/// The relay connects only to 127.0.0.1, even when another address shares its port.
fn setOrigin(authority: [:0]const u8, host: []const u8, credentials: [:0]const u8) void {
    const port = portOf(authority) orelse return clearOrigin();
    if (!std.mem.eql(u8, host, "127.0.0.1")) return clearOrigin();
    clearOrigin();
    const name = copy(authority) catch return;
    const path = copy(credentials) catch {
        allocator.free(name);
        return;
    };
    origin = .{ .port = port, .authority = name, .credentials = path };
}

/// Forgets the remembered local target.
pub fn clearOrigin() void {
    if (origin) |previous| previous.deinit();
    origin = null;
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

/// Result of re-verifying a listener after an outage or child exit.
pub const Reverified = struct {
    /// Verified kernel socket when process discovery confirmed a unique owner.
    listener: user_dsh.Listener = .{},
    /// Permission scope matching the verified listener and expected data directory.
    scope: ?PermissionScope = null,
    /// True when the listener identity matches the original binding's home (or manual URL).
    identity_ok: bool = false,

    /// Releases any allocated permission scope strings.
    pub fn deinit(self: Reverified) void {
        if (self.scope) |scope| scope.deinit();
    }
};

/// Verifies HTTP health, retrying once with the tab's session cookie on 401.
fn probeWithSession(uri: [:0]const u8, session: ?[]const u8, limits: probe.Limits) Failure!void {
    return switch (probe.check(allocator, uri, null, limits)) {
        .healthy => {},
        .auth => blk: {
            const cookie_pair = session orelse return error.AuthenticationRequired;
            break :blk switch (probe.check(allocator, uri, cookie_pair, limits)) {
                .healthy => {},
                .auth => return error.AuthenticationRequired,
                .foreign => return error.NotDshWeb,
                .offline, .refused => return error.Offline,
            };
        },
        .foreign => error.NotDshWeb,
        .offline, .refused => error.Offline,
    };
}

/// Checks a Flatpak owned target using the mode's credentials file.
fn verifyFlatpakCredentials(source: Source, uri: [:0]const u8, required_home: []const u8, limits: probe.Limits) Failure!Reverified {
    const minted = if (source == .builtin) blk: {
        const path = std.fmt.allocPrintSentinel(allocator, "{s}/.credentials.yaml", .{required_home}, 0) catch return error.NoCookie;
        defer allocator.free(path);
        break :blk try mintFromPath(uri, path);
    } else try mintFromDefaultHome(uri);
    defer minted.deinit(allocator);
    const pair = std.fmt.allocPrintSentinel(allocator, "{s}={s}", .{ minted.name, minted.value }, 0) catch return error.OutOfMemory;
    defer allocator.free(pair);
    try probeWithSession(uri, pair, limits);
    return .{ .identity_ok = false };
}

/// Confirms the unique listening socket matches the expected `DSH_HOME`.
fn verifyHomeListener(source: Source, uri: [:0]const u8, required_home: ?[]const u8, cancel: *gio.Cancellable) Failure!Reverified {
    const expected = required_home orelse return .{ .identity_ok = false };
    const endpoint = numericEndpoint(uri) orelse return error.Offline;
    var listener: user_dsh.Listener = .{};
    const resolved_home = (user_dsh.dshHomeForLoopback(allocator, endpoint, cancel, &listener) catch null) orelse return error.Offline;
    defer allocator.free(resolved_home);
    const clean_expected = std.mem.trimEnd(u8, expected, "/");
    const clean_resolved = std.mem.trimEnd(u8, resolved_home, "/");
    if (!std.mem.eql(u8, clean_resolved, clean_expected)) return error.NotDshWeb;
    const scope = if (source == .builtin)
        builtinScope(uri, clean_resolved)
    else
        makeHomeScope(uri, clean_resolved, if (user_dsh.isDefaultHome(clean_resolved)) "dsh" else clean_resolved);
    return .{ .listener = listener, .scope = scope, .identity_ok = true };
}

/// Re-checks a tab's address and listener ownership without starting a process.
pub fn reverify(
    source: Source,
    uri: [:0]const u8,
    expected_home: ?[]const u8,
    previous_listener: user_dsh.Listener,
    session: ?[]const u8,
    cancel: *gio.Cancellable,
) Failure!Reverified {
    if (cancel.isCancelled() != 0) return error.Offline;
    const limits: probe.Limits = .{ .cancel = cancel };
    try probeWithSession(uri, session, limits);
    if (cancel.isCancelled() != 0) return error.Offline;
    if (source == .manual) return .{ .identity_ok = true };
    if (source == .attached and previous_listener.inode != 0 and !previous_listener.replaced()) {
        const scope = if (expected_home) |home|
            makeHomeScope(uri, home, if (user_dsh.isDefaultHome(home)) "dsh" else home)
        else
            null;
        return .{ .listener = previous_listener, .scope = scope, .identity_ok = true };
    }
    const owned_home: ?[:0]u8 = switch (source) {
        .user => user_dsh.defaultHomePath(),
        .builtin => blk: {
            const paths = builtin_dsh.runtime(allocator) catch return error.InstallFailed;
            allocator.free(paths.node);
            allocator.free(paths.dsh);
            break :blk paths.home;
        },
        .attached => null,
        .manual => unreachable,
    };
    defer if (owned_home) |h| {
        if (source == .user) user_dsh.freePath(h) else allocator.free(h);
    };
    const required_home: ?[]const u8 = owned_home orelse expected_home;
    if (user_dsh.flatpak) {
        if (source == .user or source == .builtin) return verifyFlatpakCredentials(source, uri, required_home.?, limits);
        return .{ .identity_ok = false };
    }
    return verifyHomeListener(source, uri, required_home, cancel);
}

/// Only the first request uses the typed URL. WebKit receives the token-free route
/// and the server's complete Set-Cookie header instead of the launch token.
pub fn manual(raw: []const u8, cancel: *gio.Cancellable) Failure!Link {
    const parsed = url.parse(allocator, raw) catch return error.NotDshWeb;
    defer url.deinit(allocator, parsed);
    const result = probe.run(allocator, parsed.full, null, .{ .cancel = cancel });
    errdefer result.deinit(allocator);
    switch (result.verdict) {
        .ok => {
            var link = try resolved(parsed.clean, .manual, 0, cancel);
            errdefer link.deinit();
            link.route = url.route(allocator, parsed.full) catch |err| switch (err) {
                error.InvalidUrl => return error.NotDshWeb,
                error.OutOfMemory => return error.OutOfMemory,
            };
            link.set_cookie = result.set_cookie;
            return link;
        },
        .auth_required => return if (parsed.has_token) error.TokenRejected else error.AuthenticationRequired,
        .not_dsh_web => return error.NotDshWeb,
        .offline => return error.Offline,
    }
}

/// Accept only a marked page at the original target using its WebKit session.
pub fn retryManual(uri: [:0]const u8, session: ?[]const u8, cancel: *gio.Cancellable) Failure!Link {
    const parsed = url.parse(allocator, uri) catch return error.NotDshWeb;
    defer url.deinit(allocator, parsed);
    return switch (probe.check(allocator, parsed.clean, session, .{ .cancel = cancel })) {
        .healthy => resolved(parsed.clean, .manual, 0, cancel),
        .auth => error.AuthenticationRequired,
        .foreign => error.NotDshWeb,
        .offline, .refused => error.Offline,
    };
}

/// Lazy GSettings holder backing `dsh-path` overrides for `user_dsh`.
pub const DshPathStore = struct {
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
    pub fn deinit(self: *DshPathStore) void {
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
    pub fn pathStore(self: *DshPathStore) dsh_path.PathStore {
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
pub fn userDsh(cancel: *gio.Cancellable, builtin_port: ?u16, rejected: *?[:0]u8) Failure!Link {
    if (cancel.isCancelled() != 0) return error.Offline;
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
        if (try attachToRunning(cancel, builtin_port, rejected)) |link| return link;
    } else if (try user_dsh.findInstance(allocator, cancel)) |instance| {
        defer instance.deinit(allocator);
        return verifyAttachment(instance.url, cancel, rejected);
    }
    if (cancel.isCancelled() != 0) return error.Offline;
    const launch = try launchCommand(path_store);
    defer launch.deinit(allocator);
    if (cancel.isCancelled() != 0) return error.Offline;
    const limits = probe.Limits.startup(cancel);
    const process = user_dsh.spawnDetached(allocator, launch, cancel) catch return error.SpawnFailed;
    errdefer user_dsh.discard(process);
    const running = builtin_dsh.readServer(allocator, process, launch.port, limits) catch return error.SpawnFailed;
    defer allocator.free(running.url);
    const link = try launched(running, .user, limits);
    if (user_dsh.flatpak) user_dsh.rememberPort(allocator, launch.port);
    return link;
}

/// Flatpak cannot discover a host process through /proc.
fn attachToRunning(cancel: *gio.Cancellable, builtin_port: ?u16, rejected: *?[:0]u8) Failure!?Link {
    if (user_dsh.previousPort(allocator, builtin_port)) |port| {
        var buffer: [32]u8 = undefined;
        const uri = std.fmt.bufPrintSentinel(&buffer, "http://127.0.0.1:{d}/", .{port}, 0) catch unreachable;
        if (try attachAt(uri, cancel, rejected)) |link| {
            user_dsh.rememberPort(allocator, port);
            return link;
        }
    }
    return attachAt("http://127.0.0.1:3080/", cancel, rejected);
}

/// Discovery can disprove an existing attachment even when no tab initiated a retry.
pub fn verifyAttachment(uri: [:0]const u8, cancel: *gio.Cancellable, rejected: *?[:0]u8) Failure!Link {
    const clean = probe.normalize(allocator, uri) catch |err| switch (err) {
        error.NotLocal => return error.NotDshWeb,
        else => return error.OutOfMemory,
    };
    defer allocator.free(clean);
    return verified(clean, .attached, 0, .{ .cancel = cancel }) catch |err| {
        if (err == error.NotDshWeb) rejected.* = try copy(clean);
        return err;
    };
}

/// Only a definite refusal permits discovery to continue.
fn attachAt(uri: [:0]const u8, cancel: *gio.Cancellable, rejected: *?[:0]u8) Failure!?Link {
    return verifyAttachment(uri, cancel, rejected) catch |err| switch (err) {
        error.Refused => null,
        else => return err,
    };
}

/// Verifies a new server and keeps its process with the token-free link.
fn launched(running: builtin_dsh.Server, source: Source, limits: probe.Limits) Failure!Link {
    const clean = probe.normalize(allocator, running.url) catch return error.SpawnFailed;
    defer allocator.free(clean);
    var link = if (std.mem.indexOfScalar(u8, running.url, '?') != null) blk: {
        const header = probe.verify(allocator, running.url, limits) catch return error.SpawnFailed;
        errdefer allocator.free(header);
        var result = try resolved(clean, source, 0, limits.cancel);
        result.set_cookie = header;
        break :blk result;
    } else try verified(clean, source, 0, limits);
    errdefer link.deinit();
    limits.checkActive() catch return error.Offline;
    link.child = running.process;
    return link;
}

/// Builds a link with the permission scope of the serving data directory.
fn resolved(uri: [:0]const u8, source: Source, generation: u64, cancel: ?*gio.Cancellable) Failure!Link {
    const clean = try copy(uri);
    errdefer allocator.free(clean);
    const target = try copy(uri);
    errdefer allocator.free(target);
    var listener: user_dsh.Listener = .{};
    const scope = if (source == .builtin) blk: {
        const paths = builtin_dsh.runtime(allocator) catch return error.InstallFailed;
        defer paths.deinit(allocator);
        break :blk builtinScope(uri, paths.home);
    } else if (source == .user) defaultHomeScope(uri) else externalScope(uri, cancel orelse return error.Offline, &listener);
    return .{ .source = source, .generation = generation, .uri = target, .clean = clean, .scope = scope, .listener = listener };
}

/// A refused attachment can be rediscovered. An unresponsive child is never replaced.
pub fn verified(uri: [:0]const u8, source: Source, generation: u64, limits: probe.Limits) Failure!Link {
    switch (probe.check(allocator, uri, null, limits)) {
        .healthy => return resolved(uri, source, generation, limits.cancel),
        .auth => {},
        .foreign => return error.NotDshWeb,
        .refused => return error.Refused,
        .offline => return error.Offline,
    }
    var link = try resolved(uri, source, generation, limits.cancel);
    errdefer link.deinit();
    link.cookie = if (source == .builtin) blk: {
        const paths = builtin_dsh.runtime(allocator) catch return error.InstallFailed;
        defer paths.deinit(allocator);
        const path = try std.fmt.allocPrintSentinel(allocator, "{s}/.credentials.yaml", .{paths.home}, 0);
        defer allocator.free(path);
        break :blk try mintFromPath(uri, path);
    } else try mintFromDefaultHome(uri);
    const pair = link.cookiePair() orelse return error.NoCookie;
    defer allocator.free(pair);
    // Only an initial refusal permits rediscovery. A challenge already proved a listener exists.
    return switch (probe.check(allocator, uri, pair, limits)) {
        .healthy => link,
        .auth => error.AuthenticationRequired,
        .foreign => error.NotDshWeb,
        .refused, .offline => error.Offline,
    };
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
    if (parsed.secure) return clearOrigin();
    const credentials = user_dsh.credentialsPath(allocator) catch return clearOrigin();
    defer allocator.free(credentials);
    setOrigin(parsed.authority, parsed.host, credentials);
}

/// Sets the sharing origin and credentials for the selected local target.
pub fn select(target: Target) void {
    if (target.source != .builtin) return rememberDefaultHome(target.uri);
    const paths = builtin_dsh.runtime(allocator) catch return clearOrigin();
    defer paths.deinit(allocator);
    const uri = std.Uri.parse(target.uri) catch return clearOrigin();
    setOriginForPrivate(paths.home, uri.port orelse return clearOrigin());
}

/// Runs the private runtime, installing it first when it is missing.
pub fn builtinDsh(request: *managed.Request, reporter: ?builtin_dsh.Reporter) Failure!Link {
    var report = reporter orelse builtin_dsh.Reporter{ .context = null, .report = &ignoreProgress };
    report.cancel = request.cancel;
    const result = managed.start(request, report) catch |err| {
        if (request.previous_error != null) return error.FallbackFailed;
        return switch (@as(anyerror, err)) {
            error.NoFreePort => error.NoFreePort,
            error.Busy => error.RuntimeBusy,
            else => error.InstallFailed,
        };
    };
    defer allocator.free(result.server.url);
    errdefer allocator.free(result.header);
    errdefer user_dsh.discard(result.server.process);
    const clean = probe.normalize(allocator, result.server.url) catch return error.SpawnFailed;
    defer allocator.free(clean);
    var link = try resolved(clean, .builtin, 0, request.cancel);
    link.set_cookie = result.header;
    link.child = result.server.process;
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

/// A hostname such as localhost does not tell us which family answered.
fn numericEndpoint(uri: []const u8) ?std.Io.net.IpAddress {
    const parsed = std.Uri.parse(uri) catch return null;
    const host = (parsed.host orelse return null).percent_encoded;
    var target = std.Io.net.IpAddress.parseLiteral(host) catch return null;
    target.setPort(parsed.port orelse if (std.ascii.eqlIgnoreCase(parsed.scheme, "https")) 443 else 80);
    return target;
}

/// A marked page alone cannot establish the home of an external listener.
fn externalScope(uri: [:0]const u8, cancel: *gio.Cancellable, listener: *user_dsh.Listener) ?PermissionScope {
    const target = numericEndpoint(uri) orelse return null;
    const resolved_home = (user_dsh.dshHomeForLoopback(allocator, target, cancel, listener) catch null) orelse return null;
    defer allocator.free(resolved_home);
    const label: []const u8 = if (user_dsh.isDefaultHome(resolved_home)) "dsh" else resolved_home;
    return makeHomeScope(uri, resolved_home, label);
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
    return mintFromPath(target, path);
}

/// Signs a cookie for the target authority using the given credentials file.
fn mintFromPath(target: [:0]const u8, path: [:0]const u8) Failure!cookie.Minted {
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

/// Copies a NUL-terminated string with the page allocator.
fn copy(value: [:0]const u8) Failure![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, "{s}", .{value}, 0) catch error.OutOfMemory;
}

/// Drops progress updates when no reporter is configured.
fn ignoreProgress(_: ?*anyopaque, _: *const builtin_dsh.Progress) callconv(.c) void {}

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
    epoch +%= 1;
    stop(.builtin);
    stop(.user);
    clearOrigin();
}

/// Returns the stored connection preference.
pub fn storedMode(store: *const settings.Store) settings.Mode {
    return store.readMode();
}

/// Describes a failure for the connection page.
pub fn failureText(failure: Failure) [:0]const u8 {
    return switch (failure) {
        error.AuthenticationRequired => i18n._("Missing token."),
        error.TokenRejected => i18n._("Token rejected."),
        error.NotDshWeb => i18n._("That address is not a dsh web server."),
        error.Offline, error.Refused => i18n._("That address could not be reached."),
        error.RuntimeBusy => i18n._("Built-in dsh is still in use. Try again after it stops."),
        // The job publishes the managed launch result before delivering callbacks.
        error.FallbackFailed => updates.snapshot().status,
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

test "numericEndpoint retains the address family and effective port" {
    const two = try std.Io.net.IpAddress.parseLiteral("127.0.0.2:3080");
    const six = try std.Io.net.IpAddress.parseLiteral("[::1]:3080");
    try std.testing.expect(two.eql(&numericEndpoint("http://127.0.0.2:3080/dsh/").?));
    try std.testing.expect(six.eql(&numericEndpoint("http://[::1]:3080/").?));
    try std.testing.expectEqual(80, numericEndpoint("http://127.0.0.1/").?.getPort());
    try std.testing.expectEqual(443, numericEndpoint("https://[::1]/").?.getPort());
    try std.testing.expect(numericEndpoint("http://localhost:3080/") == null);
}

test "the relay never substitutes an IPv4 listener for a different origin" {
    defer clearOrigin();
    for ([_][:0]const u8{ "http://[::1]:3080/", "http://localhost:3080/", "https://127.0.0.1:3080/" }) |uri| {
        setOrigin("127.0.0.1:3080", "127.0.0.1", "/unused");
        rememberDefaultHome(uri);
        try std.testing.expect(localServer() == null);
    }
}

test "a marked external page alone does not grant the default home" {
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    for ([_]Source{ .manual, .attached }) |source| {
        const link = try resolved("https://example.org/dsh/", source, 0, cancel);
        defer link.deinit();
        try std.testing.expect(link.scope == null);
    }
}

test "manual token is exchanged once and a retry sends only the session to the original path" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var buf: [96]u8 = undefined;
    const launch = try std.fmt.bufPrintSentinel(&buf, "http://{f}/dsh/?token=once&tab=one#/chat?view=2", .{listener.socket.address}, 0);
    const header = "dsh-auth-x=test; Path=/dsh/; HttpOnly; Max-Age=30";
    var fixture = try io.concurrent(probe.Exchange.serve, .{ &listener, &.{
        .{ .request = "GET /dsh/?token=once&tab=one HTTP/1.1", .response = "HTTP/1.1 303 See Other\r\nSet-Cookie: " ++ header ++ "\r\nContent-Length: 0\r\n\r\n" },
        .{ .request = "GET /dsh/ HTTP/1.1", .response = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\ndsh web authentication required" },
        .{ .request = "GET /dsh/ HTTP/1.1", .header = "Cookie: dsh-auth-x=test\r\n", .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness" },
    } });
    defer fixture.cancel(io) catch {};
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    const link = try manual(launch, cancel);
    defer link.deinit();
    try std.testing.expectEqualStrings(header, link.set_cookie.?);
    try std.testing.expectEqualStrings(std.mem.sliceTo(launch, '?'), link.uri);
    try std.testing.expectEqualStrings(link.uri, link.clean.?);
    var expected: [96]u8 = undefined;
    const destination = try std.fmt.bufPrint(&expected, "http://{f}/dsh/?tab=one#/chat?view=2", .{listener.socket.address});
    try std.testing.expectEqualStrings(destination, link.navigation());
    try std.testing.expectError(error.AuthenticationRequired, retryManual(link.uri, null, cancel));
    const accepted = try retryManual(link.uri, "dsh-auth-x=test", cancel);
    defer accepted.deinit();
    try fixture.await(io);
    try std.testing.expectEqualStrings(link.uri, accepted.uri);
    try std.testing.expectEqualStrings(link.uri, accepted.navigation());
    try std.testing.expect(accepted.set_cookie == null and accepted.scope == null);
}

test "discovery binds and rejects the same normalized probe address" {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var fixture = try io.concurrent(probe.Exchange.serve, .{ &listener, &.{
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness" },
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\nUnknown" },
    } });
    defer fixture.cancel(io) catch {};
    const cancel = gio.Cancellable.new();
    defer cancel.unref();
    var buf: [32]u8 = undefined;
    const uri = try std.fmt.bufPrintSentinel(&buf, "HTTP://{f}/", .{listener.socket.address}, 0);
    const key = try probe.normalize(std.testing.allocator, uri);
    defer std.testing.allocator.free(key);
    var rejected: ?[:0]u8 = null;
    defer if (rejected) |target| allocator.free(target);
    const link = (try attachAt(uri, cancel, &rejected)).?;
    defer link.deinit();
    try std.testing.expectError(error.NotDshWeb, attachAt(uri, cancel, &rejected));
    try fixture.await(io);
    try std.testing.expectEqualStrings(key, link.clean.?);
    try std.testing.expectEqualStrings(key, link.uri);
    try std.testing.expectEqualStrings(key, rejected.?);
}

/// Active loopback HTTP fixture returned by `startTestServer`.
const TestServer = struct {
    /// Listening loopback server socket.
    listener: std.Io.net.Server,
    /// Background exchange runner future.
    fixture: std.Io.Future(@typeInfo(@TypeOf(probe.Exchange.serve)).@"fn".return_type.?),
    /// Cancellation token passed to coordinator calls.
    cancel: *gio.Cancellable,
    /// Formatted loopback root URI.
    uri: [:0]u8,
};

/// Serves scripted loopback exchanges while returning the URI and cancellable.
fn startTestServer(exchanges: []const probe.Exchange, uri_buf: *[32]u8) !TestServer {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    const fixture = try io.concurrent(probe.Exchange.serve, .{ &listener, exchanges });
    const cancel = gio.Cancellable.new();
    const uri = try std.fmt.bufPrintSentinel(uri_buf, "http://{f}/", .{listener.socket.address}, 0);
    return .{ .listener = listener, .fixture = fixture, .cancel = cancel, .uri = uri };
}

test "reverify checks session cookies and rejects foreign replies without spawning" {
    const io = std.testing.io;
    var buf: [32]u8 = undefined;
    var fixture_server = try startTestServer(&.{
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness" },
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\ndsh web authentication required" },
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\ndsh web authentication required" },
        .{ .request = "GET / HTTP/1.1", .header = "Cookie: dsh-auth-x=ok\r\n", .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nDeepSeek Harness" },
        .{ .request = "GET / HTTP/1.1", .response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nOther App" },
    }, &buf);
    defer fixture_server.listener.deinit(io);
    defer fixture_server.fixture.cancel(io) catch {};
    defer fixture_server.cancel.unref();

    const open = try reverify(.manual, fixture_server.uri, null, .{}, null, fixture_server.cancel);
    defer open.deinit();
    try std.testing.expect(open.identity_ok and open.scope == null);
    try std.testing.expectError(error.AuthenticationRequired, reverify(.manual, fixture_server.uri, null, .{}, null, fixture_server.cancel));
    const authed = try reverify(.manual, fixture_server.uri, null, .{}, "dsh-auth-x=ok", fixture_server.cancel);
    defer authed.deinit();
    try std.testing.expect(authed.identity_ok);
    try std.testing.expectError(error.NotDshWeb, reverify(.attached, fixture_server.uri, null, .{}, null, fixture_server.cancel));
    try fixture_server.fixture.await(io);
}
