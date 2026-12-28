const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const coordinator = @import("../../../session/coordinator.zig");
const watch = @import("../../../session/watch.zig");
const i18n = @import("../../../shared/i18n.zig");
const qrcode = @import("../../../share/qrcode.zig");
const relay = @import("../../../share/relay.zig");
const template = @import("../../../host/template.zig");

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
        /// Row showing the share link.
        url_row: *adw.ActionRow = undefined,
        /// Picture painted with the QR code texture.
        qr_code: *gtk.Picture = undefined,
        /// Label reporting why sharing is unavailable.
        status: *gtk.Label = undefined,
        /// Origin whose relay this dialog controls, captured when opened.
        origin: ?[:0]u8 = null,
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
        inline for (.{ "sharing", "details", "network_row", "url_row", "qr_code", "status" }) |name| {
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
        data.origin = watch.activeOrigin();
        data.watcher = relay.subscribe(&onUrlChanged, self);
        self.sync();
        if (data.origin == null) self.showStatus(failureText(error.NoLocalServer));
    }

    /// Returns whether this dialog's origin is currently shared.
    fn running(data: *Private) bool {
        const origin = data.origin orelse return false;
        return relay.isRunning(origin);
    }

    /// Mirrors the relay state into the switch and the details group.
    fn sync(self: *Self) void {
        const data = private(self);
        const on = running(data);
        data.syncing = true;
        adw.SwitchRow.setActive(data.sharing, @intFromBool(on));
        data.syncing = false;
        self.refresh();
    }

    /// Redraws the link and the QR code from the relay.
    fn refresh(self: *Self) void {
        const data = private(self);
        const on = running(data);
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, data.details), @intFromBool(on));
        if (!on) {
            adw.ActionRow.setSubtitle(data.url_row, "");
            gtk.Picture.setPaintable(data.qr_code, null);
            return;
        }
        const origin = data.origin.?;
        self.refreshNetworks(origin);
        const shared = relay.shareUrl(origin) orelse return;
        defer std.heap.page_allocator.free(shared);
        adw.ActionRow.setSubtitle(data.url_row, shared);
        const texture = qrcode.render(std.heap.page_allocator, shared) catch {
            self.showStatus(i18n._("Not enough memory."));
            return;
        };
        defer gdk.Texture.unref(texture);
        gtk.Picture.setPaintable(data.qr_code, gobject.ext.as(gdk.Paintable, texture));
        // Pin the code at its rendered size: without a request the picture would
        // shrink whenever the dialog is shorter than the content, and a scanned
        // code must keep every module.
        const side = gdk.Paintable.getIntrinsicWidth(gobject.ext.as(gdk.Paintable, texture));
        gtk.Widget.setSizeRequest(gobject.ext.as(gtk.Widget, data.qr_code), side, side);
        _ = C.as(self, gobject.Object).ref();
        _ = glib.idleAddOnce(&fitHeight, self);
    }

    /// Refills the network chooser, which stays hidden on a machine with a
    /// single address. Selection is mirrored without starting a second switch.
    fn refreshNetworks(self: *Self, origin: [:0]const u8) void {
        const data = private(self);
        const count = relay.hostCount(origin);
        const row: *gtk.Widget = gobject.ext.as(gtk.Widget, data.network_row);
        gtk.Widget.setVisible(row, @intFromBool(count > 1));
        if (count <= 1) return;
        const model = adw.ComboRow.getModel(data.network_row);
        if (model == null or gio.ListModel.getNItems(model.?) != count) {
            self.fillNetworks(origin, count);
        }
        if (adw.ComboRow.getSelected(data.network_row) != relay.selectedHost(origin)) {
            data.syncing = true;
            adw.ComboRow.setSelected(data.network_row, @intCast(relay.selectedHost(origin)));
            data.syncing = false;
        }
    }

    /// Replaces the chooser model with one labelled entry per address.
    fn fillNetworks(self: *Self, origin: [:0]const u8, count: usize) void {
        const data = private(self);
        const networks = gtk.StringList.new(null);
        defer gobject.Object.unref(@ptrCast(@alignCast(networks)));
        for (0..count) |index| {
            const host = relay.hostAt(origin, index) orelse continue;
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
        const origin = data.origin orelse return;
        relay.selectHost(origin, @intCast(adw.ComboRow.getSelected(row)));
        self.refresh();
    }

    /// Puts the share link on the clipboard.
    fn onCopy(_: *gtk.Button, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const origin = private(self).origin orelse return;
        const shared = relay.shareUrl(origin) orelse return;
        defer std.heap.page_allocator.free(shared);
        const widget: *gtk.Widget = gobject.ext.as(gtk.Widget, self);
        const clipboard = gdk.Display.getClipboard(gtk.Widget.getDisplay(widget));
        gdk.Clipboard.setText(clipboard, shared);
    }

    /// Remeasures the dialog after the link and the code appear. `AdwDialog` only
    /// measures its child when it is presented, so the group that appears after
    /// sharing starts needs this second measure. Ask for the natural height with
    /// -1 instead of measuring here: the page requests width-for-height, so only
    /// `AdwDialog` measures it at the width it ends up with, and a height taken at
    /// width -1 is short enough to leave a scrollbar over fitting content.
    fn fitHeight(context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        defer C.as(self, gobject.Object).unref();
        if (!private(self).disposed) adw.Dialog.setContentHeight(gobject.ext.as(adw.Dialog, self), -1);
    }

    /// Starts or stops sharing at the user's request. Bound to
    /// `notify::active`, so the second argument is the changed property.
    fn onToggled(row: *adw.SwitchRow, _: *gobject.ParamSpec, context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        const data = private(self);
        if (data.syncing) return;
        if (adw.SwitchRow.getActive(row) == 0) {
            // A deferred reset after a failed start must retain the error label.
            const origin = data.origin orelse return;
            if (!relay.isRunning(origin)) return;
            watch.stopShareFor(origin);
            self.showStatus(null);
            self.refresh();
            return;
        }
        self.showStatus(null);
        self.startRelay();
    }

    /// Resolves the forwarding target, then starts the relay.
    fn startRelay(self: *Self) void {
        const origin = private(self).origin orelse {
            self.reportFailure(error.NoLocalServer);
            return;
        };
        if (relay.isRunning(origin)) return self.sync();
        const target = watch.targetFor(origin) orelse {
            self.reportFailure(error.NoLocalServer);
            return;
        };
        const forward = coordinator.forwardFor(target.*) catch |failure| {
            self.reportFailure(failure);
            return;
        };
        defer forward.deinit();
        watch.startShare(origin, .{ .port = forward.port, .cookie_pair = forward.cookie_pair }) catch |failure| return self.reportFailure(failure);
        if (private(self).watcher == null) self.sync();
    }

    /// Reverts the switch and explains why sharing did not start.
    fn reportFailure(self: *Self, failure: anyerror) void {
        self.showStatus(failureText(failure));
        self.sync();
    }

    /// Redraws after the relay rotated the token.
    fn onUrlChanged(context: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        if (running(private(self))) self.showStatus(null);
        self.sync();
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
            error.NoFreePort => i18n._("No free port available to start."),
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
            if (data.origin) |origin| std.heap.page_allocator.free(origin);
            data.origin = null;
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
