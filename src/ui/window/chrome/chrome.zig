const std = @import("std");
const adw = @import("adw");
const gdk = @import("gdk");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const i18n = @import("../../../shared/i18n.zig");
const Connection = @import("../../../web/page/connection.zig").Connection;
const NewTabButton = @import("../new_tab_button/new_tab_button.zig").NewTabButton;
const settings = @import("../../../shared/settings.zig");
const ThemeSelector = @import("../../widgets/theme_selector/theme_selector.zig").ThemeSelector;
const HeaderBar = @import("../header_bar/header_bar.zig").HeaderBar;
const template = @import("../../../host/template.zig");

const hot_zone: f64 = 8;
const leave_margin: f64 = 12;

/// Toolbar view hosting the auto-hiding header bar above the web view.
pub const Chrome = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Bin`).
    pub const Parent = adw.Bin;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Current connection state mirrored from the selected tab.
        connection_state: c_uint = 0,
        /// Whether the selected tab's current banner state was dismissed.
        banner_dismissed: bool = false,
        /// Whether the banner is currently revealed.
        banner_revealed: bool = false,
        /// Hosts only the current selection's recovery controls.
        recovery_slot: ?*adw.Bin = null,
        /// Whether the manual compatibility banner is revealed.
        compat_revealed: bool = false,
        /// Owned title text of the manual compatibility banner.
        compat_title: ?[:0]u8 = null,
        /// Toolbar view laying out the header bar and the web view below it.
        toolbar: ?*adw.ToolbarView = null,
        /// Split button opening a new tab or the connection menu.
        new_tab_button: ?*NewTabButton = null,
        /// Menu button showing the current zoom percentage; resets it.
        zoom_percent: c_uint = 100,
        /// Formatted `zoom_percent`, exposed as the `zoom-label` property.
        zoom_label: [12]u8 = undefined,
        /// Whether the header bar hides until the pointer nears the top edge.
        header_hidden: bool = false,
        /// Whether a menu anchored in the header bar is open, pinning the header
        /// revealed: the main menu popover or a tab's context menu.
        menu_open: bool = false,
        /// Whether the New Tab dropdown popover is open, pinning the header.
        new_tab_menu_open: bool = false,
        /// Whether the top bars are currently revealed; starts at the
        /// `Adw.ToolbarView` default.
        revealed: bool = true,
        /// Mirrors the window fullscreen state for the header and menu.
        fullscreened: bool = false,
        /// Guard preventing duplicate `disposeTemplate` cleanup.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-chrome` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-chrome", &init, &.{});

    /// GObject class struct generated for `Chrome`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{ "toolbar", "new_tab_button", "recovery_slot" };

    /// GObject properties exposed by `Chrome` for Blueprint bindings.
    pub const properties = struct {
        /// Service state of the selected tab.
        pub const connection = gobject.ext.defineProperty("connection", Self, c_uint, .{
            .minimum = 0,
            .maximum = @backingInt(Connection.remote),
            .default = 0,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .setter = &setConnection }),
        });
        /// Whether the selected tab dismissed the banner for its current state.
        pub const @"banner-dismissed" = gobject.ext.defineProperty("banner-dismissed", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .setter = &setBannerDismissed }),
        });
        /// Whether the banner revealer is open.
        pub const @"banner-revealed" = gobject.ext.defineProperty("banner-revealed", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .getter = &getBannerRevealed }),
        });
        /// Status text bound to the banner label.
        pub const @"banner-title" = gobject.ext.defineProperty("banner-title", Self, ?[:0]const u8, .{
            .default = "Disconnected from dsh web",
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getBannerTitle }),
        });
        /// Web process recovery cause mirrored from the selected tab (0 hides).
        pub const @"recovery-state" = gobject.ext.defineProperty("recovery-state", Self, c_uint, .{
            .minimum = 0,
            .maximum = 3,
            .default = 0,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .setter = &setRecoveryState }),
        });
        /// Whether the manual-URL compatibility banner is revealed.
        pub const @"compat-revealed" = gobject.ext.defineProperty("compat-revealed", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .getter = &getCompatRevealed, .setter = &setCompatRevealed }),
        });
        /// Title text of the manual-URL compatibility banner.
        pub const @"compat-title" = gobject.ext.defineProperty("compat-title", Self, ?[:0]const u8, .{
            .default = "",
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getCompatTitle, .setter = &setCompatTitle }),
        });
        /// Primary action text bound to the banner button.
        pub const @"banner-button-label" = gobject.ext.defineProperty("banner-button-label", Self, ?[:0]const u8, .{
            .default = "Reconnect",
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getBannerButtonLabel }),
        });
        /// Whether the banner's primary action button accepts clicks.
        pub const @"banner-button-sensitive" = gobject.ext.defineProperty("banner-button-sensitive", Self, bool, .{
            .default = true,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{ .getter = &getBannerButtonSensitive }),
        });
        /// Whether the window is fullscreen.
        pub const fullscreened = C.boolProperty("fullscreened", "fullscreened");
        /// Tab view hosted by the toolbar and bound to the header's tab bar.
        pub const @"tab-view" = gobject.ext.defineProperty("tab-view", Self, ?*adw.TabView, .{
            .accessor = gobject.ext.typedAccessor(Self, ?*adw.TabView, .{
                .getter = &getTabView,
                .setter = &setTabView,
            }),
        });
        /// Mirrors the selected tab's WebView percentage on the menu's reset button.
        pub const @"zoom-percent" = gobject.ext.defineProperty("zoom-percent", Self, c_uint, .{
            .minimum = 0,
            .maximum = 500,
            .default = 100,
            .accessor = gobject.ext.typedAccessor(Self, c_uint, .{ .setter = &setZoomPercent }),
        });
        /// Whether the header bar hides until the pointer nears the top edge.
        pub const @"header-hidden" = gobject.ext.defineProperty("header-hidden", Self, bool, .{
            .default = false,
            .accessor = gobject.ext.typedAccessor(Self, bool, .{
                .getter = &getHeaderHidden,
                .setter = &applyHeaderMode,
            }),
        });
        /// Percentage text bound to the menu's reset button label.
        pub const @"zoom-label" = gobject.ext.defineProperty("zoom-label", Self, ?[:0]const u8, .{
            .default = "100%",
            .accessor = gobject.ext.typedAccessor(Self, ?[:0]const u8, .{ .getter = &getZoomLabel }),
        });
    };

    /// Loads the template, binds children, registers properties, and installs callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = ThemeSelector.getGObjectType();
        _ = HeaderBar.getGObjectType();
        _ = NewTabButton.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/chrome.ui");
        inline for (template_children) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateCallback("on_reconnect", &onReconnect);
        class.bindTemplateCallback("on_dismiss", &onDismiss);
        class.bindTemplateCallback("on_motion", &onMotion);
        class.bindTemplateCallback("on_enter", &onEnter);
        class.bindTemplateCallback("on_leave", &onLeave);
        class.bindTemplateCallback("on_popover_visible", &onPopoverVisible);
        gobject.ext.registerProperties(class, &.{
            properties.@"recovery-state",
            properties.@"compat-revealed",
            properties.@"compat-title",
            properties.connection,
            properties.@"banner-dismissed",
            properties.@"banner-revealed",
            properties.@"banner-title",
            properties.@"banner-button-label",
            properties.@"banner-button-sensitive",
            properties.@"tab-view",
            properties.@"zoom-percent",
            properties.@"zoom-label",
            properties.@"header-hidden",
            properties.fullscreened.impl,
        });
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Applies the stored header-bar mode and follows later changes to it.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        if (private(self).new_tab_button) |button| {
            _ = NewTabButton.signals.new_tab.connect(button, *Self, &onNewTab, self, .{});
            _ = NewTabButton.signals.open_default.connect(button, *Self, &onNewTabDefault, self, .{});
            _ = NewTabButton.signals.open_builtin.connect(button, *Self, &onNewTabBuiltin, self, .{});
            _ = NewTabButton.signals.open_url.connect(button, *Self, &onNewTabUrl, self, .{});
            _ = NewTabButton.signals.open_other.connect(button, *Self, &onNewTabOther, self, .{});
            _ = NewTabButton.signals.menu_visible.connect(button, *Self, &onNewTabMenuVisible, self, .{});
        }
        _ = gobject.signalConnectData(@ptrCast(C.as(self, gobject.Object)), "notify::fullscreened", @ptrCast(&onFullscreened), self, null, .{});
        var store = settings.Store.open() catch return;
        defer store.deinit();
        if (!store.header_available) return;
        gio.Settings.bind(store.settings, settings.hide_header_bar, C.as(self, gobject.Object), "header-hidden", .{ .get = true });
    }

    /// Pins the header while the New Tab dropdown popover is open, so its
    /// anchor does not slide away under an auto-hiding header bar.
    fn onNewTabMenuVisible(_: *NewTabButton, open: bool, self: *Self) callconv(.c) void {
        private(self).new_tab_menu_open = open;
        self.setHeaderRevealed(open);
    }

    /// Opens a normal new tab in the active window.
    fn onNewTab(_: *NewTabButton, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.new-tab", null);
    }

    /// Opens a tab connected to the default dsh web.
    fn onNewTabDefault(_: *NewTabButton, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.open-default", null);
    }

    /// Opens a tab connected to the built-in dsh web.
    fn onNewTabBuiltin(_: *NewTabButton, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.open-builtin", null);
    }

    /// Opens a tab for a recent URL.
    fn onNewTabUrl(_: *NewTabButton, url: [*:0]const u8, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateActionVariant(
            self.widget(),
            "win.open-url",
            glib.Variant.newString(std.mem.span(url)),
        );
    }

    /// Opens the full connection page in a new tab.
    fn onNewTabOther(_: *NewTabButton, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.open-other", null);
    }

    /// Routes the banner action through the current window and selected tab.
    fn onReconnect(_: *gtk.Button, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.reconnect", null);
    }

    /// Hides the banner for the selected tab without altering connection state.
    fn onDismiss(_: *gtk.Button, self: *Self) callconv(.c) void {
        _ = gtk.Widget.activateAction(self.widget(), "win.dismiss-banner", null);
    }

    /// Returns the manual compatibility banner title.
    fn getCompatTitle(self: *Self) ?[:0]const u8 {
        return private(self).compat_title orelse "";
    }

    /// Replace both actions even when two consecutive tabs report the same cause.
    fn setRecoveryState(self: *Self, state: c_uint) void {
        const data = private(self);
        const slot = data.recovery_slot orelse return;
        if (adw.Bin.getChild(slot)) |old| {
            gtk.Widget.setSensitive(old, 0);
        } else if (state == 0) return;
        adw.Bin.setChild(slot, if (state == 0) null else recoveryBanner(state));
        gtk.Widget.setVisible(slot.as(gtk.Widget), @intFromBool(state != 0));
        self.applyHeaderMode(data.header_hidden);
    }

    /// Unparenting the row disconnects delayed clicks from the window action tree.
    fn recoveryBanner(state: c_uint) *gtk.Widget {
        const title = switch (state) {
            1 => i18n._("Page is not responding. Background tasks may still be running, and reloading will discard unsaved input."),
            2 => i18n._("Page crashed. Background tasks may still be running, and reloading will discard unsaved input."),
            3 => i18n._("Page exceeded the memory limit. Background tasks may still be running, and reloading will discard unsaved input."),
            else => unreachable,
        };
        const row = gobject.ext.newInstance(gtk.Box, .{
            .spacing = @as(c_int, 6),
            .@"accessible-role" = gtk.AccessibleRole.group,
        });
        const widget_row = row.as(gtk.Widget);
        gtk.Widget.addCssClass(widget_row, "connection-banner");
        gtk.Widget.addCssClass(widget_row, "recovery-banner");
        const banner = gobject.ext.newInstance(adw.Banner, .{
            .title = title,
            .hexpand = true,
            .revealed = true,
            .@"button-label" = i18n._("Reload"),
            .@"button-style" = adw.BannerButtonStyle.suggested,
            .@"action-name" = "win.reload-recovery",
        });
        gtk.Box.append(row, banner.as(gtk.Widget));
        gtk.Accessible.updateRelation(row.as(gtk.Accessible), .labelled_by, banner.as(gtk.Accessible), @as(?*gtk.Accessible, null), @as(c_int, -1));
        const dismiss = gobject.ext.newInstance(gtk.Button, .{
            .label = i18n._("Dismiss"),
            .@"action-name" = "win.dismiss-recovery",
            .valign = gtk.Align.center,
            .@"margin-end" = @as(c_int, 6),
        });
        gtk.Box.append(row, dismiss.as(gtk.Widget));
        return widget_row;
    }

    /// Stores the manual compatibility banner title and notifies bindings.
    fn setCompatTitle(self: *Self, text: ?[:0]const u8) void {
        const data = private(self);
        if (data.compat_title) |old| std.heap.page_allocator.free(old);
        data.compat_title = if (text) |t| std.heap.page_allocator.dupeSentinel(u8, t, 0) catch null else null;
        C.as(self, gobject.Object).notify("compat-title");
    }

    /// Returns whether the manual compatibility banner is revealed.
    fn getCompatRevealed(self: *Self) bool {
        return private(self).compat_revealed;
    }

    /// Sets whether the manual compatibility banner is revealed.
    fn setCompatRevealed(self: *Self, revealed: bool) void {
        private(self).compat_revealed = revealed;
        C.as(self, gobject.Object).notify("compat-revealed");
    }

    /// Stores the selected tab's dismissal flag and updates banner visibility.
    fn setBannerDismissed(self: *Self, dismissed: bool) void {
        if (private(self).banner_dismissed == dismissed) return;
        private(self).banner_dismissed = dismissed;
        self.updateBanner(false);
    }

    /// Stores the selected tab's connection state and updates banner content.
    fn setConnection(self: *Self, raw: c_uint) void {
        const changed = private(self).connection_state != raw;
        private(self).connection_state = raw;
        self.updateBanner(changed);
    }

    /// Keep the banner visible in fullscreen and when the header normally hides.
    fn updateBanner(self: *Self, state_changed: bool) void {
        const data = private(self);
        const state: Connection = @fromBackingInt(@intCast(data.connection_state));
        const obj = C.as(self, gobject.Object);
        if (state_changed) {
            obj.notify("banner-title");
            obj.notify("banner-button-label");
            obj.notify("banner-button-sensitive");
        }
        const reveal = shouldShowBanner(state, data.banner_dismissed);
        if (data.banner_revealed == reveal) return;
        data.banner_revealed = reveal;
        obj.notify("banner-revealed");
        self.applyHeaderMode(data.header_hidden);
    }

    /// Returns whether the banner is currently shown.
    fn getBannerRevealed(self: *Self) bool {
        return private(self).banner_revealed;
    }

    /// Returns the localized status text for the current connection state.
    fn getBannerTitle(self: *Self) ?[:0]const u8 {
        const state: Connection = @fromBackingInt(@intCast(private(self).connection_state));
        return switch (state) {
            .online, .offline => i18n._("Disconnected from dsh web"),
            .connecting, .authorizing => i18n._("Connecting to dsh web…"),
            .changed => i18n._("This address no longer serves dsh web"),
            .auth, .challenge => i18n._("Sign in to dsh web again"),
            .unresponsive => i18n._("dsh web is not responding"),
            .still_unresponsive => i18n._("dsh web is still not responding"),
            .replaced => i18n._("dsh web has restarted"),
            .failed, .retry_failed => i18n._("Could not connect to dsh web"),
            .remote => i18n._("Could not load dsh web"),
        };
    }

    /// Returns the localized label for the banner's primary action button.
    fn getBannerButtonLabel(self: *Self) ?[:0]const u8 {
        const state: Connection = @fromBackingInt(@intCast(private(self).connection_state));
        return switch (state) {
            .auth, .still_unresponsive, .changed => i18n._("Choose Connection"),
            .remote, .challenge => i18n._("Retry"),
            .replaced => i18n._("Reload"),
            else => i18n._("Reconnect"),
        };
    }

    /// Disables the primary action while a connection attempt is already running.
    fn getBannerButtonSensitive(self: *Self) bool {
        const state: Connection = @fromBackingInt(@intCast(private(self).connection_state));
        return state != .connecting and state != .authorizing;
    }

    /// Auto-hides the header in fullscreen, as Epiphany does.
    fn onFullscreened(_: *gobject.Object, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.applyHeaderMode(private(self).header_hidden);
    }

    /// Returns whether the header bar hides until the pointer nears the top edge.
    fn getHeaderHidden(self: *Self) bool {
        return private(self).header_hidden;
    }

    /// Lays the web view below the header bar, or under it while it hides.
    fn applyHeaderMode(self: *Self, hidden: bool) void {
        const data = private(self);
        data.header_hidden = hidden;
        const auto_hide = self.autoHide();
        if (data.toolbar) |toolbar| adw.ToolbarView.setExtendContentToTopEdge(toolbar, @intFromBool(auto_hide));
        self.setHeaderRevealed(!auto_hide);
    }

    /// Whether the header hides until the pointer nears the top edge: always in
    /// fullscreen, and by preference otherwise.
    fn autoHide(self: *Self) bool {
        const data = private(self);
        if (data.banner_revealed) return false;
        if (data.recovery_slot) |slot| if (adw.Bin.getChild(slot) != null) return false;
        return data.header_hidden or data.fullscreened;
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Returns the hosted tab view.
    fn getTabView(self: *Self) ?*adw.TabView {
        const toolbar = private(self).toolbar orelse return null;
        const content = adw.ToolbarView.getContent(toolbar) orelse return null;
        return gobject.ext.cast(adw.TabView, content);
    }

    /// Stores the hosted tab view as the toolbar content and follows its menu.
    fn setTabView(self: *Self, tab_view: ?*adw.TabView) void {
        const toolbar = private(self).toolbar orelse return;
        const content = if (tab_view) |tv| gobject.ext.as(gtk.Widget, tv) else null;
        adw.ToolbarView.setContent(toolbar, content);
        if (tab_view) |tv| {
            _ = adw.TabView.signals.setup_menu.connect(tv, *Self, &onSetupMenu, self, .{});
        }
    }

    /// Pins the header revealed while a tab's context menu is up. The menu is
    /// anchored to the tab, so a hiding header would drag it off position.
    fn onSetupMenu(_: *adw.TabView, page: ?*adw.TabPage, self: *Self) callconv(.c) void {
        private(self).menu_open = page != null;
        self.setHeaderRevealed(page != null);
    }

    /// Reveals or conceals the header from pointer position.
    fn onMotion(_: *gtk.EventControllerMotion, _: f64, y: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (y <= hot_zone) {
            self.setHeaderRevealed(true);
        } else if (y > self.headerBottom() + leave_margin and !pointerButtonHeld(self)) {
            self.setHeaderRevealed(false);
        }
    }

    /// Reveals the header when the pointer enters the overlay.
    fn onEnter(_: *gtk.EventControllerMotion, _: f64, _: f64, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.setHeaderRevealed(true);
    }

    /// Conceals the header when the pointer leaves the overlay.
    fn onLeave(_: *gtk.EventControllerMotion, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (pointerButtonHeld(self)) return;
        self.setHeaderRevealed(false);
    }

    /// Reports whether a pointer button is down. Dragging the window moves it
    /// under a held pointer, which GTK reports as motion past the header and as
    /// a leave; the header must not hide until the drag ends.
    fn pointerButtonHeld(self: *Self) bool {
        const native = gtk.Widget.getNative(C.widget(self)) orelse return false;
        const surface = gtk.Native.getSurface(native) orelse return false;
        const seat = gdk.Display.getDefaultSeat(gdk.Surface.getDisplay(surface)) orelse return false;
        const pointer = gdk.Seat.getPointer(seat) orelse return false;
        var mask: gdk.ModifierType = @bitCast(@as(c_uint, 0));
        _ = gdk.Surface.getDevicePosition(surface, pointer, null, null, &mask);
        return mask.button1_mask;
    }

    /// Keeps the header visible while the main menu popover is open.
    fn onPopoverVisible(popover: *gtk.Popover, _: *gobject.ParamSpec, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const open = gtk.Widget.getVisible(gobject.ext.as(gtk.Widget, popover)) != 0;
        private(self).menu_open = open;
        self.setHeaderRevealed(open);
    }

    /// Reveals or conceals the header unless a menu pins it open or the header
    /// bar is configured to stay visible.
    fn setHeaderRevealed(self: *Self, reveal: bool) void {
        const data = private(self);
        const next = reveal or data.menu_open or data.new_tab_menu_open or !self.autoHide();
        if (data.revealed == next) return;
        data.revealed = next;
        if (data.toolbar) |toolbar| adw.ToolbarView.setRevealTopBars(toolbar, @intFromBool(next));
    }

    /// Stores a zoom percentage and republishes its formatted text.
    fn setZoomPercent(self: *Self, percent: c_uint) void {
        private(self).zoom_percent = percent;
        C.as(self, gobject.Object).notify("zoom-label");
    }

    /// Formats the stored zoom percentage for the menu's reset button.
    fn getZoomLabel(self: *Self) ?[:0]const u8 {
        const data = private(self);
        return std.mem.printSentinel(&data.zoom_label, "{d}%", .{data.zoom_percent}, 0) catch unreachable;
    }

    /// Returns the header height in pixels.
    fn headerBottom(self: *Self) f64 {
        const toolbar = private(self).toolbar orelse return 0;
        return @floatFromInt(adw.ToolbarView.getTopBarHeight(toolbar));
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            // AdwBin keeps a raw pointer to its child; clear it before the
            // template tears the child down so dispose cannot unparent twice.
            if (private(self).compat_title) |old| std.heap.page_allocator.free(old);
            private(self).compat_title = null;
            adw.Bin.setChild(C.as(self, adw.Bin), null);
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};

/// Keep routine cookie authorization silent while showing explicit connection attempts.
fn shouldShowBanner(state: Connection, dismissed: bool) bool {
    if (dismissed) return false;
    return switch (state) {
        .online, .authorizing => false,
        .connecting,
        .offline,
        .changed,
        .auth,
        .challenge,
        .unresponsive,
        .still_unresponsive,
        .replaced,
        .failed,
        .retry_failed,
        .remote,
        => true,
    };
}

test "connection banner stays hidden during authorization but shows progress and failures until dismissed" {
    try std.testing.expect(!shouldShowBanner(.authorizing, false));
    try std.testing.expect(!shouldShowBanner(.online, false));
    try std.testing.expect(shouldShowBanner(.connecting, false));
    try std.testing.expect(shouldShowBanner(.failed, false));
    try std.testing.expect(!shouldShowBanner(.failed, true));
}
