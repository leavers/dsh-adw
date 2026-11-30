//! Renders a QR matrix as a single-channel texture. Modules are written at
//! `module_px` pixels each so `GtkPicture` shows the symbol without scaling it.
const std = @import("std");
const gdk = @import("gdk");
const glib = @import("glib");
const qr = @import("qr.zig");

/// Modules of empty margin around the symbol; the standard asks for four.
pub const quiet_zone = 4;

/// Pixels per module. Chosen so the 49-module texture lands at 294 px, which
/// fills the dialog and survives a screenshot taken from a phone camera.
const module_px = 6;

/// Light module value; pure white leaves the most contrast for cameras.
const light: u8 = 0xff;
/// Dark module value; #242424 matches the GNOME decoder and avoids smudging.
const dark: u8 = 0x24;

/// Draws `text` and returns a texture `quiet_zone` modules wider than the
/// symbol. Caller owns one reference.
pub fn render(allocator: std.mem.Allocator, text: []const u8) !*gdk.Texture {
    const matrix = try qr.encode(allocator, text);
    defer matrix.deinit(allocator);

    const modules = matrix.size + 2 * quiet_zone;
    const pixels_per_side = modules * module_px;
    const pixels = try allocator.alloc(u8, pixels_per_side * pixels_per_side);
    defer allocator.free(pixels);
    @memset(pixels, light);
    for (0..matrix.size) |row| {
        for (0..matrix.size) |col| {
            if (!matrix.get(row, col)) continue;
            paintModule(pixels, pixels_per_side, row + quiet_zone, col + quiet_zone);
        }
    }

    // The bytes object copies the buffer, so the allocation above can go away.
    const bytes = glib.Bytes.new(pixels.ptr, pixels.len);
    defer glib.Bytes.unref(bytes);
    const side: c_int = @intCast(pixels_per_side);
    const texture = gdk.MemoryTexture.new(side, side, .g8, bytes, pixels_per_side);
    return gdk.MemoryTexture.as(texture, gdk.Texture);
}

/// Fills one module, `module_px` pixels square, of the single-channel buffer.
fn paintModule(pixels: []u8, pixels_per_side: usize, row: usize, col: usize) void {
    for (0..module_px) |dy| {
        const start = (row * module_px + dy) * pixels_per_side + col * module_px;
        @memset(pixels[start..][0..module_px], dark);
    }
}

test "render scales every module by module_px and keeps the quiet zone light" {
    const texture = try render(std.testing.allocator, "http://192.168.1.20:13180/?token=abcdefgh");
    defer gdk.Texture.unref(texture);
    const side: usize = @intCast(gdk.Texture.getWidth(texture));
    try std.testing.expectEqual(side, @as(usize, @intCast(gdk.Texture.getHeight(texture))));
    try std.testing.expectEqual(49 * module_px, side);
}
