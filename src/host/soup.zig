//! Minimal libsoup 3 ABI used by the dsh web probe and runtime downloader.
/// Opaque `SoupSession` instance.
pub const Session = opaque {};
/// Opaque `SoupMessage` instance.
pub const Message = opaque {};
/// Opaque `SoupMessageHeaders` collection.
pub const MessageHeaders = opaque {};

/// Keeps `soup_session_send_and_read` from following a `303` to the token page.
pub const no_redirect: c_uint = 1 << 1;

/// Creates a session with the default proxy resolver.
pub extern fn soup_session_new() *Session;
/// Sets the timeout applied to every request of the session.
pub extern fn soup_session_set_timeout(session: *Session, timeout: u32) void;
/// Sends a message and returns the whole body, or null on failure.
pub extern fn soup_session_send_and_read(
    session: *Session,
    message: *Message,
    cancellable: ?*anyopaque,
    err: ?*?*anyopaque,
) ?*Bytes;
/// Creates a request message; the caller owns it.
pub extern fn soup_message_new(method: [*:0]const u8, uri: [*:0]const u8) ?*Message;
/// Sets `SoupMessageFlags` on the request.
pub extern fn soup_message_set_flags(message: *Message, flags: c_uint) void;
/// Returns the status code of a finished message.
pub extern fn soup_message_get_status(message: *Message) c_uint;
/// Returns the headers sent with the request.
pub extern fn soup_message_get_request_headers(message: *Message) *MessageHeaders;
/// Returns the headers received with the response.
pub extern fn soup_message_get_response_headers(message: *Message) *MessageHeaders;
/// Returns the first value of a header, or null when it is absent.
pub extern fn soup_message_headers_get_one(headers: *MessageHeaders, name: [*:0]const u8) ?[*:0]const u8;
/// Appends a header value to the request.
pub extern fn soup_message_headers_append(
    headers: *MessageHeaders,
    name: [*:0]const u8,
    value: [*:0]const u8,
) void;

/// A `GBytes` reply body, owned by the caller.
pub const Bytes = extern struct {
    _: u8 = 0,
};

/// Returns the body bytes and their length.
pub extern fn g_bytes_get_data(bytes: *Bytes, size: ?*usize) ?[*]const u8;
/// Drops a reference to a `GBytes`.
pub extern fn g_bytes_unref(bytes: *Bytes) void;
/// Drops a reference to a GObject.
pub extern fn g_object_unref(object: *anyopaque) void;
