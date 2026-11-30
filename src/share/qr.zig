const std = @import("std");

/// Block layout for the one QR symbol this encoder emits.
const Version = struct {
    /// Symbol version, which fixes the module count.
    version: u8,
    /// Total codewords across data and error-correction blocks.
    total: u16,
    /// Error-correction codewords appended to every block.
    ec_per_block: u8,
    /// Data codewords in each block, in transmission order.
    blocks: []const u16,
};

/// Fixed symbol: version 6, error-correction level Q, byte mode only.
///
/// Version 6 is 41x41 modules and carries 76 data codewords as four identical
/// blocks of 19 data + 24 error-correction codewords. Equal block sizes keep
/// interleaving trivial, and staying below version 7 avoids the version
/// information blocks. Level Q corrects about 25% of damaged codewords.
const symbol = Version{
    .version = 6,
    .total = 172,
    .ec_per_block = 24,
    .blocks = &.{ 19, 19, 19, 19 },
};

/// Encoded QR symbol; `dark` holds one flag per module in row-major order.
pub const Matrix = struct {
    /// Modules per side.
    size: usize,
    /// One flag per module, row-major.
    dark: []bool,
    /// Mask that was applied; format information repeats it.
    mask: u3 = 0,

    /// Frees the module buffer.
    pub fn deinit(self: Matrix, allocator: std.mem.Allocator) void {
        allocator.free(self.dark);
    }

    /// Returns whether the module at `row`, `col` is dark.
    pub fn get(self: Matrix, row: usize, col: usize) bool {
        return self.dark[row * self.size + col];
    }
};

/// Encodes `content` as a byte-mode QR symbol at error-correction level Q.
pub fn encode(allocator: std.mem.Allocator, content: []const u8) !Matrix {
    const data_codewords = symbol.total - symbol.ec_per_block * @as(u16, @intCast(symbol.blocks.len));
    // Byte mode: four mode bits, then an eight-bit length for versions below 10.
    if (4 + 8 + 8 * content.len > data_codewords * 8) return error.ContentTooLong;

    const data = try allocator.alloc(u8, data_codewords);
    defer allocator.free(data);
    writeData(data, content);

    const codewords = try interleave(allocator, symbol, data);
    defer allocator.free(codewords);

    const size = 17 + 4 * @as(usize, symbol.version);
    const dark = try allocator.alloc(bool, size * size);
    errdefer allocator.free(dark);
    const reserved = try allocator.alloc(bool, size * size);
    defer allocator.free(reserved);
    @memset(dark, false);
    @memset(reserved, false);

    drawFunctionPatterns(dark, reserved, size);
    placeCodewords(dark, reserved, size, codewords);

    // A single fixed mask keeps the encoder small; mask 0 is valid for any symbol.
    applyMask(dark, reserved, size, 0);
    writeFormatBits(dark, size, 0);
    return .{ .size = size, .dark = dark, .mask = 0 };
}

/// Writes the byte-mode segment and pads it to the block length.
fn writeData(data: []u8, content: []const u8) void {
    @memset(data, 0);
    var writer = BitWriter{ .bytes = data };
    writer.write(0b0100, 4) catch unreachable;
    writer.write(@intCast(content.len), 8) catch unreachable;
    for (content) |byte| writer.write(byte, 8) catch unreachable;
    while (writer.count % 8 != 0) writer.write(0, 1) catch unreachable;
    var offset = (writer.count + 7) / 8;
    var toggle = false;
    while (offset < data.len) : (offset += 1) {
        data[offset] = if (toggle) 0x11 else 0xEC;
        toggle = !toggle;
    }
}

/// Appends bits most-significant first to a byte buffer.
const BitWriter = struct {
    /// Destination byte buffer.
    bytes: []u8,
    /// Bits written so far.
    count: usize = 0,

    /// Appends the low `width` bits of `value`, most significant first.
    fn write(self: *BitWriter, value: u32, width: u5) !void {
        var index: u5 = 0;
        while (index < width) : (index += 1) {
            if (self.count >= self.bytes.len * 8) return error.Overflow;
            const digit = (value >> @intCast(width - 1 - index)) & 1;
            const shift: u3 = @intCast(7 - self.count % 8);
            self.bytes[self.count / 8] |= @as(u8, @intCast(digit)) << shift;
            self.count += 1;
        }
    }
};

/// Splits `data` into the version's blocks, appends EC codewords, and
/// interleaves both halves into one codeword stream.
fn interleave(allocator: std.mem.Allocator, spec: Version, data: []const u8) ![]u8 {
    const generator = rsGenerator(spec.ec_per_block);
    const ec_blocks = try allocator.alloc([]u8, spec.blocks.len);
    defer {
        for (ec_blocks) |block| allocator.free(block);
        allocator.free(ec_blocks);
    }
    var offset: usize = 0;
    var widest: usize = 0;
    for (spec.blocks, 0..) |length, index| {
        ec_blocks[index] = try allocator.alloc(u8, spec.ec_per_block);
        rsRemainder(data[offset..][0..length], generator, ec_blocks[index]);
        offset += length;
        widest = @max(widest, length);
    }
    const out = try allocator.alloc(u8, spec.total);
    var at: usize = 0;
    for (0..widest) |column| {
        var start: usize = 0;
        for (spec.blocks) |length| {
            if (column < length) {
                out[at] = data[start + column];
                at += 1;
            }
            start += length;
        }
    }
    for (0..spec.ec_per_block) |ec_index| {
        for (ec_blocks) |block| {
            out[at] = block[ec_index];
            at += 1;
        }
    }
    return out;
}

/// Generator polynomial for `degree` EC codewords, highest power first.
fn rsGenerator(degree: u8) [31]u8 {
    var result: [31]u8 = @splat(0);
    result[0] = 1;
    var length: usize = 1;
    var root: u8 = 1;
    for (0..degree) |_| {
        var index = length;
        while (index > 0) : (index -= 1) {
            result[index] = result[index - 1] ^ gfMul(result[index], root);
        }
        result[0] = gfMul(result[0], root);
        length += 1;
        root = gfMul(root, 2);
    }
    return result;
}

/// Multiplies in GF(256) with the QR field polynomial.
fn gfMul(a: u8, b: u8) u8 {
    var left: u16 = a;
    var right: u16 = b;
    var product: u16 = 0;
    while (right != 0) {
        if (right & 1 != 0) product ^= left;
        left <<= 1;
        if (left & 0x100 != 0) left ^= 0x11D;
        right >>= 1;
    }
    return @intCast(product);
}

/// Fills `out` with the Reed-Solomon remainder of one block.
fn rsRemainder(data: []const u8, generator: [31]u8, out: []u8) void {
    @memset(out, 0);
    for (data) |byte| {
        const factor = byte ^ out[0];
        std.mem.copyForwards(u8, out, out[1..]);
        out[out.len - 1] = 0;
        for (0..out.len) |index| out[index] ^= gfMul(generator[out.len - 1 - index], factor);
    }
}

/// Draws finders, timing, alignment, and the reserved format areas.
fn drawFunctionPatterns(dark: []bool, reserved: []bool, size: usize) void {
    drawFinders(dark, reserved, size);
    for (8..size - 8) |index| {
        mark(dark, reserved, size, 6, index, index % 2 == 0);
        mark(dark, reserved, size, index, 6, index % 2 == 0);
    }
    for (alignmentCenters()) |row| {
        for (alignmentCenters()) |col| {
            if (!isFinderArea(row, col, size)) drawAlignment(dark, reserved, size, row, col);
        }
    }
    reserveFormatAreas(reserved, size);
    mark(dark, reserved, size, size - 8, 8, true);
}

/// Draws the three corner finder patterns.
fn drawFinders(dark: []bool, reserved: []bool, size: usize) void {
    drawFinder(dark, reserved, size, 0, 0);
    drawFinder(dark, reserved, size, 0, size - 7);
    drawFinder(dark, reserved, size, size - 7, 0);
}

/// Draws one 5x5 alignment pattern centred on `row`, `col`.
fn drawAlignment(dark: []bool, reserved: []bool, size: usize, row: usize, col: usize) void {
    for (0..5) |dy| {
        for (0..5) |dx| {
            const on_ring = dy == 0 or dy == 4 or dx == 0 or dx == 4;
            mark(dark, reserved, size, row - 2 + dy, col - 2 + dx, on_ring or (dy == 2 and dx == 2));
        }
    }
}

/// Reserves both copies of the format information, leaving the timing row alone.
fn reserveFormatAreas(reserved: []bool, size: usize) void {
    for (0..9) |index| {
        if (index == 6) continue;
        reserve(reserved, size, 8, index);
        reserve(reserved, size, index, 8);
    }
    for (0..8) |index| {
        reserve(reserved, size, 8, size - 1 - index);
        reserve(reserved, size, size - 1 - index, 8);
    }
}

/// Draws one 7x7 finder pattern plus its white separator.
fn drawFinder(dark: []bool, reserved: []bool, size: usize, row_base: usize, col_base: usize) void {
    // The 7x7 finder plus its one-module white separator.
    var dy: isize = -1;
    while (dy <= 7) : (dy += 1) {
        var dx: isize = -1;
        while (dx <= 7) : (dx += 1) {
            const row = @as(isize, @intCast(row_base)) + dy;
            const col = @as(isize, @intCast(col_base)) + dx;
            if (row < 0 or col < 0 or row >= size or col >= size) continue;
            const inside = dy >= 0 and dy <= 6 and dx >= 0 and dx <= 6;
            const on_ring = dy == 0 or dy == 6 or dx == 0 or dx == 6;
            const core = dy >= 2 and dy <= 4 and dx >= 2 and dx <= 4;
            mark(dark, reserved, size, @intCast(row), @intCast(col), inside and (on_ring or core));
        }
    }
}

/// Returns whether an alignment pattern would overlap a finder corner.
fn isFinderArea(row: usize, col: usize, size: usize) bool {
    return (row <= 8 and col <= 8) or (row <= 8 and col + 8 >= size) or (row + 8 >= size and col <= 8);
}

/// Alignment pattern centres for this version.
fn alignmentCenters() []const usize {
    // Version 6 places one alignment pattern outside the finder corners.
    return &.{ 6, 34 };
}

/// Sets a module and marks it as a fixed pattern.
fn mark(dark: []bool, reserved: []bool, size: usize, row: usize, col: usize, value: bool) void {
    dark[row * size + col] = value;
    reserved[row * size + col] = true;
}

/// Marks a module as belonging to a fixed pattern without setting it.
fn reserve(reserved: []bool, size: usize, row: usize, col: usize) void {
    reserved[row * size + col] = true;
}

/// Lays codeword bits out in the two-column upward/downward snake.
fn placeCodewords(dark: []bool, reserved: []bool, size: usize, codewords: []const u8) void {
    var bit_index: usize = 0;
    var right: isize = @as(isize, @intCast(size)) - 1;
    while (right >= 1) : (right -= 2) {
        // The vertical timing column is skipped, shifting the pair left.
        if (right == 6) right = 5;
        placeColumn(dark, reserved, size, right, ((right + 1) & 2) == 0, codewords, &bit_index);
    }
}

/// Places one two-module-wide column pair, scanning up or down.
fn placeColumn(
    dark: []bool,
    reserved: []const bool,
    size: usize,
    right: isize,
    upward: bool,
    codewords: []const u8,
    bit_index: *usize,
) void {
    for (0..size) |vertical| {
        const row = if (upward) size - 1 - vertical else vertical;
        for (0..2) |offset| {
            const col: usize = @intCast(right - @as(isize, @intCast(offset)));
            if (reserved[row * size + col]) continue;
            dark[row * size + col] = nextBit(codewords, bit_index);
        }
    }
}

/// Consumes one codeword bit, padding the tail with light modules.
fn nextBit(codewords: []const u8, bit_index: *usize) bool {
    if (bit_index.* >= codewords.len * 8) return false;
    const byte = codewords[bit_index.* / 8];
    const shift: u3 = @intCast(7 - bit_index.* % 8);
    bit_index.* += 1;
    return (byte >> shift) & 1 == 1;
}

/// XORs the data modules with one of the standard masks.
fn applyMask(dark: []bool, reserved: []const bool, size: usize, mask: u3) void {
    for (0..size) |row| {
        for (0..size) |col| {
            if (reserved[row * size + col]) continue;
            const product = row * col;
            const invert = switch (mask) {
                0 => (row + col) % 2 == 0,
                1 => row % 2 == 0,
                2 => col % 3 == 0,
                3 => (row + col) % 3 == 0,
                4 => (row / 2 + col / 3) % 2 == 0,
                5 => product % 2 + product % 3 == 0,
                6 => (product % 2 + product % 3) % 2 == 0,
                7 => ((row + col) % 2 + product % 3) % 2 == 0,
            };
            if (invert) dark[row * size + col] = !dark[row * size + col];
        }
    }
}

/// Writes both copies of the format information for `mask`.
fn writeFormatBits(dark: []bool, size: usize, mask: u3) void {
    const data: u10 = (@as(u10, 0b11) << 3) | mask;
    const bits = withErrorCorrectionBits(data);
    // Copy 1 hugs the top-left finder: bits 0-5 down column 8, then across row 8.
    for (0..6) |index| setModule(dark, size, index, 8, bit(bits, index));
    setModule(dark, size, 7, 8, bit(bits, 6));
    setModule(dark, size, 8, 8, bit(bits, 7));
    setModule(dark, size, 8, 7, bit(bits, 8));
    for (9..15) |index| setModule(dark, size, 8, 14 - index, bit(bits, index));
    // Copy 2 splits between the top-right and bottom-left finders.
    for (0..8) |index| setModule(dark, size, 8, size - 1 - index, bit(bits, index));
    for (8..15) |index| setModule(dark, size, size - 15 + index, 8, bit(bits, index));
}

/// Appends the BCH error-correction bits and applies the format mask.
fn withErrorCorrectionBits(data: u10) u15 {
    var remainder: u15 = @as(u15, data) << 10;
    var shift: u4 = 14;
    while (shift >= 10) : (shift -= 1) {
        if ((remainder >> @intCast(shift)) & 1 == 1) {
            remainder ^= @as(u15, 0x537) << @intCast(shift - 10);
        }
    }
    return ((@as(u15, data) << 10) | remainder) ^ 0x5412;
}

/// Returns one bit of a 15-bit format word.
fn bit(value: u15, index: usize) bool {
    return (value >> @intCast(index)) & 1 == 1;
}

/// Sets one module without touching the reserved map.
fn setModule(dark: []bool, size: usize, row: usize, col: usize, value: bool) void {
    dark[row * size + col] = value;
}

test "encode fits the largest payload and rejects one byte more" {
    const longest: [74]u8 = @splat('x');
    const longer: [75]u8 = @splat('x');
    const matrix = try encode(std.testing.allocator, &longest);
    matrix.deinit(std.testing.allocator);
    try std.testing.expectError(error.ContentTooLong, encode(std.testing.allocator, &longer));
}

test "encode draws finders, timing, and the dark module" {
    const matrix = try encode(std.testing.allocator, "http://0.0.0.0:13180/?token=0123456789ab");
    defer matrix.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 41), matrix.size);
    for ([_][2]usize{ .{ 0, 0 }, .{ 6, 6 }, .{ 0, 40 }, .{ 6, 34 }, .{ 40, 0 }, .{ 34, 6 } }) |corner| {
        try std.testing.expect(matrix.get(corner[0], corner[1]));
    }
    // One-module white separators between each finder and the data area.
    for ([_][2]usize{ .{ 7, 7 }, .{ 7, 33 }, .{ 33, 7 } }) |separator| {
        try std.testing.expect(!matrix.get(separator[0], separator[1]));
    }
    // Every finder keeps a 3x3 dark core five modules in from its ring.
    for ([_][2]usize{ .{ 2, 2 }, .{ 2, 38 }, .{ 38, 2 } }) |core| {
        try std.testing.expect(matrix.get(core[0], core[1]));
    }
    // The dark module above the bottom-left finder is always set.
    try std.testing.expect(matrix.get(matrix.size - 8, 8));
    // Level Q with mask 0 formats to 0x355f; check both copies bit by bit.
    const expected: u15 = 0x355f;
    for (0..6) |index| try std.testing.expectEqual(bit(expected, index), matrix.get(index, 8));
    try std.testing.expectEqual(bit(expected, 6), matrix.get(7, 8));
    try std.testing.expectEqual(bit(expected, 7), matrix.get(8, 8));
    try std.testing.expectEqual(bit(expected, 8), matrix.get(8, 7));
    for (9..15) |index| try std.testing.expectEqual(bit(expected, index), matrix.get(8, 14 - index));
    for (0..8) |index| try std.testing.expectEqual(bit(expected, index), matrix.get(8, matrix.size - 1 - index));
    for (8..15) |index| try std.testing.expectEqual(bit(expected, index), matrix.get(matrix.size - 15 + index, 8));
    for (9..matrix.size - 9) |index| {
        try std.testing.expectEqual(index % 2 == 0, matrix.get(6, index));
        try std.testing.expectEqual(index % 2 == 0, matrix.get(index, 6));
    }
}

test "withErrorCorrectionBits matches the level Q, mask 0 format word" {
    try std.testing.expectEqual(@as(u15, 0x355f), withErrorCorrectionBits(0b11000));
}

test "encode is deterministic for the same payload" {
    const url = "http://192.168.1.20:13180/?token=abcdefgh";
    const first = try encode(std.testing.allocator, url);
    defer first.deinit(std.testing.allocator);
    const second = try encode(std.testing.allocator, url);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(bool, first.dark, second.dark);
}
