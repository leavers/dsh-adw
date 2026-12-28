//! Handles WebKit permission requests, permission state queries, and desktop
//! notifications for a `WebView`.
const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const i18n = @import("../shared/i18n.zig");
const webkit = @import("webkit_abi");
const store = @import("../shared/permission_store.zig");

const allocator = std.heap.page_allocator;

/// Prompt category presented to the user (unifying `audio + video` requests).
const PromptKind = store.Target;

/// Queued WebKit permission request awaiting user confirmation.
const PendingRequest = struct {
    /// Retained WebKit permission request awaiting `allow` or `deny`.
    request: *webkit.PermissionRequest,
    /// Scope key resolved when the request arrived.
    scope_key: [:0]u8,
    /// Display label resolved when the request arrived.
    scope_label: [:0]u8,
    /// Unified prompt category for this request.
    kind: PromptKind,

    /// Releases the retained WebKit request and owned scope strings.
    fn deinit(self: *PendingRequest) void {
        gobject.Object.unref(@ptrCast(@alignCast(self.request)));
        allocator.free(self.scope_key);
        allocator.free(self.scope_label);
        allocator.destroy(self);
    }
};

/// Active WebKit notification registered for click-to-focus and withdrawal.
const ActiveNotification = struct {
    /// Application notification ID passed to `gio.Application.sendNotification`.
    id: [:0]u8,
    /// Retained WebKit notification object.
    notification: *webkit.Notification,
    /// Owning view controller used to withdraw notifications on view disposal.
    owner: *Controller,
    /// Signal handler ID for `WebKitNotification::closed`.
    closed_handler: c_ulong = 0,
};

var active_controllers: std.ArrayList(*Controller) = .empty;
var active_notifications: std.ArrayList(*ActiveNotification) = .empty;
var next_notification_id: u64 = 1;

/// Per-WebView coordinator managing permission prompts and bound local scopes.
pub const Controller = struct {
    /// Reference count shared between the owning `WebView` and open dialogs.
    ref_count: usize = 1,
    /// Set once the owning `WebView` has begun disposal.
    disposed: bool = false,
    /// Borrowed `WebView` widget used to check visibility and parent dialogs.
    host_widget: ?*gtk.Widget = null,
    /// Normalized origin of the `dsh web` connection bound to this view.
    bound_origin: ?[:0]u8 = null,
    /// Persistent scope key (`dsh-home:<path>`) for `bound_origin`.
    scope_key: ?[:0]u8 = null,
    /// Friendly label for `scope_key`.
    scope_label: ?[:0]u8 = null,
    /// Cached `origin\nkey\nlabel` string exposed as `WebView.permission-scope`.
    serialized_scope: ?[:0]u8 = null,
    /// Sequential queue of requests waiting for user confirmation.
    queue: std.ArrayList(*PendingRequest) = .empty,
    /// Currently presented `AdwAlertDialog`, if any.
    active_dialog: ?*adw.AlertDialog = null,

    /// Allocates a new controller bound to `host_widget`.
    pub fn create(host_widget: *gtk.Widget) !*Controller {
        const self = try allocator.create(Controller);
        errdefer allocator.destroy(self);
        self.* = .{ .host_widget = host_widget };
        try active_controllers.append(allocator, self);
        return self;
    }

    /// Binds a `dsh-home` scope to `origin`, overriding the default origin key
    /// only while the view stays on `origin`.
    pub fn setScope(self: *Controller, origin: []const u8, key: []const u8, label: []const u8) void {
        self.clearScope();
        if (origin.len == 0 or key.len == 0) return;
        const normalized = (store.normalizeOrigin(allocator, origin) catch return) orelse return;
        const key_copy = allocator.dupeSentinel(u8, key, 0) catch {
            allocator.free(normalized);
            return;
        };
        const label_copy = allocator.dupeSentinel(u8, if (label.len > 0) label else key, 0) catch {
            allocator.free(normalized);
            allocator.free(key_copy);
            return;
        };
        const packed_scope = std.fmt.allocPrintSentinel(
            allocator,
            "{s}\n{s}\n{s}",
            .{ normalized, key_copy, label_copy },
            0,
        ) catch {
            allocator.free(normalized);
            allocator.free(key_copy);
            allocator.free(label_copy);
            return;
        };
        self.bound_origin = normalized;
        self.scope_key = key_copy;
        self.scope_label = label_copy;
        self.serialized_scope = packed_scope;
    }

    /// Returns the bound scope encoded as `origin\nkey\nlabel`, if set.
    pub fn serializedScope(self: *const Controller) ?[:0]const u8 {
        return self.serialized_scope;
    }

    /// Handles `WebKitWebView::permission-request`. Returns TRUE to indicate
    /// that `request` was handled (synchronously or asynchronously).
    pub fn handlePermissionRequest(self: *Controller, web_view: *webkit.WebView, request: *webkit.PermissionRequest) c_int {
        if (self.disposed) {
            webkit.webkit_permission_request_deny(request);
            return 1;
        }
        const host = self.host_widget orelse {
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        if (gtk.Widget.getMapped(host) == 0 or gtk.Widget.getRoot(host) == null) {
            webkit.webkit_permission_request_deny(request);
            return 1;
        }

        const kind = classifyRequest(request) orelse {
            webkit.webkit_permission_request_deny(request);
            return 1;
        };

        const raw_uri = webkit.webkit_web_view_get_uri(web_view) orelse {
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        const origin = (store.normalizeOrigin(allocator, std.mem.span(raw_uri)) catch null) orelse {
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        defer allocator.free(origin);

        const resolved = self.resolveScope(origin);
        switch (resolveSavedOutcome(store.shared(), resolved.key, kind)) {
            .allow => {
                webkit.webkit_permission_request_allow(request);
                return 1;
            },
            .deny => {
                webkit.webkit_permission_request_deny(request);
                return 1;
            },
            .prompt => {},
        }

        const pending = allocator.create(PendingRequest) catch {
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        const key_copy = allocator.dupeSentinel(u8, resolved.key, 0) catch {
            allocator.destroy(pending);
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        const label_copy = allocator.dupeSentinel(u8, resolved.label, 0) catch {
            allocator.free(key_copy);
            allocator.destroy(pending);
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        _ = gobject.Object.ref(@ptrCast(@alignCast(request)));
        pending.* = .{
            .request = request,
            .scope_key = key_copy,
            .scope_label = label_copy,
            .kind = kind,
        };
        self.queue.append(allocator, pending) catch {
            pending.deinit();
            webkit.webkit_permission_request_deny(request);
            return 1;
        };
        if (self.queue.items.len == 1) self.presentNext();
        return 1;
    }

    /// Handles `WebKitWebView::query-permission-state` using the shared store.
    pub fn handleQueryPermissionState(self: *Controller, query: *webkit.PermissionStateQuery) c_int {
        const name = std.mem.span(webkit.webkit_permission_state_query_get_name(query));
        const perm = store.Permission.fromQueryName(name) orelse return 0;
        const origin_obj = webkit.webkit_permission_state_query_get_security_origin(query);
        const raw_origin = webkit.webkit_security_origin_to_string(origin_obj) orelse {
            webkit.webkit_permission_state_query_finish(query, webkit.permission_state_denied);
            return 1;
        };
        defer glib.free(raw_origin);
        const normalized = (store.normalizeOrigin(allocator, std.mem.span(raw_origin)) catch null) orelse {
            webkit.webkit_permission_state_query_finish(query, webkit.permission_state_denied);
            return 1;
        };
        defer allocator.free(normalized);
        const resolved = self.resolveScope(normalized);
        const state: c_int = if (store.shared().lookup(resolved.key, perm)) |decision| switch (decision) {
            .allow => webkit.permission_state_granted,
            .deny_forever => webkit.permission_state_denied,
            .deny => webkit.permission_state_prompt,
        } else webkit.permission_state_prompt;
        webkit.webkit_permission_state_query_finish(query, state);
        return 1;
    }

    /// Handles `WebKitWebView::show-notification` by forwarding to `GNotification`.
    pub fn handleShowNotification(self: *Controller, notification: *webkit.Notification) c_int {
        self.forwardNotification(notification) catch return 0;
        return 1;
    }

    /// Registers `notification`, emits a desktop `GNotification`, and handles errors cleanly.
    fn forwardNotification(self: *Controller, notification: *webkit.Notification) !void {
        const app = gio.Application.getDefault() orelse return error.NoApplication;
        const id = try std.fmt.allocPrintSentinel(allocator, "web-notif-{d}", .{next_notification_id}, 0);
        next_notification_id += 1;
        errdefer allocator.free(id);

        const active = try allocator.create(ActiveNotification);
        errdefer allocator.destroy(active);
        _ = gobject.Object.ref(@ptrCast(@alignCast(notification)));
        errdefer gobject.Object.unref(@ptrCast(@alignCast(notification)));
        active.* = .{ .id = id, .notification = notification, .owner = self };
        try active_notifications.append(allocator, active);
        active.closed_handler = gobject.signalConnectData(
            @ptrCast(@alignCast(notification)),
            "closed",
            @ptrCast(&onNotificationClosed),
            active,
            null,
            .{},
        );

        const raw_title = webkit.webkit_notification_get_title(notification);
        const title_span = if (raw_title) |value| std.mem.span(value) else "";
        const title: [*:0]const u8 = if (title_span.len > 0) title_span.ptr else i18n._("DeepSeek Harness").ptr;
        const desktop_notif = gio.Notification.new(title);
        defer gobject.Object.unref(@ptrCast(@alignCast(desktop_notif)));
        if (webkit.webkit_notification_get_body(notification)) |body| {
            if (std.mem.span(body).len > 0) gio.Notification.setBody(desktop_notif, body);
        }
        gio.Notification.setDefaultActionAndTargetValue(
            desktop_notif,
            "app.activate-notification",
            glib.Variant.newString(id),
        );
        gio.Application.sendNotification(app, id, desktop_notif);
    }

    /// Denies any queued requests, closes any active dialog, withdraws view
    /// notifications, and releases the owning `WebView`'s reference.
    pub fn dispose(self: *Controller) void {
        self.disposed = true;
        self.host_widget = null;
        for (active_controllers.items, 0..) |item, idx| {
            if (item == self) {
                _ = active_controllers.orderedRemove(idx);
                break;
            }
        }
        withdrawOwnedNotifications(self);
        if (self.active_dialog) |dialog| {
            _ = adw.Dialog.forceClose(gobject.ext.as(adw.Dialog, dialog));
            self.active_dialog = null;
        }
        while (self.queue.items.len > 0) {
            const item = self.queue.orderedRemove(0);
            webkit.webkit_permission_request_deny(item.request);
            item.deinit();
        }
        self.release();
    }

    /// Increments the controller reference count.
    fn retain(self: *Controller) void {
        self.ref_count += 1;
    }

    /// Decrements the controller reference count and frees when zero.
    fn release(self: *Controller) void {
        self.ref_count -= 1;
        if (self.ref_count > 0) return;
        self.clearScope();
        self.queue.deinit(allocator);
        allocator.destroy(self);
    }

    /// Frees the bound local scope strings.
    fn clearScope(self: *Controller) void {
        if (self.bound_origin) |origin| allocator.free(origin);
        if (self.scope_key) |key| allocator.free(key);
        if (self.scope_label) |label| allocator.free(label);
        if (self.serialized_scope) |packed_scope| allocator.free(packed_scope);
        self.bound_origin = null;
        self.scope_key = null;
        self.scope_label = null;
        self.serialized_scope = null;
    }

    /// Resolves `origin` against the bound `dsh-home` scope if they match.
    fn resolveScope(self: *const Controller, origin: [:0]const u8) store.Scope {
        if (self.bound_origin) |bound| {
            if (std.mem.eql(u8, bound, origin)) {
                if (self.scope_key) |key| {
                    return .{ .key = key, .label = self.scope_label orelse key };
                }
            }
        }
        return .{ .key = origin, .label = origin };
    }

    /// Presents the next pending request as an `AdwAlertDialog`, or resolves it
    /// immediately when an earlier decision already decided it.
    fn presentNext(self: *Controller) void {
        while (self.queue.items.len > 0) {
            if (self.disposed or self.active_dialog != null) return;
            const head = self.queue.items[0];
            const host = self.host_widget orelse {
                self.finishHead(false);
                continue;
            };
            if (gtk.Widget.getMapped(host) == 0 or gtk.Widget.getRoot(host) == null) {
                self.finishHead(false);
                continue;
            }
            const db = store.shared();
            switch (resolveSavedOutcome(db, head.scope_key, head.kind)) {
                .allow => {
                    self.finishHead(true);
                    continue;
                },
                .deny => {
                    self.finishHead(false);
                    continue;
                },
                .prompt => {},
            }
            const show_deny_forever = hasPriorDenial(db, head.scope_key, head.kind);
            self.showDialog(host, head.scope_label, head.kind, show_deny_forever);
            return;
        }
    }

    /// Resolves and pops the head request, invoking `allow` or `deny`.
    fn finishHead(self: *Controller, allowed: bool) void {
        if (self.queue.items.len == 0) return;
        const head = self.queue.orderedRemove(0);
        defer head.deinit();
        if (allowed) {
            webkit.webkit_permission_request_allow(head.request);
        } else {
            webkit.webkit_permission_request_deny(head.request);
        }
    }

    /// Creates and presents an `AdwAlertDialog` for `kind`.
    fn showDialog(self: *Controller, host: *gtk.Widget, site_label: [:0]const u8, kind: PromptKind, show_deny_forever: bool) void {
        const copy = dialogCopy(kind);
        const visible_site = displaySiteLabel(site_label);
        const body = formatSiteMessage(copy.body_template, visible_site) catch copy.body_template;
        defer if (body.ptr != copy.body_template.ptr) allocator.free(body);

        const dialog = adw.AlertDialog.new(copy.heading, body.ptr);
        adw.AlertDialog.addResponse(dialog, "allow_once", i18n._("Allow _Once"));
        if (kind.canPersistAllow()) {
            adw.AlertDialog.addResponse(dialog, "allow", i18n._("_Always Allow"));
        }
        adw.AlertDialog.addResponse(dialog, "deny", i18n._("_Deny"));
        if (show_deny_forever) {
            adw.AlertDialog.addResponse(dialog, "deny_forever", i18n._("Deny and Do _Not Ask Again"));
            adw.AlertDialog.setResponseAppearance(dialog, "deny_forever", .destructive);
        }

        adw.AlertDialog.setResponseAppearance(dialog, "allow_once", .suggested);
        adw.AlertDialog.setDefaultResponse(dialog, "allow_once");
        adw.AlertDialog.setCloseResponse(dialog, "deny");

        self.active_dialog = dialog;
        self.retain();
        adw.AlertDialog.choose(dialog, host, null, &onDialogResponse, self);
    }

    /// Handles the user's dialog choice and advances the queue.
    fn onDialogResponse(dialog_obj: ?*gobject.Object, result: *gio.AsyncResult, data: ?*anyopaque) callconv(.c) void {
        const self: *Controller = @ptrCast(@alignCast(data.?));
        defer self.release();
        const dialog = gobject.ext.cast(adw.AlertDialog, dialog_obj.?) orelse return;
        const response = std.mem.span(adw.AlertDialog.chooseFinish(dialog, result));
        self.active_dialog = null;
        if (self.disposed or self.queue.items.len == 0) return;

        const head = self.queue.items[0];
        const scope = store.Scope{ .key = head.scope_key, .label = head.scope_label };
        if (std.mem.eql(u8, response, "allow_once")) {
            self.finishHead(true);
            self.presentNext();
            return;
        }
        if (std.mem.eql(u8, response, "allow")) {
            persistChoice(scope, head.kind, .allow);
            self.finishHead(true);
            self.presentNext();
            return;
        }
        const decision: store.Decision = if (std.mem.eql(u8, response, "deny_forever")) .deny_forever else .deny;
        persistChoice(scope, head.kind, decision);
        self.finishHead(false);
        self.presentNext();
    }
};

/// Automatic or interactive resolution for an incoming request.
const SavedOutcome = enum {
    /// Immediately grant without prompting.
    allow,
    /// Immediately deny without prompting.
    deny,
    /// Present the confirmation dialog to the user.
    prompt,
};

/// Evaluates whether stored decisions already determine `kind` under `scope_key`.
fn resolveSavedOutcome(db: *const store.Store, scope_key: []const u8, kind: PromptKind) SavedOutcome {
    if (kind == .camera_and_microphone) {
        const mic = db.lookup(scope_key, .microphone);
        const cam = db.lookup(scope_key, .camera);
        if (mic == .allow and cam == .allow) return .allow;
        if (mic == .deny_forever or cam == .deny_forever) return .deny;
        return .prompt;
    }
    const perm = kind.permissions()[0];
    return if (db.lookup(scope_key, perm)) |decision| switch (decision) {
        .allow => .allow,
        .deny_forever => .deny,
        .deny => .prompt,
    } else .prompt;
}

/// Returns whether any underlying permission in `kind` was previously denied (`deny`).
fn hasPriorDenial(db: *const store.Store, scope_key: []const u8, kind: PromptKind) bool {
    for (kind.permissions()) |perm| {
        if (db.lookup(scope_key, perm) == .deny) return true;
    }
    return false;
}

/// Saves `decision` for every underlying permission represented by `kind`.
fn persistChoice(scope: store.Scope, kind: PromptKind, decision: store.Decision) void {
    const db = store.shared();
    for (kind.permissions()) |perm| {
        db.set(scope, perm, decision) catch |err| {
            std.debug.print("Cannot save permission decision: {s}\n", .{@errorName(err)});
        };
    }
}

/// Seeds WebKit's initial allow/deny notification origins when a web process starts.
pub fn initializeNotificationPermissions(context: *webkit.Context) void {
    var allowed: ?*glib.List = null;
    var disallowed: ?*glib.List = null;
    defer {
        if (allowed) |list| glib.List.freeFull(list, @ptrCast(&webkit.webkit_security_origin_unref));
        if (disallowed) |list| glib.List.freeFull(list, @ptrCast(&webkit.webkit_security_origin_unref));
    }

    for (store.shared().entries.items) |entry| {
        if (entry.permission != .notifications) continue;
        if (!entry.decision.isAutoResolved()) continue;
        const target = if (entry.decision == .allow) &allowed else &disallowed;

        if (std.mem.startsWith(u8, entry.scope_key, "http://") or
            std.mem.startsWith(u8, entry.scope_key, "https://"))
        {
            prependOriginForUri(target, entry.scope_key.ptr);
            continue;
        }
        for (active_controllers.items) |controller| {
            const bound_key = controller.scope_key orelse continue;
            const bound_origin = controller.bound_origin orelse continue;
            if (std.mem.eql(u8, bound_key, entry.scope_key)) {
                prependOriginForUri(target, bound_origin.ptr);
            }
        }
    }

    webkit.webkit_web_context_initialize_notification_permissions(context, allowed, disallowed);
}

/// Appends a `WebKitSecurityOrigin` constructed from `uri` onto `list` if valid.
fn prependOriginForUri(list: *?*glib.List, uri: [*:0]const u8) void {
    const sec_origin = webkit.webkit_security_origin_new_for_uri(uri) orelse return;
    list.* = glib.List.prepend(list.*, sec_origin);
}

/// Forwards a desktop notification click back to WebKit if still active.
pub fn clickNotification(id: []const u8) void {
    for (active_notifications.items) |item| {
        if (std.mem.eql(u8, item.id, id)) {
            webkit.webkit_notification_clicked(item.notification);
            return;
        }
    }
}

/// Withdraws every active desktop notification (used on application shutdown).
pub fn withdrawAll() void {
    withdrawMatching(null);
}

/// Withdraws and frees notifications owned by `owner`, or all when `null`.
fn withdrawOwnedNotifications(owner: *Controller) void {
    withdrawMatching(owner);
}

/// Withdraws and frees notifications matching `owner` (or all if `null`).
fn withdrawMatching(owner: ?*Controller) void {
    var idx: usize = active_notifications.items.len;
    while (idx > 0) {
        idx -= 1;
        const active = active_notifications.items[idx];
        if (owner != null and active.owner != owner.?) continue;
        _ = active_notifications.orderedRemove(idx);
        releaseNotification(active);
    }
}

/// Withdraws and frees an active notification when WebKit closes it.
fn onNotificationClosed(_: *webkit.Notification, data: ?*anyopaque) callconv(.c) void {
    const active: *ActiveNotification = @ptrCast(@alignCast(data.?));
    for (active_notifications.items, 0..) |item, idx| {
        if (item == active) {
            _ = active_notifications.orderedRemove(idx);
            break;
        }
    }
    releaseNotification(active);
}

/// Withdraws `active` from the desktop shell and releases its resources.
fn releaseNotification(active: *ActiveNotification) void {
    if (gio.Application.getDefault()) |app| {
        gio.Application.withdrawNotification(app, active.id);
    }
    if (active.closed_handler != 0) {
        gobject.signalHandlerDisconnect(@ptrCast(@alignCast(active.notification)), active.closed_handler);
    }
    gobject.Object.unref(@ptrCast(@alignCast(active.notification)));
    allocator.free(active.id);
    allocator.destroy(active);
}

/// Translates synthetic scope labels (such as the built-in runtime) for prompts.
fn displaySiteLabel(label: [:0]const u8) [:0]const u8 {
    return switch (store.displayLabel(label)) {
        .builtin => i18n._("Built-in dsh web"),
        .text => |text| text,
    };
}

/// Classifies `request` into a prompt category; returns `null` if unsupported.
fn classifyRequest(request: *webkit.PermissionRequest) ?PromptKind {
    const instance: *gobject.TypeInstance = @ptrCast(@alignCast(request));
    if (gobject.typeCheckInstanceIsA(instance, webkit.webkit_user_media_permission_request_get_type()) != 0) {
        const media: *webkit.UserMediaPermissionRequest = @ptrCast(@alignCast(request));
        if (webkit.webkit_user_media_permission_is_for_display_device(media) != 0) return .screen;
        const audio = webkit.webkit_user_media_permission_is_for_audio_device(media) != 0;
        const video = webkit.webkit_user_media_permission_is_for_video_device(media) != 0;
        if (audio and video) return .camera_and_microphone;
        if (audio) return .microphone;
        if (video) return .camera;
        return null;
    }
    if (gobject.typeCheckInstanceIsA(instance, webkit.webkit_clipboard_permission_request_get_type()) != 0) {
        return .clipboard_read;
    }
    if (gobject.typeCheckInstanceIsA(instance, webkit.webkit_notification_permission_request_get_type()) != 0) {
        return .notifications;
    }
    return null;
}

/// Localized heading and body template for a permission prompt.
const DialogCopy = struct {
    /// Dialog heading text.
    heading: [:0]const u8,
    /// Body template containing `{s}` for the site label.
    body_template: [:0]const u8,
};

/// Returns localized dialog heading and message template for `kind`.
fn dialogCopy(kind: PromptKind) DialogCopy {
    return switch (kind) {
        .microphone => .{
            .heading = i18n._("Allow microphone access?"),
            .body_template = i18n._("{s} wants to use your microphone."),
        },
        .camera => .{
            .heading = i18n._("Allow camera access?"),
            .body_template = i18n._("{s} wants to use your camera."),
        },
        .camera_and_microphone => .{
            .heading = i18n._("Allow camera and microphone access?"),
            .body_template = i18n._("{s} wants to use your camera and microphone."),
        },
        .screen => .{
            .heading = i18n._("Allow screen sharing?"),
            .body_template = i18n._("{s} wants to share your screen for this request only."),
        },
        .clipboard_read => .{
            .heading = i18n._("Allow clipboard reading?"),
            .body_template = i18n._("{s} wants to read text and images from your clipboard."),
        },
        .notifications => .{
            .heading = i18n._("Allow notifications?"),
            .body_template = i18n._("{s} wants to show desktop notifications."),
        },
    };
}

/// Replaces `{s}` in `template` with `site` without treating `site` as format syntax.
fn formatSiteMessage(template: [:0]const u8, site: []const u8) ![:0]u8 {
    const marker = "{s}";
    const idx = std.mem.indexOf(u8, template, marker) orelse return try allocator.dupeSentinel(u8, template, 0);
    return try std.fmt.allocPrintSentinel(allocator, "{s}{s}{s}", .{
        template[0..idx],
        site,
        template[idx + marker.len ..],
    }, 0);
}
