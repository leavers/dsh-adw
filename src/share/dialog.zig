const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const coordinator = @import("../connect/coordinator.zig");
const i18n = @import("../i18n.zig");
const qrcode = @import("qrcode.zig");
const relay = @import("relay.zig");
const template = @import("../host/template.zig");

/// Dialog that turns the share relay on and shows its link and QR code.
/// code-health-duplication-start: mirrors the GObject subclass boilerplate
pub const ShareDialog = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Dialog`).
    pub const Parent = adw.Dialog;

    /// Alias for this subclass type.
    const Self = @This();

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// GObject class struct generated for `ShareDialog`.
    pub const Class = C.Class(classInit);
    // code-health-duplication-end

    /// Registers and returns the `dsh-adw-share-dialog` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-share-dialog", &init, &.{});

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Switch that starts and stops sharing.
        sharing: *adw.SwitchRow = undefined,
        /// Group holding the link and the QR code.
        details: *adw.PreferencesGroup = undefined,
        /// Chooser for the address the link names, hidden when there is one.
        network_row: *adw.ComboRow = undefined,
        /// Model behind `network_row`, rebuilt when the addresses change.
        networks: ?*gtk.StringList = null,
        /// Row showing the share link.
        url_row: *adw.ActionRow = undefined,
        /// Button that puts the link on the clipboard.
        copy_button: *gtk.Button = undefined,
        /// Picture painted with the QR code texture.
        qr_code: *gtk.Picture = undefined,
        /// Label reporting why sharing is unavailable.
        status: *gtk.Label = undefined,
        /// Registration for share-URL changes, absent when it failed.
        watcher: ?usize = null,
        /// Whether the switch is being updated from the relay instead of the user.
        syncing: bool = false,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Loads the template, binds child controls, and installs the callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/share-dialog.ui");
        inline for (.{ "sharing", "details", "network_row", "url_row", "copy_button", "qr_code", "status" }) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_toggled", &onToggled);
        class.bindTemplateCallback("on_network_changed", &onNetworkChanged);
        class.bindTemplateCallback("on_copy", &onCopy);
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Shows the relay state and files for redraws.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        const data = private(self);
        data.watcher = relay.subscribe(&onUrlChanged, self);
        self.sync();
    }

    /// Mirrors the relay state into the switch and the details group.
    fn sync(self: *Self) void {
        const data = private(self);
        data.syncing = true;
        adw.SwitchRow.setActive(data.sharing, @intFromBool(relay.isRunning()));
        data.syncing = false;
        self.refresh();
    }

    /// Redraws the link and the QR code from the relay.
    fn refresh(self: *Self) void {
        const data = private(self);
        const running = relay.isRunning();
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, data.details), @intFromBool(running));
        if (!running) {
            adw.ActionRow.setSubtitle(data.url_row, "");
            gtk.Picture.setPaintable(data.qr_code, null);
            return;
        }
        self.refreshNetworks();
        const shared = relay.shareUrl() orelse return;
        defer std.heap.page_allocator.free(shared);
        adw.ActionRow.setSubtitle(data.url_row, shared);
        const texture = qrcode.render(std.heap.page_allocator, shared) catch {
            self.showStatus(i18n._("Not enough memory."));
            return;
        };
        defer gdk.Texture.unref(texture);
        gtk.Picture.setPaintable(data.qr_code, gobject.ext.as(gdk.Paintable, texture));
        _ = glib.idleAddOnce(&fitHeight, self);
    }

    /// Refills the network chooser, which stays hidden on a machine with a
    /// single address. Selection is mirrored without starting a second switch.
    fn refreshNetworks(self: *Self) void {
        const data = private(self);
        const count = relay.hostCount();
        const row: *gtk.Widget = gobject.ext.as(gtk.Widget, data.network_row);
        gtk.Widget.setVisible(row, @intFromBool(count > 1));
        if (count <= 1) return;
        if (data.networks == null or gio.ListModel.getNItems(gobject.ext.as(gio.ListModel, data.networks.?)) != count) {
            self.fillNetworks(count);
        }
        if (adw.ComboRow.getSelected(data.network_row) != relay.selectedHost()) {
            data.syncing = true;
            adw.ComboRow.setSelected(data.network_row, @intCast(relay.selectedHost()));
            data.syncing = false;
        }
    }

    /// Replaces the chooser model with one labelled entry per address.
    fn fillNetworks(self: *Self, count: usize) void {
        const data = private(self);
        if (data.networks) |previous| gobject.Object.unref(@ptrCast(@alignCast(previous)));
        const networks = gtk.StringList.new(null);
        data.networks = networks;
        for (0..count) |index| {
            const host = relay.hostAt(index) orelse continue;
            defer std.heap.page_allocator.free(host);
            const label = std.fmt.allocPrintSentinel(std.heap.page_allocator, "{s}", .{host}, 0) catch return;
            defer std.heap.page_allocator.free(label);
            gtk.StringList.append(networks, label);
        }
        adw.ComboRow.setModel(data.network_row, gobject.ext.as(gio.ListModel, networks));
    }

    /// Points the link and the code at the address the user picked.
    fn onNetworkChanged(row: *adw.ComboRow, _: *gobject.ParamSpec, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const data = private(self);
        if (data.syncing) return;
        relay.selectHost(@intCast(adw.ComboRow.getSelected(row)));
        self.refresh();
    }

    /// Puts the share link on the clipboard.
    fn onCopy(_: *gtk.Button, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const shared = relay.shareUrl() orelse return;
        defer std.heap.page_allocator.free(shared);
        const widget: *gtk.Widget = gobject.ext.as(gtk.Widget, self);
        const clipboard = gdk.Display.getClipboard(gtk.Widget.getDisplay(widget));
        gdk.Clipboard.setText(clipboard, shared);
    }

    /// Grows the dialog to the content it just revealed, capped by the screen
    /// so the link row never needs scrolling on a short display. Measuring in an
    /// idle callback is what makes this work: a widget that was hidden until a
    /// moment ago still measures zero height inside `refresh`.
    fn fitHeight(context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const dialog: *adw.Dialog = gobject.ext.as(adw.Dialog, self);
        const child = adw.Dialog.getChild(dialog) orelse return;
        var minimum: c_int = 0;
        var natural: c_int = 0;
        gtk.Widget.measure(child, .vertical, -1, &minimum, &natural, null, null);
        adw.Dialog.setContentHeight(dialog, @min(natural, screenHeight(self, child)));
    }

    /// Returns the height of the monitor showing `self`, minus the margins the
    /// dialog keeps around itself.
    fn screenHeight(self: *Self, child: *gtk.Widget) c_int {
        const widget: *gtk.Widget = gobject.ext.as(gtk.Widget, self);
        const native = gtk.Widget.getNative(widget) orelse return 0;
        const surface = gtk.Native.getSurface(native) orelse return 0;
        const display = gtk.Widget.getDisplay(child);
        const monitor = gdk.Display.getMonitorAtSurface(display, surface) orelse return 0;
        var geometry: gdk.Rectangle = undefined;
        gdk.Monitor.getGeometry(monitor, &geometry);
        // Leave the screen margins `AdwDialog` would otherwise clip into.
        return geometry.f_height - 100;
    }

    /// Starts or stops sharing at the user's request. Bound to
    /// `notify::active`, so the second argument is the changed property.
    fn onToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const data = private(self);
        if (data.syncing) return;
        if (adw.SwitchRow.getActive(row) == 0) {
            relay.stop();
            self.showStatus(null);
            self.refresh();
            return;
        }
        self.showStatus(null);
        self.startRelay();
    }

    /// Resolves the forwarding target, then starts the relay.
    fn startRelay(self: *Self) void {
        const local = coordinator.localServer() orelse {
            self.reportFailure(error.NoLocalServer);
            return;
        };
        const minted = coordinator.mintLoopback() orelse {
            self.reportFailure(error.NoCredentials);
            return;
        };
        defer minted.deinit(std.heap.page_allocator);
        const pair = std.fmt.allocPrintSentinel(
            std.heap.page_allocator,
            "{s}={s}",
            .{ minted.name, minted.value },
            0,
        ) catch {
            self.reportFailure(error.OutOfMemory);
            return;
        };
        defer std.heap.page_allocator.free(pair);
        relay.start(.{ .port = local, .cookie_pair = pair }) catch |failure| {
            self.reportFailure(failure);
            return;
        };
        self.refresh();
    }

    /// Reverts the switch and explains why sharing did not start.
    fn reportFailure(self: *Self, failure: anyerror) void {
        self.showStatus(failureText(failure));
        self.sync();
    }

    /// Redraws after the relay rotated the token.
    fn onUrlChanged(context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.refresh();
    }

    /// Shows or hides the inline failure message.
    fn showStatus(self: *Self, text: ?[:0]const u8) void {
        const status = private(self).status;
        gtk.Label.setText(status, text orelse "");
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, status), @intFromBool(text != null));
    }

    /// Describes a failure for the inline message.
    fn failureText(failure: anyerror) [:0]const u8 {
        return switch (failure) {
            error.NoCredentials => i18n._("The credentials of the local dsh web could not be read."),
            error.NoFreePort => i18n._("There is no free port between 13180 and 13279."),
            error.NoLocalServer => i18n._("Only a local dsh web can be shared."),
            error.NoNetwork => i18n._("This computer is not connected to a network."),
            error.StartFailed => i18n._("Sharing could not be started."),
            else => i18n._("Not enough memory."),
        };
    }

    /// Drops the relay registration and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        const data = private(self);
        if (C.beginDispose(self)) {
            if (data.watcher) |watcher| relay.unsubscribe(watcher);
            data.watcher = null;
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
