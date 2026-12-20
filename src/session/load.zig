const std = @import("std");
const glib = @import("glib");
const coordinator = @import("../connect/coordinator.zig");
const allocator = std.heap.page_allocator;
const Listener = @import("../connect/user_dsh.zig").Listener;
var last_binding: u64 = 0;

/// The process-wide restore stack also carries the service binding of closed tabs.
var closed: std.ArrayList(*glib.Variant) = .empty;

/// Keep a bounded history shared by every window.
pub fn remember(payload: *glib.Variant) void {
    closed.append(allocator, payload.ref()) catch return payload.unref();
    if (closed.items.len > 32) closed.orderedRemove(0).unref();
}

/// Whether any window can offer Restore Tab.
pub fn canRestore() bool {
    return closed.items.len != 0;
}

/// Transfer the newest snapshot to the requesting window.
pub fn restore() ?*glib.Variant {
    return closed.pop();
}

/// Last successful handshake delivered on the main loop.
pub fn bindingLimit() u64 {
    return last_binding;
}

/// Reserves a new monotonic handshake identity after a silent rebind.
pub fn nextBinding() u64 {
    last_binding += 1;
    return last_binding;
}

/// A tab closed before the service changed must also require a fresh handshake.
pub fn revoke(source: ?coordinator.Source, uri: []const u8, generation: ?u64, limit: u64) void {
    for (closed.items) |*saved| {
        var load = Load.unpack(saved.*);
        if (load.revoked != 0 or (source != null and load.source != @backingInt(source.?))) continue;
        if (load.binding > limit or (generation != null and load.generation != generation.?)) continue;
        if (!std.mem.eql(u8, std.mem.span(load.clean), uri)) continue;
        load.revoked = 1;
        load.scope = "";
        const old = saved.*;
        saved.* = load.pack().refSink();
        old.unref();
    }
}

/// Wire format shared by InitPage.linked, view.load and restorable tab snapshots.
pub const Load = struct {
    /// Document to navigate to.
    uri: [*:0]const u8,
    /// Optional one-use Set-Cookie header, never saved in a snapshot.
    set_cookie: [*:0]const u8 = "",
    /// Backing value of coordinator.Source.
    source: c_uint = 0,
    /// Owned service generation or verified external binding.
    generation: u64 = 0,
    /// Handshake identity preserved by tab duplication, moves and restoration.
    binding: u64 = 0,
    /// Original kernel socket for an observable external service.
    listener: Listener = .{},
    /// A snapshot cannot reinstate revoked authority.
    revoked: c_int = 0,
    /// Token-free service URI, empty for an ordinary web page.
    clean: [*:0]const u8 = "",
    /// Optional permission scope encoded as origin, key and label.
    scope: [*:0]const u8 = "",

    /// Action and signal tuple type.
    pub const format = "(ssuttssuutb)";

    /// Returns a floating tuple for a signal or widget action.
    pub fn pack(self: Load) *glib.Variant {
        return glib.Variant.new(format, self.uri, self.set_cookie, self.source, self.generation, self.binding, self.clean, self.scope, self.listener.pid, self.listener.fd, self.listener.inode, self.revoked);
    }

    /// Borrows all strings from the action parameter.
    pub fn unpack(value: *glib.Variant) Load {
        var load: Load = undefined;
        value.get("(&s&sutt&s&suutb)", &load.uri, &load.set_cookie, &load.source, &load.generation, &load.binding, &load.clean, &load.scope, &load.listener.pid, &load.listener.fd, &load.listener.inode, &load.revoked);
        return load;
    }

    /// Converts a resolved Link into the single-use payload for view.load.
    pub fn fromLink(link: coordinator.Link) !*glib.Variant {
        const minted = if (link.cookie) |value| try std.fmt.allocPrintSentinel(allocator, "{s}={s}; Path=/; Max-Age={d}", .{
            value.name, value.value, @divTrunc(value.expires_at_ms - @divTrunc(glib.getRealTime(), 1000), 1000),
        }, 0) else null;
        defer if (minted) |header| allocator.free(header);
        const scope = if (link.scope) |value| try std.fmt.allocPrintSentinel(allocator, "{s}\n{s}\n{s}", .{ value.origin, value.key, value.label }, 0) else null;
        defer if (scope) |text| allocator.free(text);
        const external = link.source == .manual or link.source == .attached or link.listener.inode != 0;
        last_binding += 1;
        return (Load{
            .uri = link.navigation().ptr,
            .listener = link.listener,
            .set_cookie = link.set_cookie orelse minted orelse "",
            .source = @backingInt(link.source),
            .generation = if (external) last_binding else link.generation,
            .binding = last_binding,
            .clean = link.clean.?.ptr,
            .scope = scope orelse "",
        }).pack();
    }
};
