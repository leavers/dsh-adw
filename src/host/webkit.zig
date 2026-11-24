//! Minimal WebKitGTK 6 ABI used by the web view.
pub const NetworkSession = opaque {};
pub const NavigationAction = opaque {};
pub const URIRequest = opaque {};
pub const WebView = opaque {};

pub extern fn webkit_network_session_new(
    data_directory: ?[*:0]const u8,
    cache_directory: ?[*:0]const u8,
) *NetworkSession;

pub extern fn webkit_web_view_get_type() usize;

pub extern fn webkit_web_view_load_uri(web_view: *WebView, uri: [*:0]const u8) void;
pub extern fn webkit_web_view_reload(web_view: *WebView) void;
pub extern fn webkit_web_view_get_title(web_view: *WebView) ?[*:0]const u8;

pub extern fn webkit_navigation_action_get_request(action: *NavigationAction) *URIRequest;
pub extern fn webkit_uri_request_get_uri(request: *URIRequest) [*:0]const u8;
