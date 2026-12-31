//! Player-readable diagnostics report: plain text, credential redaction, and
//! bounded output. Pure formatting so unit tests run without GTK.
const std = @import("std");
const i18n = @import("i18n.zig");

/// Facts rendered into a diagnostics report.
pub const Report = struct {
    /// Application version from the build manifest.
    app_version: []const u8,
    /// Whether this build is the Flatpak image.
    flatpak: bool,
    /// Runtime GTK version, or an unavailable marker.
    gtk_version: []const u8,
    /// Runtime libadwaita version, or an unavailable marker.
    adwaita_version: []const u8,
    /// Runtime WebKitGTK version, or an unavailable marker.
    webkit_version: []const u8,
    /// Resolved local dsh version, or an unavailable marker.
    dsh_version: []const u8,
    /// Resolved local dsh entry path, or an unavailable marker.
    dsh_path: []const u8,
    /// Connection mode label explaining which dsh was resolved.
    connection: ?[]const u8 = null,
    /// Directory holding dsh-adw application data.
    data_dir: []const u8,
    /// Directory holding dsh-adw cached files.
    cache_dir: []const u8,
};

/// Upper bound on the bytes returned by `render` and `sanitize`.
pub const max_output_bytes: usize = 32 * 1024;

/// Case-insensitive keywords that mark a line as credential-bearing.
const forbidden_keywords = [_][]const u8{
    "cookie",
    "authorization",
    "bearer",
    "token",
    "session",
    "password",
    "passwd",
    "secret",
    "credential",
    "api_key",
    "apikey",
    "api-key",
};

/// Formats a report as readable plain text, redacting credential lines.
pub fn render(allocator: std.mem.Allocator, report: Report) ![:0]u8 {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);

    try body.appendSlice(allocator, i18n._("dsh-adw diagnostics"));
    try body.appendSlice(allocator, "\n\n");
    try appendField(&body, allocator, i18n._("Application version"), report.app_version);
    try appendField(&body, allocator, i18n._("Installation"), if (report.flatpak) i18n._("Flatpak") else i18n._("Non-Flatpak"));
    try appendField(&body, allocator, i18n._("GTK"), report.gtk_version);
    try appendField(&body, allocator, i18n._("libadwaita"), report.adwaita_version);
    try appendField(&body, allocator, i18n._("WebKitGTK"), report.webkit_version);
    try body.append(allocator, '\n');

    try body.appendSlice(allocator, i18n._("dsh"));
    try body.append(allocator, '\n');
    try appendField(&body, allocator, i18n._("Version"), report.dsh_version);
    try appendField(&body, allocator, i18n._("Path"), report.dsh_path);
    if (report.connection) |connection| {
        try appendField(&body, allocator, i18n._("Connection"), connection);
    }
    try body.append(allocator, '\n');

    try appendField(&body, allocator, i18n._("Data directory"), report.data_dir);
    try appendField(&body, allocator, i18n._("Cache directory"), report.cache_dir);

    return sanitize(allocator, body.items);
}

/// Redacts every line containing a credential keyword and caps the result at
/// `max_output_bytes` on a valid UTF-8 boundary, marking truncation.
pub fn sanitize(allocator: std.mem.Allocator, raw: []const u8) ![:0]u8 {
    // A translated marker must still leave room for the newlines around it.
    const marker_label = i18n._("[truncated]");
    const truncated_marker = if (marker_label.len + 2 <= max_output_bytes) marker_label else "[truncated]";
    // Reserve one newline before the marker and one after it.
    const content_limit = max_output_bytes - truncated_marker.len - 2;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var truncated = false;
    var pos: usize = 0;
    while (pos < raw.len) {
        const line_end = std.mem.indexOfScalarPos(u8, raw, pos, '\n') orelse raw.len;
        const line = raw[pos..line_end];
        const text = if (hasForbiddenKeyword(line)) i18n._("[redacted]") else line;
        if (!try appendBoundedUtf8(&out, allocator, text, content_limit)) {
            truncated = true;
            break;
        }
        if (line_end < raw.len) {
            if (out.items.len >= content_limit) {
                truncated = true;
                break;
            }
            try out.append(allocator, '\n');
            pos = line_end + 1;
        } else {
            pos = raw.len;
        }
    }

    if (truncated) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }
        try out.appendSlice(allocator, truncated_marker);
        try out.append(allocator, '\n');
    }
    return try out.toOwnedSliceSentinel(allocator, 0);
}

/// Appends a labeled line to the report body, redacting the whole value when
/// it carries a credential keyword and flattening embedded line breaks.
fn appendField(out: *std.ArrayList(u8), allocator: std.mem.Allocator, label: []const u8, value: []const u8) !void {
    try out.appendSlice(allocator, label);
    try out.appendSlice(allocator, ": ");
    if (hasForbiddenKeyword(value)) {
        try out.appendSlice(allocator, i18n._("[redacted]"));
    } else {
        for (clampField(value)) |byte| {
            try out.append(allocator, if (byte == '\n' or byte == '\r') ' ' else byte);
        }
    }
    try out.append(allocator, '\n');
}

/// Caps one field before formatting so oversized input cannot grow the body.
fn clampField(value: []const u8) []const u8 {
    if (value.len <= max_output_bytes) return value;
    var end = max_output_bytes;
    while (end > 0 and (value[end] & 0xC0) == 0x80) end -= 1;
    return value[0..end];
}

/// Returns whether the line contains any forbidden keyword, ignoring ASCII case.
fn hasForbiddenKeyword(line: []const u8) bool {
    for (forbidden_keywords) |keyword| {
        if (std.ascii.findIgnoreCasePos(line, 0, keyword) != null) return true;
    }
    return false;
}

/// Appends `input` as valid UTF-8 up to `limit` bytes; returns false when
/// remaining input bytes no longer fit or a sequence would cross the limit.
fn appendBoundedUtf8(out: *std.ArrayList(u8), allocator: std.mem.Allocator, input: []const u8, limit: usize) !bool {
    const replacement = "\xEF\xBF\xBD";
    var i: usize = 0;
    while (i < input.len) {
        const seq = validUtf8Length(input, i);
        const chunk = if (seq) |len| input[i .. i + len] else replacement;
        if (out.items.len + chunk.len > limit) return false;
        try out.appendSlice(allocator, chunk);
        i += seq orelse 1;
    }
    return true;
}

/// Returns the length of the valid UTF-8 sequence at `index`, or null for one
/// stray byte that must become a replacement character.
fn validUtf8Length(input: []const u8, index: usize) ?usize {
    const byte = input[index];
    if (byte < 0x80) return 1;
    const len = std.unicode.utf8ByteSequenceLength(byte) catch return null;
    if (index + len > input.len) return null;
    if (!std.unicode.utf8ValidateSlice(input[index .. index + len])) return null;
    return len;
}

test "render includes all fields and installation form" {
    const allocator = std.testing.allocator;
    const report = Report{
        .app_version = "1.2.3",
        .flatpak = false,
        .gtk_version = "4.20.0",
        .adwaita_version = "1.8.0",
        .webkit_version = "2.48.0",
        .dsh_version = "0.9.1",
        .dsh_path = "/usr/bin/dsh",
        .connection = "http://127.0.0.1:4100/",
        .data_dir = "/home/user/.local/share/dsh-adw/data",
        .cache_dir = "/home/user/.cache/dsh-adw",
    };
    const text = try render(allocator, report);
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "dsh-adw diagnostics") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Application version: 1.2.3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Installation: Non-Flatpak") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "GTK: 4.20.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "libadwaita: 1.8.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "WebKitGTK: 2.48.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "dsh\nVersion: 0.9.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Path: /usr/bin/dsh") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Connection: http://127.0.0.1:4100/") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Data directory: /home/user/.local/share/dsh-adw/data") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Cache directory: /home/user/.cache/dsh-adw") != null);

    var flatpak_report = report;
    flatpak_report.flatpak = true;
    flatpak_report.connection = null;
    const flatpak_text = try render(allocator, flatpak_report);
    defer allocator.free(flatpak_text);

    try std.testing.expect(std.mem.indexOf(u8, flatpak_text, "Installation: Flatpak") != null);
    try std.testing.expect(std.mem.indexOf(u8, flatpak_text, "Connection:") == null);
    try std.testing.expect(std.mem.indexOf(u8, flatpak_text, "Application version: 1.2.3") != null);
}

test "sanitize redacts credential lines and keeps safe lines" {
    const allocator = std.testing.allocator;
    const raw =
        "Cookie: sid=abc\n" ++
        "Set-Cookie: a=b\n" ++
        "Authorization: Bearer SUPER_SECRET\n" ++
        "Bearer xyz\n" ++
        "GET /?token=abc123\n" ++
        "token=abc\n" ++
        "session=xyz\n" ++
        "password=hunter2\n" ++
        "api_key=k\n" ++
        "api-key=k\n" ++
        "safe line one\n" ++
        "GTK: 4.20.0\n";
    const clean = try sanitize(allocator, raw);
    defer allocator.free(clean);

    for ([_][]const u8{
        "sid=abc",   "a=b",       "SUPER_SECRET", "Bearer xyz",
        "abc123",    "token=abc", "session=xyz",  "hunter2",
        "api_key=k", "api-key=k", "cookie",       "authorization",
        "bearer",    "token",     "session",      "password",
        "passwd",    "secret",    "credential",   "api_key",
        "apikey",    "api-key",
    }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, clean, needle) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, clean, "safe line one\nGTK: 4.20.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, clean, "[redacted]") != null);
}

test "render redacts credentials in report fields" {
    const allocator = std.testing.allocator;
    const report = Report{
        .app_version = "1.0.0",
        .flatpak = false,
        .gtk_version = "4.20.0",
        .adwaita_version = "1.8.0",
        .webkit_version = "2.48.0",
        .dsh_version = "0.1.0\nsplit",
        .dsh_path = "/opt/dsh/bin/dsh?token=secretvalue",
        .connection = "http://127.0.0.1:4100/?session=abc123",
        .data_dir = "/home/user/.local/share/dsh-adw/data",
        .cache_dir = "/home/user/.cache/token=\nSAMPLE_VALUE",
    };
    const text = try render(allocator, report);
    defer allocator.free(text);

    try std.testing.expect(std.mem.indexOf(u8, text, "secretvalue") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "SAMPLE_VALUE") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\nSAMPLE_VALUE") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "token") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "session") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "abc123") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Application version: 1.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Version: 0.1.0 split\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Path: [redacted]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Cache directory: [redacted]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Data directory: /home/user/.local/share/dsh-adw/data") != null);
}

test "sanitize bounds oversized input on a UTF-8 boundary" {
    const allocator = std.testing.allocator;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);
    while (raw.items.len < max_output_bytes + 4096) {
        try raw.appendSlice(allocator, "line: 界界界\n");
    }
    const clean = try sanitize(allocator, raw.items);
    defer allocator.free(clean);

    try std.testing.expect(clean.len <= max_output_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean));
    try std.testing.expect(std.mem.indexOf(u8, clean, "[truncated]") != null);
    try std.testing.expect(std.mem.endsWith(u8, clean, "\n"));

    var long_line: std.ArrayList(u8) = .empty;
    defer long_line.deinit(allocator);
    try long_line.appendSlice(allocator, "Path: ");
    while (long_line.items.len < max_output_bytes + 4096) try long_line.append(allocator, 'x');
    const one = try sanitize(allocator, long_line.items);
    defer allocator.free(one);

    try std.testing.expect(one.len <= max_output_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(one));
    try std.testing.expect(std.mem.indexOf(u8, one, "[truncated]") != null);

    const invalid = try sanitize(allocator, "safe \xFF line\n");
    defer allocator.free(invalid);
    try std.testing.expect(std.unicode.utf8ValidateSlice(invalid));
}

test "render bounds oversized fields" {
    const allocator = std.testing.allocator;
    var huge: std.ArrayList(u8) = .empty;
    defer huge.deinit(allocator);
    while (huge.items.len < max_output_bytes * 2) try huge.appendSlice(allocator, "界");
    var sensitive: std.ArrayList(u8) = .empty;
    defer sensitive.deinit(allocator);
    try sensitive.appendSlice(allocator, "/opt/dsh/PREFIX");
    while (sensitive.items.len < max_output_bytes) try sensitive.append(allocator, 'x');
    try sensitive.appendSlice(allocator, "?token=secret-tail");
    const report = Report{
        .app_version = huge.items,
        .flatpak = true,
        .gtk_version = "4.20.0",
        .adwaita_version = "1.8.0",
        .webkit_version = "2.48.0",
        .dsh_version = huge.items,
        .dsh_path = huge.items,
        .connection = null,
        .data_dir = huge.items,
        .cache_dir = huge.items,
    };
    const text = try render(allocator, report);
    defer allocator.free(text);

    try std.testing.expect(text.len <= max_output_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.indexOf(u8, text, "[truncated]") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "dsh-adw diagnostics") != null);

    var bounded = report;
    bounded.app_version = "1.0.0";
    bounded.gtk_version = "4.20.0";
    bounded.adwaita_version = "1.8.0";
    bounded.webkit_version = "2.48.0";
    bounded.dsh_version = "0.1.0";
    bounded.dsh_path = sensitive.items;
    bounded.data_dir = "/tmp/data";
    bounded.cache_dir = "/tmp/cache";
    const redacted = try render(allocator, bounded);
    defer allocator.free(redacted);

    try std.testing.expect(std.mem.indexOf(u8, redacted, "/opt/dsh/PREFIX") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "secret-tail") == null);
    try std.testing.expect(std.mem.indexOf(u8, redacted, "Path: [redacted]\n") != null);
}
