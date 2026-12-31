//! Minimal WebKitGTK 6 ABI used by the web view.

const std = @import("std");
const gdk = @import("gdk");
const glib = @import("glib");

/// Opaque `WebKitNetworkSession` instance.
pub const NetworkSession = opaque {};
/// Opaque `WebKitNavigationAction` passed to `decide-policy`.
pub const NavigationAction = opaque {};
/// Opaque `WebKitURIRequest` inspected during policy decisions.
pub const URIRequest = opaque {};
/// Opaque `WebKitWebView` widget instance.
pub const WebView = opaque {};
/// Opaque `WebKitCookieManager` associated with a network session.
pub const CookieManager = opaque {};
/// Opaque `WebKitUserContentManager` instance.
pub const UserContentManager = opaque {};
/// Opaque `WebKitUserStyleSheet` instance.
pub const UserStyleSheet = opaque {};
/// Opaque `WebKitUserScript` instance.
pub const UserScript = opaque {};
/// Opaque `WebKitScriptMessageReply` passed to message-with-reply handlers.
pub const ScriptMessageReply = opaque {};

/// `WEBKIT_USER_SCRIPT_INJECT_AT_DOCUMENT_START` from WebKitUserScript.h.
pub const inject_at_document_start: c_int = 0;

/// `WEBCookiePersistentStorage` value for a SQLite cookie database.
pub const persistent_storage_sqlite: c_int = 1;
/// `WebKitCookiePolicy` value that stores every cookie offered.
pub const policy_accept_always: c_int = 0;
/// `WebKitUserStyleLevel` value whose rules override the page's own.
pub const user_style_level_user: c_int = 0;
/// `WebKitUserContentInjectedFrames` value that skips nested frames.
pub const inject_top_frame: c_int = 1;

/// Error domains reported by WebKitWebView::load-failed.
pub extern fn webkit_network_error_quark() glib.Quark;
/// Policy decisions are not transport failures.
pub extern fn webkit_policy_error_quark() glib.Quark;
/// WEBKIT_NETWORK_ERROR_CANCELLED.
pub const network_cancelled: c_int = 302;
/// WebKitWebProcessTerminationReason passed to web-process-terminated.
pub const WebProcessTerminationReason = enum(c_int) {
    /// The web process crashed.
    crashed,
    /// The web process reached its memory limit.
    exceeded_memory_limit,
    /// The client explicitly stopped the process.
    terminated_by_api,
    _,
};
/// Main resource load stages from WebKitLoadEvent.
pub const LoadEvent = enum(c_int) {
    /// A provisional main-frame navigation began.
    started,
    /// A provisional request was redirected.
    redirected,
    /// The new document replaced the previous one.
    committed,
    /// The load ended, successfully or otherwise.
    finished,
};

/// Creates a WebKit network session with explicit data and cache directories.
pub extern fn webkit_network_session_new(
    data_directory: ?[*:0]const u8,
    cache_directory: ?[*:0]const u8,
) *NetworkSession;

/// Returns the GType of WebKitWebView.
pub extern fn webkit_web_view_get_type() usize;
/// Whether the current web process responds to WebKit's checks.
pub extern fn webkit_web_view_get_is_web_process_responsive(web_view: *WebView) c_int;

/// Runtime WebKitGTK major version for the About diagnostics.
pub extern fn webkit_get_major_version() c_uint;
/// Runtime WebKitGTK minor version for the About diagnostics.
pub extern fn webkit_get_minor_version() c_uint;
/// Runtime WebKitGTK micro version for the About diagnostics.
pub extern fn webkit_get_micro_version() c_uint;
/// Sets the background drawn when the page does not supply one.
pub extern fn webkit_web_view_set_background_color(web_view: *WebView, color: *const gdk.RGBA) void;
/// Loads a URI in a WebKit view.
pub extern fn webkit_web_view_load_uri(web_view: *WebView, uri: [*:0]const u8) void;
/// Reloads the current document.
pub extern fn webkit_web_view_reload(web_view: *WebView) void;
/// Reloads the current document, ignoring cached responses.
pub extern fn webkit_web_view_reload_bypass_cache(web_view: *WebView) void;
/// Returns the current page zoom factor.
pub extern fn webkit_web_view_get_zoom_level(web_view: *WebView) f64;
/// Sets the page zoom factor.
pub extern fn webkit_web_view_set_zoom_level(web_view: *WebView, zoom_level: f64) void;
/// Returns the current document title.
pub extern fn webkit_web_view_get_title(web_view: *WebView) ?[*:0]const u8;
/// Returns the URI the view is currently showing, or NULL before the first load.
pub extern fn webkit_web_view_get_uri(web_view: *WebView) ?[*:0]const u8;
/// Returns the mutable `WebKitSettings` of a view.
pub extern fn webkit_web_view_get_settings(web_view: *WebView) *anyopaque;
/// Enables mock audio/video capture devices for automated tests.
pub extern fn webkit_settings_set_enable_mock_capture_devices(settings: *anyopaque, enabled: c_int) void;
/// Converts a point font size into the pixel size WebKit settings expect.
pub extern fn webkit_settings_font_size_to_pixels(points: c_uint) c_uint;

/// Returns the manager that owns a view's user styles and scripts.
pub extern fn webkit_web_view_get_user_content_manager(web_view: *WebView) *UserContentManager;
/// Creates a style sheet injected at the user level of every loaded page.
pub extern fn webkit_user_style_sheet_new(
    source: [*:0]const u8,
    injected_frames: c_int,
    level: c_int,
    allow_list: ?[*:null]?[*:0]const u8,
    block_list: ?[*:null]?[*:0]const u8,
) *UserStyleSheet;
/// Adds a style sheet for pages loaded next; the manager keeps its own reference.
pub extern fn webkit_user_content_manager_add_style_sheet(manager: *UserContentManager, sheet: *UserStyleSheet) void;
/// Drops a reference taken by `webkit_user_style_sheet_new`.
pub extern fn webkit_user_style_sheet_unref(sheet: *UserStyleSheet) void;
/// Creates a user script injected into the top frame.
pub extern fn webkit_user_script_new(
    source: [*:0]const u8,
    injected_frames: c_int,
    injection_time: c_int,
    allow_list: ?[*:null]?[*:0]const u8,
    block_list: ?[*:null]?[*:0]const u8,
) *UserScript;
/// Adds a user script for pages loaded next; the manager keeps its own reference.
pub extern fn webkit_user_content_manager_add_script(manager: *UserContentManager, script: *UserScript) void;
/// Drops a reference taken by `webkit_user_script_new`.
pub extern fn webkit_user_script_unref(script: *UserScript) void;
/// Registers a named `webkit.messageHandlers.<name>.postMessage` channel with replies.
pub extern fn webkit_user_content_manager_register_script_message_handler_with_reply(
    manager: *UserContentManager,
    name: [*:0]const u8,
    world_name: ?[*:0]const u8,
) c_int;
/// Unregisters a script message handler registered with reply support.
pub extern fn webkit_user_content_manager_unregister_script_message_handler(
    manager: *UserContentManager,
    name: [*:0]const u8,
    world_name: ?[*:0]const u8,
) void;
/// Resolves a message reply with a JavaScript value.
pub extern fn webkit_script_message_reply_return_value(reply: *ScriptMessageReply, value: *anyopaque) void;
/// Resolves a message reply as a rejected Promise with `error_message`.
pub extern fn webkit_script_message_reply_return_error_message(reply: *ScriptMessageReply, error_message: [*:0]const u8) void;
/// Returns whether a JSC value is a string.
pub extern fn jsc_value_is_string(value: *anyopaque) c_int;
/// Converts a JSC string value to a newly allocated UTF-8 C string; caller frees with `glib.free`.
pub extern fn jsc_value_to_string(value: *anyopaque) ?[*:0]u8;
/// Returns the JSContext associated with a JSC value.
pub extern fn jsc_value_get_context(value: *anyopaque) *anyopaque;
/// Creates a new JavaScript string in `context`.
pub extern fn jsc_value_new_string(context: *anyopaque, text: [*:0]const u8) *anyopaque;

/// Returns the cookie manager of a network session.
pub extern fn webkit_network_session_get_cookie_manager(session: *NetworkSession) *CookieManager;

/// Returns the network session that a WebKit view uses.
pub extern fn webkit_web_view_get_network_session(web_view: *WebView) *NetworkSession;
/// Stores cookies in `filename` so they survive restarts.
pub extern fn webkit_cookie_manager_set_persistent_storage(
    manager: *CookieManager,
    filename: [*:0]const u8,
    storage: c_int,
) void;
/// Selects which cookies the manager keeps.
pub extern fn webkit_cookie_manager_set_accept_policy(manager: *CookieManager, policy: c_int) void;
/// Reads the session cookies WebKit would send to this URI.
pub extern fn webkit_cookie_manager_get_cookies(
    manager: *CookieManager,
    uri: [*:0]const u8,
    cancellable: ?*anyopaque,
    callback: *const fn (?*anyopaque, *anyopaque, ?*anyopaque) callconv(.c) void,
    data: ?*anyopaque,
) void;
/// The caller owns the list and all its SoupCookies.
pub extern fn webkit_cookie_manager_get_cookies_finish(
    manager: *CookieManager,
    result: *anyopaque,
    err: ?*?*glib.Error,
) ?*glib.List;
/// Adds a cookie asynchronously; `finish` reports success.
pub extern fn webkit_cookie_manager_add_cookie(
    manager: *CookieManager,
    cookie: *Cookie,
    cancellable: ?*anyopaque,
    callback: ?*const fn (?*anyopaque, *anyopaque, ?*anyopaque) callconv(.c) void,
    data: ?*anyopaque,
) void;
/// Completes `add_cookie`; returns false when WebKit rejected the cookie.
pub extern fn webkit_cookie_manager_add_cookie_finish(
    manager: *CookieManager,
    result: *anyopaque,
    err: ?*anyopaque,
) c_int;

/// A cookie to add through the cookie manager.
pub const Cookie = opaque {
    /// libsoup assumes its caller has already checked the domain and expiry.
    pub fn appliesTo(cookie: *Cookie, uri: *glib.Uri) bool {
        if (soup_cookie_domain_matches(cookie, uri.getHost() orelse return false) == 0) return false;
        if (soup_cookie_get_expires(cookie)) |expiry| {
            if (expiry.toUnix() <= @divTrunc(glib.getRealTime(), 1_000_000)) return false;
        }
        return soup_cookie_applies_to_uri(cookie, uri) != 0;
    }

    /// Preserve server path and expiry while restricting the cookie to its issuing host.
    pub fn forOrigin(clean: [*:0]const u8, header: [*:0]const u8) !*Cookie {
        const uri = glib.Uri.parse(clean, .{ .encoded_path = true }, null) orelse return error.NoCookie;
        defer uri.unref();
        const host = uri.getHost() orelse return error.NoCookie;
        const cookie = soup_cookie_parse(header, uri) orelse return error.NoCookie;
        errdefer soup_cookie_free(cookie);
        if (!cookie.appliesTo(uri)) return error.NoCookie;
        soup_cookie_set_domain(cookie, host);
        if (std.ascii.eqlIgnoreCase(std.mem.span(uri.getScheme()), "https")) soup_cookie_set_secure(cookie, 1);
        soup_cookie_set_http_only(cookie, 1);
        soup_cookie_set_same_site_policy(cookie, same_site_strict);
        return cookie;
    }
};
/// `SoupSameSitePolicy` value for cookies that stay on their own site.
pub const same_site_strict: c_int = 2;

/// Parse server attributes and derive missing scope from the response URI.
extern fn soup_cookie_parse(header: [*:0]const u8, origin: *glib.Uri) ?*Cookie;
/// The cookie owns the returned name.
pub extern fn soup_cookie_get_name(cookie: *Cookie) [*:0]const u8;
/// The cookie owns the returned value.
pub extern fn soup_cookie_get_value(cookie: *Cookie) [*:0]const u8;
/// Limit the cookie to the host which issued it.
extern fn soup_cookie_set_domain(cookie: *Cookie, domain: [*:0]const u8) void;
/// Check the domain separately because applies_to_uri assumes it matches.
pub extern fn soup_cookie_domain_matches(cookie: *Cookie, host: [*:0]const u8) c_int;
/// Check the path and secure transport requirements.
pub extern fn soup_cookie_applies_to_uri(cookie: *Cookie, uri: *glib.Uri) c_int;
/// Borrow the expiry, absent for a session cookie.
pub extern fn soup_cookie_get_expires(cookie: *Cookie) ?*glib.DateTime;
/// Keep the cookie unavailable to scripts.
extern fn soup_cookie_set_http_only(cookie: *Cookie, value: c_int) void;
/// Restricts the cookie to TLS connections.
extern fn soup_cookie_set_secure(cookie: *Cookie, value: c_int) void;
/// Sets when the browser sends the cookie on cross-site requests.
extern fn soup_cookie_set_same_site_policy(cookie: *Cookie, policy: c_int) void;
/// Frees an owned SoupCookie.
pub extern fn soup_cookie_free(cookie: *Cookie) void;

/// Opaque `WebKitWebContext` shared by every view created without one.
pub const Context = opaque {};
/// `GAsyncReadyCallback` handed to `webkit_web_view_evaluate_javascript`.
pub const AsyncReadyCallback = *const fn (?*anyopaque, *anyopaque, ?*anyopaque) callconv(.c) void;
/// A right-click menu WebKit is about to show.
pub const ContextMenu = opaque {};
/// One entry in a `ContextMenu`.
pub const ContextMenuItem = opaque {};
/// The element under a right click, as WebKit classified it.
pub const HitTestResult = opaque {};
/// Editing state of the focused editable element.
pub const EditorState = opaque {};

/// `WEBKIT_CONTEXT_MENU_ACTION_COPY`: copies the current selection.
pub const context_menu_copy: c_int = 14;

/// Returns the context views created without one share.
pub extern fn webkit_web_context_get_default() *Context;
/// Turns spell checking, and the enchant backends behind it, on or off.
pub extern fn webkit_web_context_set_spell_checking_enabled(context: *Context, enabled: c_int) void;
/// Exposes a host path (such as the PipeWire socket) inside WebKit's process sandbox.
pub extern fn webkit_web_context_add_path_to_sandbox(context: *Context, path: [*:0]const u8, read_only: c_int) void;
/// Seeds initial notification allow/deny origins before launching web processes.
pub extern fn webkit_web_context_initialize_notification_permissions(
    context: *Context,
    allowed_origins: ?*glib.List,
    disallowed_origins: ?*glib.List,
) void;
/// Evaluates `script` in the view's page; the result arrives through `callback`.
pub extern fn webkit_web_view_evaluate_javascript(web_view: *WebView, script: [*:0]const u8, length: isize, world_name: ?[*:0]const u8, source_uri: ?[*:0]const u8, cancellable: ?*anyopaque, callback: ?AsyncReadyCallback, user_data: ?*anyopaque) void;
/// Releases the result of `webkit_web_view_evaluate_javascript`.
pub extern fn webkit_web_view_evaluate_javascript_finish(web_view: *WebView, result: *anyopaque, err: ?*anyopaque) ?*anyopaque;
/// Returns the editing state of the focused editable element.
pub extern fn webkit_web_view_get_editor_state(web_view: *WebView) *EditorState;
/// Whether the focused editor can undo.
pub extern fn webkit_editor_state_is_undo_available(state: *EditorState) c_int;
/// Whether the focused editor can redo.
pub extern fn webkit_editor_state_is_redo_available(state: *EditorState) c_int;
/// Whether the focused editor has a selection to cut.
pub extern fn webkit_editor_state_is_cut_available(state: *EditorState) c_int;
/// Whether the focused editor has a selection to copy.
pub extern fn webkit_editor_state_is_copy_available(state: *EditorState) c_int;
/// Whether the focused editor can paste the clipboard.
pub extern fn webkit_editor_state_is_paste_available(state: *EditorState) c_int;
/// Runs a WebKit editing command such as `Copy` on the focused editor.
pub extern fn webkit_web_view_execute_editing_command(web_view: *WebView, command: [*:0]const u8) void;
/// Whether the right click landed on an editable element.
pub extern fn webkit_hit_test_result_context_is_editable(result: *HitTestResult) c_int;
/// Whether the right click landed inside a selection.
pub extern fn webkit_hit_test_result_context_is_selection(result: *HitTestResult) c_int;
/// Empties a context menu so the caller can rebuild it.
pub extern fn webkit_context_menu_remove_all(menu: *ContextMenu) void;
/// Appends an entry to a context menu.
pub extern fn webkit_context_menu_append(menu: *ContextMenu, item: *ContextMenuItem) void;
/// Creates a separator entry.
pub extern fn webkit_context_menu_item_new_separator() *ContextMenuItem;
/// Creates an entry that activates `action` and shows `label`.
pub extern fn webkit_context_menu_item_new_from_gaction(action: *anyopaque, label: [*:0]const u8, target: ?*anyopaque) *ContextMenuItem;
/// Creates an entry that runs a built-in WebKit action.
pub extern fn webkit_context_menu_item_new_from_stock_action_with_label(action: c_int, label: [*:0]const u8) *ContextMenuItem;

/// Returns the request that triggered a navigation action.
pub extern fn webkit_navigation_action_get_request(action: *NavigationAction) *URIRequest;
/// Returns the URI of a WebKit URI request.
pub extern fn webkit_uri_request_get_uri(request: *URIRequest) [*:0]const u8;

/// Interface implemented by WebKit permission requests.
pub const PermissionRequest = opaque {};
/// Permission request for audio, video, or display capture devices.
pub const UserMediaPermissionRequest = opaque {};
/// Permission request for reading the clipboard via the Async Clipboard API.
pub const ClipboardPermissionRequest = opaque {};
/// Permission request for showing web notifications.
pub const NotificationPermissionRequest = opaque {};
/// Query object passed to `query-permission-state`.
pub const PermissionStateQuery = opaque {};
/// Serialized web security origin (`scheme`, `host`, `port`).
pub const SecurityOrigin = opaque {};
/// Web notification passed to `show-notification`.
pub const Notification = opaque {};

/// `WEBKIT_PERMISSION_STATE_GRANTED`: feature access is granted.
pub const permission_state_granted: c_int = 0;
/// `WEBKIT_PERMISSION_STATE_DENIED`: feature access is denied.
pub const permission_state_denied: c_int = 1;
/// `WEBKIT_PERMISSION_STATE_PROMPT`: feature access prompts the user.
pub const permission_state_prompt: c_int = 2;

/// Returns the GType of `WebKitPermissionRequest`.
pub extern fn webkit_permission_request_get_type() usize;
/// Grants a pending permission request.
pub extern fn webkit_permission_request_allow(request: *PermissionRequest) void;
/// Denies a pending permission request.
pub extern fn webkit_permission_request_deny(request: *PermissionRequest) void;

/// Returns the GType of `WebKitUserMediaPermissionRequest`.
pub extern fn webkit_user_media_permission_request_get_type() usize;
/// Whether the media request asks for an audio input device (microphone).
pub extern fn webkit_user_media_permission_is_for_audio_device(request: *UserMediaPermissionRequest) c_int;
/// Whether the media request asks for a video input device (camera).
pub extern fn webkit_user_media_permission_is_for_video_device(request: *UserMediaPermissionRequest) c_int;
/// Whether the media request asks for a display capture device (screen share).
pub extern fn webkit_user_media_permission_is_for_display_device(request: *UserMediaPermissionRequest) c_int;

/// Returns the GType of `WebKitClipboardPermissionRequest`.
pub extern fn webkit_clipboard_permission_request_get_type() usize;
/// Returns the GType of `WebKitNotificationPermissionRequest`.
pub extern fn webkit_notification_permission_request_get_type() usize;

/// Increments the reference count of a permission state query.
pub extern fn webkit_permission_state_query_ref(query: *PermissionStateQuery) *PermissionStateQuery;
/// Decrements the reference count of a permission state query.
pub extern fn webkit_permission_state_query_unref(query: *PermissionStateQuery) void;
/// Returns the W3C permission name queried by the page.
pub extern fn webkit_permission_state_query_get_name(query: *PermissionStateQuery) [*:0]const u8;
/// Returns the security origin making the permission query.
pub extern fn webkit_permission_state_query_get_security_origin(query: *PermissionStateQuery) *SecurityOrigin;
/// Completes a permission state query with a `WebKitPermissionState` value.
pub extern fn webkit_permission_state_query_finish(query: *PermissionStateQuery, state: c_int) void;

/// Creates a `WebKitSecurityOrigin` for `uri`, or NULL if invalid.
pub extern fn webkit_security_origin_new_for_uri(uri: [*:0]const u8) ?*SecurityOrigin;
/// Drops a reference to `origin`.
pub extern fn webkit_security_origin_unref(origin: *SecurityOrigin) void;
/// Serializes `origin` into a newly allocated string owned by the caller.
pub extern fn webkit_security_origin_to_string(origin: *SecurityOrigin) ?[*:0]u8;

/// Returns the numeric identifier of a WebKit notification.
pub extern fn webkit_notification_get_id(notification: *Notification) u64;
/// Returns the title of a WebKit notification, if any.
pub extern fn webkit_notification_get_title(notification: *Notification) ?[*:0]const u8;
/// Returns the body text of a WebKit notification, if any.
pub extern fn webkit_notification_get_body(notification: *Notification) ?[*:0]const u8;
/// Notifies the page that the user clicked on the notification.
pub extern fn webkit_notification_clicked(notification: *Notification) void;
/// Requests closing an active WebKit notification.
pub extern fn webkit_notification_close(notification: *Notification) void;

/// Increments a GObject reference count.
extern fn g_object_ref(object: *anyopaque) ?*anyopaque;
/// Decrements a GObject reference count.
extern fn g_object_unref(object: ?*anyopaque) void;

/// Receives a page's dsh release version on the GTK main loop (borrowed for the call).
pub const BootVersionCallback = *const fn (ctx: ?*anyopaque, version: ?[*:0]const u8) callconv(.c) void;

/// Heap context for one in-flight JavaScript version evaluation.
const EvalBox = struct {
    /// Callback invoked once on completion.
    cb: BootVersionCallback,
    /// Opaque caller context forwarded to `cb`.
    ctx: ?*anyopaque,
    /// View retained until the callback finishes.
    view: *WebView,
};

/// Evaluates `__DSH_BOOT__.release.version` asynchronously in `view`.
pub fn evalBootVersion(view: *WebView, ctx: ?*anyopaque, cb: BootVersionCallback) void {
    const script: [:0]const u8 = "globalThis.__DSH_BOOT__ && globalThis.__DSH_BOOT__.release ? String(globalThis.__DSH_BOOT__.release.version || '') : '';";
    const box = std.heap.page_allocator.create(EvalBox) catch {
        cb(ctx, null);
        return;
    };
    box.* = .{ .cb = cb, .ctx = ctx, .view = view };
    _ = g_object_ref(view);
    webkit_web_view_evaluate_javascript(view, script.ptr, @intCast(script.len), null, null, null, &onEvalDone, box);
}

/// Releases the evaluation box and forwards the string result, if any.
fn onEvalDone(_: ?*anyopaque, result: *anyopaque, user_data: ?*anyopaque) callconv(.c) void {
    const box: *EvalBox = @ptrCast(@alignCast(user_data.?));
    defer {
        _ = g_object_unref(box.view);
        std.heap.page_allocator.destroy(box);
    }
    if (webkit_web_view_evaluate_javascript_finish(box.view, result, null)) |value| {
        defer _ = g_object_unref(value);
        if (jsc_value_is_string(value) != 0) {
            if (jsc_value_to_string(value)) |raw| {
                defer glib.free(raw);
                box.cb(box.ctx, std.mem.span(raw));
                return;
            }
        }
    }
    box.cb(box.ctx, null);
}
