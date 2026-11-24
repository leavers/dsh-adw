//! Minimal WebKitGTK 6 ABI used by the web view.
pub const NetworkSession = opaque {};
pub const NavigationAction = opaque {};
pub const URIRequest = opaque {};
pub const WebView = opaque {};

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
/// Returns the current document title.
pub extern fn webkit_web_view_get_title(web_view: *WebView) ?[*:0]const u8;

/// Returns the request that triggered a navigation action.
pub extern fn webkit_navigation_action_get_request(action: *NavigationAction) *URIRequest;
/// Returns the URI of a WebKit URI request.
pub extern fn webkit_uri_request_get_uri(request: *URIRequest) [*:0]const u8;
