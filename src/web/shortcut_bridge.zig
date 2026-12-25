//! Binds the injected desktop shortcut bridge script to GSettings and window actions.

const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const webkit = @import("webkit_abi");
const settings = @import("../preferences/settings.zig");

const allocator = std.heap.page_allocator;
const channel_name = "dshShortcuts";
const script_head = "(function(){\n\"use strict\";\nconst bridgeToken = \"";
const script_tail = "\";\n" ++
    @embedFile("shortcuts/protocol.js") ++ "\n" ++
    @embedFile("shortcuts/bridge.js") ++ "\n})();\n";
const external_reload_js = "window.__dshAdwShortcutsExternal && window.__dshAdwShortcutsExternal()";

/// Linux getrandom(2) for the per-view bridge authentication token.
extern fn getrandom(buf: [*]u8, buflen: usize, flags: c_uint) isize;

const no_accels = [_]?[*:0]const u8{null};

/// Native accelerators that stay bound while dsh owns every other shortcut.
pub const fullscreen_accels = [_]?[*:0]const u8{ "F11", null };
/// Native accelerators for the About window.
pub const about_accels = [_]?[*:0]const u8{ "F1", null };
/// Native accelerators for quitting the application.
pub const quit_accels = [_]?[*:0]const u8{ "<Control>q", null };

/// Recording bridges process-wide; native accelerators pause while nonzero.
var recording_views: usize = 0;

/// Encodes 32 random bytes as 64 lowercase hex characters.
fn hexEncode(bytes: [32]u8) [64]u8 {
    const digits = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out;
}

/// Matches the accepted top-level shape of upstream ShortcutDocument.
fn validShortcutDocument(value: std.json.Value) bool {
    if (value != .object) return false;
    const profiles = value.object.get("profiles") orelse return false;
    if (profiles != .object) return false;
    if (value.object.get("schemaVersion")) |version| {
        if (version != .integer or (version.integer != 1 and version.integer != 2)) return false;
    }
    return true;
}

test "hexEncode and validShortcutDocument guard bridge inputs" {
    var input: [32]u8 = @splat(0);
    input[0] = 0x0a;
    input[1] = 0xff;
    const encoded = hexEncode(input);
    try std.testing.expectEqualStrings("0aff", encoded[0..4]);

    var good = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"schemaVersion\":2,\"profiles\":{\"desktop:linux\":{}}}", .{});
    defer good.deinit();
    try std.testing.expect(validShortcutDocument(good.value));

    for ([_][]const u8{
        "{\"profiles\":null}",
        "{\"schemaVersion\":99,\"profiles\":{}}",
        "{\"schemaVersion\":1}",
        "[]",
    }) |raw| {
        var bad = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, raw, .{});
        defer bad.deinit();
        try std.testing.expect(!validShortcutDocument(bad.value));
    }
}

/// One decoded bridge message from the injected script.
const Request = struct {
    /// Operation name: get, write, recording, or closeWindow.
    type: []const u8,
    /// Serialized ShortcutDocument for write requests.
    raw: ?[]const u8 = null,
    /// Recording flag for recording requests.
    active: ?bool = null,
    /// Per-view token injected only into the trusted top-frame script.
    token: ?[]const u8 = null,
};

/// One bridge attached to one WebKit view; GTK main-loop thread only.
pub const Bridge = struct {
    /// WebKit view receiving the user script.
    web_view: *webkit.WebView,
    /// Per-view user content manager owning the script and handler.
    manager: *webkit.UserContentManager,
    /// Opaque owner pointer passed to the trust predicate.
    context: *anyopaque,
    /// Predicate returning whether the view is on a trusted dsh origin.
    is_trusted: *const fn (*anyopaque) bool,
    /// GSettings handle for persisted shortcut bindings.
    store: ?settings.Store = null,
    /// Signal id for GSettings change notifications.
    settings_handler: c_ulong = 0,
    /// Signal id for script messages.
    message_handler: c_ulong = 0,
    /// Signal id resetting recording when a new document commits.
    load_handler: c_ulong = 0,
    /// Whether this view currently holds a recording session.
    recording: bool = false,
    /// Set once deinit runs so late callbacks become no-ops.
    disposed: bool = false,
    /// Hex-encoded per-view secret injected into the top-frame bridge script.
    token: [64]u8 = undefined,
    /// Concatenated script source containing the per-view token.
    script_source: ?[:0]u8 = null,

    /// Registers the script handler and injects the bridge script at document start.
    pub fn init(
        self: *Bridge,
        web_view: *webkit.WebView,
        context: *anyopaque,
        is_trusted: *const fn (*anyopaque) bool,
    ) void {
        const manager = webkit.webkit_web_view_get_user_content_manager(web_view);
        self.* = .{
            .web_view = web_view,
            .manager = manager,
            .context = context,
            .is_trusted = is_trusted,
        };
        var raw_bytes: [32]u8 = undefined;
        var filled: usize = 0;
        while (filled < raw_bytes.len) {
            const n = getrandom(raw_bytes[filled..].ptr, raw_bytes.len - filled, 0);
            if (n <= 0) return;
            filled += @intCast(n);
        }
        self.token = hexEncode(raw_bytes);
        self.script_source = std.fmt.allocPrintSentinel(
            allocator,
            "{s}{s}{s}",
            .{ script_head, &self.token, script_tail },
            0,
        ) catch {
            self.script_source = null;
            return;
        };
        if (webkit.webkit_user_content_manager_register_script_message_handler_with_reply(manager, channel_name, null) == 0) {
            allocator.free(self.script_source.?);
            self.script_source = null;
            return;
        }
        self.message_handler = gobject.signalConnectData(
            @ptrCast(@alignCast(manager)),
            "script-message-with-reply-received::" ++ channel_name,
            @ptrCast(&onScriptMessage),
            self,
            null,
            .{},
        );
        self.load_handler = gobject.signalConnectData(
            @ptrCast(@alignCast(web_view)),
            "load-changed",
            @ptrCast(&onLoadChanged),
            self,
            null,
            .{},
        );
        const script = webkit.webkit_user_script_new(
            self.script_source.?.ptr,
            webkit.inject_top_frame,
            webkit.inject_at_document_start,
            null,
            null,
        );
        webkit.webkit_user_content_manager_add_script(manager, script);
        webkit.webkit_user_script_unref(script);

        var store = settings.Store.open() catch return;
        if (!store.shortcuts_available) {
            store.deinit();
            return;
        }
        self.settings_handler = gobject.signalConnectData(
            @ptrCast(@alignCast(store.settings)),
            "changed::" ++ settings.shortcut_bindings,
            @ptrCast(&onSettingsChanged),
            self,
            null,
            .{},
        );
        self.store = store;
    }

    /// Unregisters callbacks, pauses recording, and releases the settings handle.
    pub fn deinit(self: *Bridge) void {
        if (self.disposed) return;
        self.disposed = true;
        self.setRecording(false);
        if (self.script_source) |src| {
            allocator.free(src);
            self.script_source = null;
        }
        if (self.message_handler != 0) {
            gobject.signalHandlerDisconnect(@ptrCast(@alignCast(self.manager)), self.message_handler);
            _ = webkit.webkit_user_content_manager_unregister_script_message_handler(self.manager, channel_name, null);
        }
        if (self.load_handler != 0) {
            gobject.signalHandlerDisconnect(@ptrCast(@alignCast(self.web_view)), self.load_handler);
        }
        if (self.store) |*store| {
            if (self.settings_handler != 0) {
                gobject.signalHandlerDisconnect(@ptrCast(@alignCast(store.settings)), self.settings_handler);
            }
            store.deinit();
            self.store = null;
        }
    }

    /// Toggles native Ctrl+Q / F11 / F1 accelerators off while any dsh view records a chord.
    fn setRecording(self: *Bridge, active: bool) void {
        if (self.recording == active) return;
        self.recording = active;
        if (active) recording_views += 1 else if (recording_views > 0) recording_views -= 1;
        const paused = recording_views > 0;
        if (gio.Application.getDefault()) |default_app| {
            const app: *gtk.Application = @ptrCast(@alignCast(default_app));
            gtk.Application.setAccelsForAction(app, "app.quit", @ptrCast(if (paused) &no_accels else &quit_accels));
            gtk.Application.setAccelsForAction(app, "win.fullscreen", @ptrCast(if (paused) &no_accels else &fullscreen_accels));
            gtk.Application.setAccelsForAction(app, "win.about", @ptrCast(if (paused) &no_accels else &about_accels));
        }
    }

    /// Writes one validated override document to GSettings and flushes it.
    fn writeBindings(self: *Bridge, raw: []const u8) bool {
        const store = self.store orelse return false;
        if (!store.shortcuts_available) return false;
        var doc = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return false;
        defer doc.deinit();
        if (!validShortcutDocument(doc.value)) return false;
        const value = allocator.dupeSentinel(u8, raw, 0) catch return false;
        defer allocator.free(value);
        if (gio.Settings.setString(store.settings, settings.shortcut_bindings, value.ptr) == 0) return false;
        gio.Settings.sync();
        return true;
    }

    /// Runs `win.close-current-view` on the active GTK window that owns this view.
    fn closeCurrentWindow(self: *Bridge) void {
        if (self.recording) return;
        if (gtk.Widget.getMapped(@ptrCast(@alignCast(self.web_view))) == 0) return;
        const root = gtk.Widget.getRoot(@ptrCast(@alignCast(self.web_view))) orelse return;
        if (gtk.Window.isActive(@ptrCast(@alignCast(root))) == 0) return;
        _ = gtk.Widget.activateAction(@ptrCast(@alignCast(root)), "win.close-current-view", null);
    }

    /// Resolves a reply with a JavaScript string built in the message's context.
    fn replyString(value: *anyopaque, reply_obj: *webkit.ScriptMessageReply, message: [*:0]const u8) void {
        const context = webkit.jsc_value_get_context(value);
        const result = webkit.jsc_value_new_string(context, message);
        defer gobject.Object.unref(@ptrCast(@alignCast(result)));
        webkit.webkit_script_message_reply_return_value(reply_obj, result);
    }

    /// Rejects a bridge request with an error message visible to JavaScript.
    fn replyError(reply_obj: *webkit.ScriptMessageReply, message: [*:0]const u8) c_int {
        webkit.webkit_script_message_reply_return_error_message(reply_obj, message);
        return 1;
    }

    /// Dispatches one validated bridge request and writes its reply.
    fn handleRequest(self: *Bridge, req: Request, value: *anyopaque, reply_obj: *webkit.ScriptMessageReply) c_int {
        if (std.mem.eql(u8, req.type, "get")) {
            if (self.store) |store| {
                if (!store.shortcuts_available) {
                    replyString(value, reply_obj, "");
                    return 1;
                }
                const stored = gio.Settings.getString(store.settings, settings.shortcut_bindings);
                defer glib.free(stored);
                replyString(value, reply_obj, stored);
            } else {
                replyString(value, reply_obj, "");
            }
            return 1;
        }
        if (std.mem.eql(u8, req.type, "write")) {
            const body = req.raw orelse return replyError(reply_obj, "Missing raw document");
            if (!self.writeBindings(body)) return replyError(reply_obj, "Shortcut write failed");
            replyString(value, reply_obj, "ok");
            return 1;
        }
        if (std.mem.eql(u8, req.type, "recording")) {
            self.setRecording(req.active orelse false);
            replyString(value, reply_obj, "ok");
            return 1;
        }
        if (std.mem.eql(u8, req.type, "closeWindow")) {
            self.closeCurrentWindow();
            replyString(value, reply_obj, "ok");
            return 1;
        }
        return replyError(reply_obj, "Unknown bridge request");
    }

    /// Handles script-message-with-reply-received from the injected script.
    fn onScriptMessage(
        _: *webkit.UserContentManager,
        value: *anyopaque,
        reply_obj: *webkit.ScriptMessageReply,
        user_data: ?*anyopaque,
    ) callconv(.c) c_int {
        const self: *Bridge = @ptrCast(@alignCast(user_data orelse return 1));
        if (self.disposed) return replyError(reply_obj, "Bridge disposed");
        if (webkit.jsc_value_is_string(value) == 0) return replyError(reply_obj, "Expected string payload");
        if (!self.is_trusted(self.context)) return replyError(reply_obj, "Untrusted page");
        const raw_z = webkit.jsc_value_to_string(value) orelse return replyError(reply_obj, "Unreadable payload");
        defer glib.free(raw_z);
        var parsed = std.json.parseFromSlice(Request, allocator, std.mem.span(raw_z), .{
            .ignore_unknown_fields = true,
        }) catch return replyError(reply_obj, "Invalid bridge request");
        defer parsed.deinit();
        const token = parsed.value.token orelse return replyError(reply_obj, "Missing bridge token");
        if (token.len != self.token.len or !std.crypto.timing_safe.eql([64]u8, token[0..64].*, self.token)) {
            return replyError(reply_obj, "Invalid bridge token");
        }
        return self.handleRequest(parsed.value, value, reply_obj);
    }

    /// Releases recording if navigation replaces a document that never reported stopping.
    fn onLoadChanged(_: *webkit.WebView, event: webkit.LoadEvent, user_data: ?*anyopaque) callconv(.c) void {
        if (event != .committed) return;
        const self: *Bridge = @ptrCast(@alignCast(user_data orelse return));
        if (!self.disposed) self.setRecording(false);
    }

    /// Refreshes the page's shortcut snapshot when GSettings changes externally.
    fn onSettingsChanged(_: *gio.Settings, _: [*:0]const u8, user_data: ?*anyopaque) callconv(.c) void {
        const self: *Bridge = @ptrCast(@alignCast(user_data orelse return));
        if (self.disposed or !self.is_trusted(self.context)) return;
        webkit.webkit_web_view_evaluate_javascript(self.web_view, external_reload_js, -1, null, null, null, null, null);
    }
};
