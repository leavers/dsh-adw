//! Minimal WebKitGTK 6 ABI used by the web view.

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

/// `WEBCookiePersistentStorage` value for a SQLite cookie database.
pub const persistent_storage_sqlite: c_int = 1;
/// `WebKitCookiePolicy` value that stores every cookie offered.
pub const policy_accept_always: c_int = 0;

/// Creates a WebKit network session with explicit data and cache directories.
pub extern fn webkit_network_session_new(
    data_directory: ?[*:0]const u8,
    cache_directory: ?[*:0]const u8,
) *NetworkSession;

/// Returns the GType of WebKitWebView.
pub extern fn webkit_web_view_get_type() usize;

/// Loads a URI in a WebKit view.
pub extern fn webkit_web_view_load_uri(web_view: *WebView, uri: [*:0]const u8) void;
/// Reloads the current document.
pub extern fn webkit_web_view_reload(web_view: *WebView) void;
pub extern fn webkit_web_view_reload_bypass_cache(web_view: *WebView) void;
pub extern fn webkit_web_view_get_zoom_level(web_view: *WebView) f64;
pub extern fn webkit_web_view_set_zoom_level(web_view: *WebView, zoom_level: f64) void;
/// Returns the current document title.
pub extern fn webkit_web_view_get_title(web_view: *WebView) ?[*:0]const u8;
pub extern fn webkit_web_view_get_settings(web_view: *WebView) *anyopaque;
pub extern fn webkit_settings_font_size_to_pixels(points: c_uint) c_uint;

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
pub const Cookie = opaque {};
/// `SoupSameSitePolicy` value for cookies that stay on their own site.
pub const same_site_strict: c_int = 2;

/// Creates a cookie for `domain` and `path` lasting `max_age` seconds.
pub extern fn soup_cookie_new(
    name: [*:0]const u8,
    value: [*:0]const u8,
    domain: [*:0]const u8,
    path: [*:0]const u8,
    max_age: c_int,
) ?*Cookie;
/// Makes the cookie invisible to scripts.
pub extern fn soup_cookie_set_http_only(cookie: *Cookie, value: c_int) void;
/// Restricts the cookie to TLS connections.
pub extern fn soup_cookie_set_secure(cookie: *Cookie, value: c_int) void;
/// Sets when the browser sends the cookie on cross-site requests.
pub extern fn soup_cookie_set_same_site_policy(cookie: *Cookie, policy: c_int) void;
/// Frees a cookie created by `soup_cookie_new`.
pub extern fn soup_cookie_free(cookie: *Cookie) void;

/// Returns the request that triggered a navigation action.
pub extern fn webkit_navigation_action_get_request(action: *NavigationAction) *URIRequest;
/// Returns the URI of a WebKit URI request.
pub extern fn webkit_uri_request_get_uri(request: *URIRequest) [*:0]const u8;
