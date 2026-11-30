//! Lists the IPv4 addresses a phone can use to reach this machine. The kernel
//! keeps the addresses it owns in `/proc/net/fib_trie`, so nothing is probed:
//! asking the default route would answer with a VPN's or a proxy's own address.
const std = @import("std");
const glib = @import("glib");

/// Most addresses one share offers; a laptop with Docker, a VPN and a phone
/// tether stays well below this.
pub const max_hosts = 8;

/// Addresses worth sharing, best first.
pub const List = struct {
    /// Owned dotted quads, best first.
    hosts: [max_hosts][:0]u8 = undefined,
    /// Address each entry was formatted from, in memory order.
    raw: [max_hosts]u32 = undefined,
    /// Number of filled entries.
    len: usize = 0,

    /// Frees every address.
    pub fn deinit(self: *List, allocator: std.mem.Allocator) void {
        for (self.hosts[0..self.len]) |host| allocator.free(host);
        self.len = 0;
    }

    /// Returns the position of `candidate`, or null when it is not offered.
    pub fn indexOf(self: *const List, candidate: []const u8) ?usize {
        for (self.hosts[0..self.len], 0..) |host, index| {
            if (std.mem.eql(u8, host, candidate)) return index;
        }
        return null;
    }

    /// Returns whether `candidate` is offered, matched by text.
    pub fn holds(self: *const List, candidate: []const u8) bool {
        return self.indexOf(candidate) != null;
    }
};

/// Collects this machine's shareable addresses, best first.
pub fn collect(allocator: std.mem.Allocator) List {
    var list = List{};
    // The E2E sandbox runs without a network of its own, so a share scenario
    // states the addresses it expects to see instead of reading the kernel.
    if (glib.getenv("DSH_TEST_LAN_HOST")) |value| {
        var parts = std.mem.splitScalar(u8, std.mem.span(value), ',');
        while (parts.next()) |part| {
            if (list.len == max_hosts) break;
            const host = std.fmt.allocPrintSentinel(allocator, "{s}", .{part}, 0) catch return list;
            list.hosts[list.len] = host;
            list.raw[list.len] = 0;
            list.len += 1;
        }
        return list;
    }
    var contents: [*]u8 = undefined;
    var length: usize = 0;
    if (glib.fileGetContents("/proc/net/fib_trie", &contents, &length, null) == 0) return list;
    defer glib.free(contents);
    parse(allocator, contents[0..length], &list);
    return list;
}

/// Reads the `Local:` section, where the kernel lists one row per address it
/// owns as `<address>` followed by `/32 host LOCAL`.
fn parse(allocator: std.mem.Allocator, text: []const u8, list: *List) void {
    var in_local = false;
    var pending: ?u32 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "Local:")) {
            in_local = true;
            continue;
        }
        if (!in_local) continue;
        if (parseIpv4(line)) |address| {
            pending = address;
            continue;
        }
        if (std.mem.eql(u8, line, "/32 host LOCAL")) {
            if (pending) |address| insert(allocator, list, address);
            pending = null;
            continue;
        }
        pending = null;
    }
}

/// Parses the dotted quad of a `|-- 192.168.1.88` line.
fn parseIpv4(line: []const u8) ?u32 {
    const start = std.mem.indexOfAny(u8, line, "0123456789") orelse return null;
    const rest = line[start..];
    const width = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    var octets: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, rest[0..width], '.');
    for (&octets) |*octet| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        octet.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return @bitCast(octets);
}

/// Adds `address` in ranked position, skipping duplicates and unusable ranges.
fn insert(allocator: std.mem.Allocator, list: *List, address: u32) void {
    const rank = rankOf(address) orelse return;
    for (list.raw[0..list.len]) |seen| {
        if (seen == address) return;
    }
    if (list.len == max_hosts) return;
    const host = format(allocator, address) catch return;
    var index = list.len;
    while (index > 0 and rankOf(list.raw[index - 1]).? > rank) : (index -= 1) {
        list.raw[index] = list.raw[index - 1];
        list.hosts[index] = list.hosts[index - 1];
    }
    list.raw[index] = address;
    list.hosts[index] = host;
    list.len += 1;
}

/// Ranks an address for sharing, or returns null when no phone can use it.
/// Private ranges come first, tunnels such as Tailscale and CGNAT second, and
/// anything else last.
fn rankOf(address: u32) ?u8 {
    const octets: [4]u8 = @bitCast(address);
    const a = octets[0];
    const b = octets[1];
    if (a == 0 or a == 127 or a >= 224) return null;
    if (a == 169 and b == 254) return null;
    // RFC 2544 benchmarking range, which Clash and mihomo hand to their tun.
    if (a == 198 and (b == 18 or b == 19)) return null;
    if (a == 10) return 0;
    if (a == 172 and b >= 16 and b <= 31) return 0;
    if (a == 192 and b == 168) return 0;
    if (a == 100 and b >= 64 and b <= 127) return 2;
    return 1;
}

/// Formats an `sockaddr.in.addr` value as a dotted quad.
pub fn format(allocator: std.mem.Allocator, address: u32) ![:0]u8 {
    const octets: [4]u8 = @bitCast(address);
    return std.fmt.allocPrintSentinel(allocator, "{d}.{d}.{d}.{d}", .{ octets[0], octets[1], octets[2], octets[3] }, 0);
}

test "format reads octets in memory order" {
    const host = try format(std.testing.allocator, @bitCast([4]u8{ 192, 168, 1, 20 }));
    defer std.testing.allocator.free(host);
    try std.testing.expectEqualStrings("192.168.1.20", host);
}

test "parse offers private ranges first and drops the proxy's tun" {
    // Trimmed from a real /proc/net/fib_trie of a laptop running Clash.
    const trie =
        \\Main:
        \\  +-- 0.0.0.0/0 2 0 2
        \\     +-- 192.168.1.0
        \\        /24 link UNICAST
        \\Local:
        \\  +-- 0.0.0.0/0 3 1 6
        \\     +-- 96.0.0.0/3 2 0 2
        \\        |-- 100.65.133.104
        \\           /32 host LOCAL
        \\        +-- 127.0.0.0/8 2 0 2
        \\           |-- 127.0.0.1
        \\              /32 host LOCAL
        \\           |-- 127.255.255.255
        \\              /32 link BROADCAST
        \\     +-- 192.0.0.0/5 2 0 2
        \\        +-- 192.168.1.0/24 2 0 2
        \\           |-- 192.168.1.88
        \\              /32 host LOCAL
        \\           |-- 192.168.1.255
        \\              /32 link BROADCAST
        \\        +-- 198.18.0.0/30 2 0 2
        \\           |-- 198.18.0.1
        \\              /32 host LOCAL
    ;
    var list = List{};
    defer list.deinit(std.testing.allocator);
    parse(std.testing.allocator, trie, &list);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings("192.168.1.88", list.hosts[0]);
    try std.testing.expectEqualStrings("100.65.133.104", list.hosts[1]);
    try std.testing.expect(!list.holds("198.18.0.1"));
    try std.testing.expect(!list.holds("127.0.0.1"));
}

test "rankOf rejects what a phone cannot reach" {
    try std.testing.expect(rankOf(@bitCast([4]u8{ 10, 1, 2, 3 })).? == 0);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 172, 16, 0, 1 })).? == 0);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 192, 168, 1, 88 })).? == 0);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 100, 100, 100, 100 })).? == 2);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 8, 8, 8, 8 })).? == 1);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 198, 18, 0, 1 })) == null);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 169, 254, 1, 1 })) == null);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 127, 0, 0, 1 })) == null);
    try std.testing.expect(rankOf(@bitCast([4]u8{ 224, 0, 0, 1 })) == null);
}
