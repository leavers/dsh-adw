//! Connection page shown when no startup connection is saved or the saved one
//! fails. Keep multiline error reports visible until the next attempt.
const std = @import("std");
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const web = @import("../web/web_view.zig");
const actions = @import("../actions.zig");
const builtin_dsh = @import("builtin_dsh.zig");
const coordinator = @import("coordinator.zig");
const job = @import("job.zig");
const settings = @import("../preferences/settings.zig");
const user_dsh = @import("user_dsh.zig");
const UrlEntryRow = @import("../widgets/url_entry_row.zig").UrlEntryRow;
const i18n = @import("../i18n.zig");
const template = @import("../host/template.zig");

const allocator = std.heap.page_allocator;

/// Setup page allowing the user to pick a manual URL, local `dsh`, or built-in runtime.
pub const InitPage = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Bin`).
    pub const Parent = adw.Bin;

    /// Alias for this subclass type.
    const Self = @This();

    /// What the page is currently waiting for.
    const Busy = enum {
        /// No connection attempt is active.
        idle,
        /// Waiting on a user-entered URL connection attempt.
        manual,
        /// Waiting on the user's local `dsh web` connection attempt.
        user,
        /// Waiting on the managed built-in `dsh web` startup or install.
        builtin,
    };

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Entry row where the user types a manual `dsh web` URL.
        url_row: ?*adw.EntryRow = null,
        /// Action row triggering the local `dsh web` connection path.
        default_dsh_row: ?*adw.ActionRow = null,
        /// Progress bar updated while installing or starting the built-in runtime.
        builtin_progress: ?*gtk.ProgressBar = null,
        /// GSettings store persisting default mode and manual URL.
        store: ?*settings.Store = null,
        /// Whether the chosen connection mode should be saved as the default.
        remember: bool = false,
        /// Active connection mode, or `.idle` when no attempt is running.
        busy: Busy = .idle,
        /// GLib timeout source ID pulsing `builtin_progress` while busy.
        pulse: c_uint = 0,
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);
    /// Private state accessor for `Self` instances.
    const private = C.private;

    /// Registers and returns the `dsh-adw-init-page` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-init-page", &init, &.{});

    /// GObject class struct generated for `InitPage`.
    pub const Class = C.Class(classInit);

    /// Template child widget IDs bound to `Private` fields.
    const template_children = [_][:0]const u8{ "url_row", "default_dsh_row", "builtin_progress" };

    /// Defines a read-only boolean property indicating whether the page is
    /// waiting on a specific connection mode.
    fn busyProperty(comptime prop_name: [:0]const u8, comptime target: Busy) type {
        return struct {
            /// GObject property name registered on `InitPage`.
            pub const name = prop_name;
            /// Read-only property descriptor backed by `Private.busy`.
            const impl = gobject.ext.defineProperty(
                name,
                Self,
                bool,
                .{
                    .default = target == .idle,
                    .accessor = gobject.ext.typedAccessor(Self, bool, .{
                        .getter = struct {
                            /// Reports whether the page is busy with the target mode.
                            fn get(self: *Self) bool {
                                return private(self).busy == target;
                            }
                        }.get,
                    }),
                },
            );
        };
    }

    /// GObject properties exposed by `InitPage` for Blueprint bindings.
    pub const properties = struct {
        /// Whether the chosen connection should be saved as default.
        pub const remember = C.boolProperty("remember", "remember");
        /// True while no connection attempt is running.
        pub const idle = busyProperty("idle", .idle);

        /// Whether a manual URL connection attempt is currently active.
        pub const @"url-busy" = busyProperty("url-busy", .manual);
        /// Whether a local `dsh web` connection attempt is currently active.
        pub const @"default-busy" = busyProperty("default-busy", .user);
        /// Whether a built-in runtime install or startup is currently active.
        pub const @"builtin-busy" = busyProperty("builtin-busy", .builtin);
    };

    /// Custom GObject signals emitted by `InitPage`.
    pub const signals = struct {
        /// Carries a resolved connection to the window's new tab.
        pub const linked = struct {
            /// GObject signal name.
            pub const name = "linked";
            /// Typed connection helper generated by `gobject.ext.defineSignal`.
            pub const connect = impl.connect;
            /// Signal descriptor registered in `classInit`.
            const impl = gobject.ext.defineSignal(
                name,
                Self,
                &.{*glib.Variant},
                void,
            );
        };
    };

    /// Loads the template, binds children, registers properties, and installs callbacks.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = UrlEntryRow.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/init-page.ui");
        inline for (template_children) |name| {
            class.bindTemplateChildPrivate(name, .{});
        }
        class.bindTemplateChild("toast_overlay");
        class.bindTemplateChild("launch_failure");
        class.bindTemplateCallback("on_url_submitted", &onUrlSubmitted);
        class.bindTemplateCallback("on_default_activated", &onDefaultActivated);
        class.bindTemplateCallback("on_builtin_activated", &onBuiltinActivated);
        gobject.ext.registerProperties(class, &.{
            properties.remember.impl,
            properties.idle.impl,
            properties.@"url-busy".impl,
            properties.@"default-busy".impl,
            properties.@"builtin-busy".impl,
        });
        signals.linked.impl.register(.{});
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Initializes template children, registers the page actions, and loads
    /// the stored preference.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        self.registerActions();
        _ = gtk.Widget.signals.map.connect(self.widget(), *Self, &onMap, self, .{});
        self.loadPreference();
        self.syncPrereq();
    }

    /// Creates a connection page widget.
    pub fn new() *Self {
        return C.newInstance();
    }

    /// Registers the actions that other components drive this page with.
    fn registerActions(self: *Self) void {
        const group = gio.SimpleActionGroup.new();
        actions.add(Self, self, gobject.ext.as(gio.ActionMap, group), .{
            .name = "show-error",
            .callback = &onShowError,
            .parameter_type = "s",
        });
        gtk.Widget.insertActionGroup(self.widget(), "page", gobject.ext.as(gio.ActionGroup, group));
        gobject.Object.unref(@ptrCast(@alignCast(group)));
    }

    /// Shows a failure message reported by another component.
    fn onShowError(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = parameter orelse return;
        self.showError(std.mem.span(glib.Variant.getString(value, null)));
    }

    /// Focuses the URL entry each time the page is shown.
    fn onMap(target: *gtk.Widget, data: *Self) callconv(.c) void {
        _ = target;
        if (private(data).url_row) |row| _ = adw.EntryRow.grabFocusWithoutSelecting(row);
    }

    /// Reports a failure the page could not handle itself.
    fn showError(self: *Self, message: [:0]const u8) void {
        // A toast can truncate the second reason on a narrow connection page.
        if (std.mem.indexOfScalar(u8, message, '\n') != null) {
            const label = C.templateChild(self, "launch_failure", gtk.Label);
            gtk.Label.setText(label, message);
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, label), 1);
            return;
        }
        const overlay = C.templateChild(self, "toast_overlay", adw.ToastOverlay);
        const toast = adw.Toast.new(message);
        adw.Toast.setTimeout(toast, 5);
        adw.ToastOverlay.addToast(overlay, toast);
    }

    /// Opens the schema and restores the saved connection into the widgets.
    fn loadPreference(self: *Self) void {
        const store = allocator.create(settings.Store) catch return;
        store.* = settings.Store.open() catch {
            allocator.destroy(store);
            return;
        };
        const data = private(self);
        data.store = store;
        const enabled = store.readRemember();
        if (data.remember != enabled) {
            data.remember = enabled;
            C.as(self, gobject.Object).notifyByPspec(properties.remember.impl.param_spec);
        }
        if (data.url_row) |row| {
            const url = store.readManualUrl();
            defer allocator.free(url);
            gtk.Editable.setText(gobject.ext.as(gtk.Editable, row), url);
        }
    }

    /// Explains why the default dsh web is unavailable.
    fn syncPrereq(self: *Self) void {
        const row = private(self).default_dsh_row orelse return;
        // Only the user can grant `~/.dsh` to the sandbox, so inside it the
        // option is either ready or useless: hide it instead of leaving a
        // disabled row whose hint tells the user to run a terminal command.
        if (user_dsh.flatpak and !user_dsh.hostAvailable()) {
            gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, row), 0);
            return;
        }
        const hint: ?[:0]const u8 = switch (coordinator.userDshPrereq()) {
            .ready => null,
            .missing_command => i18n._("Install dsh to use this option."),
            .missing_home => i18n._("There is no ~/.dsh directory yet."),
        };
        gtk.Widget.setSensitive(
            gobject.ext.as(gtk.Widget, row),
            @intFromBool(hint == null and private(self).busy == .idle),
        );
        if (hint) |text| {
            adw.ActionRow.setSubtitle(row, text);
        } else {
            adw.ActionRow.setSubtitle(row, i18n._("Attach to the dsh web that uses ~/.dsh"));
        }
    }

    /// Starts a URL probe after the entry submitted a valid one.
    fn onUrlSubmitted(row: *adw.EntryRow, text: [*:0]const u8, data: ?*anyopaque) callconv(.c) void {
        _ = row;
        const self: *Self = @ptrCast(@alignCast(data.?));
        const value = std.mem.span(text);
        if (value.len == 0 or private(self).busy != .idle) return;
        const copy = allocator.dupeSentinel(u8, value, 0) catch {
            self.report(error.OutOfMemory, .manual);
            return;
        };
        self.begin(.manual);
        job.start(self.widget(), self, .{ .manual = copy }, &onOutcome, null);
    }

    /// Starts attaching to the default dsh web.
    fn onDefaultActivated(_: *adw.ActionRow, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (private(self).busy != .idle) return;
        self.begin(.user);
        job.start(self.widget(), self, .user, &onOutcome, null);
    }

    /// Starts the built-in runtime, installing it when it is missing.
    fn onBuiltinActivated(_: *adw.ActionRow, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (private(self).busy != .idle) return;
        self.begin(.builtin);
        job.start(self.widget(), self, .builtin, &onOutcome, &onProgress);
    }

    /// Updates the busy state and notifies the matching spinner property.
    fn setBusy(self: *Self, next: Busy) void {
        const data = private(self);
        const prev = data.busy;
        if (prev == next) return;
        data.busy = next;
        self.syncPrereq();
        const obj = C.as(self, gobject.Object);
        obj.notifyByPspec(busyParamSpec(prev));
        obj.notifyByPspec(busyParamSpec(next));
    }

    /// Returns the ParamSpec controlling the spinner for a busy mode.
    fn busyParamSpec(busy: Busy) *gobject.ParamSpec {
        return switch (busy) {
            .idle => properties.idle.impl.param_spec,
            .manual => properties.@"url-busy".impl.param_spec,
            .user => properties.@"default-busy".impl.param_spec,
            .builtin => properties.@"builtin-busy".impl.param_spec,
        };
    }

    /// Marks one attempt as running and shows its spinner.
    fn begin(self: *Self, busy: Busy) void {
        const data = private(self);
        std.debug.assert(data.busy == .idle);
        gtk.Widget.setVisible(C.templateChild(self, "launch_failure", gtk.Widget), 0);
        self.setBusy(busy);
        if (busy == .builtin) self.startPulse();
    }

    /// Stops the spinners and reports the outcome of the last attempt.
    fn onOutcome(data: ?*anyopaque, outcome: *const job.Outcome) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const busy = private(self).busy;
        self.stopPulse();
        switch (outcome.*) {
            .link => |link| self.finish(link, busy),
            .failed => |failure| {
                self.setBusy(.idle);
                self.report(failure, busy);
            },
        }
    }

    /// Stores the choice and hands the link to the window.
    fn finish(self: *Self, link: coordinator.Link, busy: Busy) void {
        const data = private(self);
        if (gtk.Widget.getRoot(self.widget()) == null) return;
        self.setBusy(.idle);
        if (busy == .manual) {
            if (data.url_row) |row| gtk.Editable.setText(gobject.ext.as(gtk.Editable, row), link.clean.?);
        }
        const payload = web.Load.fromLink(link) catch return self.report(error.OutOfMemory, busy);
        if (data.remember) {
            if (data.store) |store| {
                if (busy == .manual) {
                    _ = settings.Store.saveManual(link.clean.?);
                } else {
                    _ = store.writeMode(modeOf(busy));
                }
            }
        }
        signals.linked.impl.emit(self, null, .{payload}, null);
    }

    /// Shows why an attempt failed and marks the entry when it was manual.
    fn report(self: *Self, failure: coordinator.Failure, busy: Busy) void {
        if (busy == .manual) {
            if (private(self).url_row) |row| {
                _ = gtk.Widget.activateAction(gobject.ext.as(gtk.Widget, row), "url-entry.fail", null);
            }
        }
        self.showError(coordinator.failureText(failure));
    }

    /// Reports install progress and switches the bar between pulse and fill.
    fn onProgress(data: ?*anyopaque, progress: *const builtin_dsh.Progress) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const bar = private(self).builtin_progress orelse return;
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, bar), 1);
        gtk.ProgressBar.setText(bar, stageText(progress.stage));
        gtk.ProgressBar.setShowText(bar, 1);
        if (progress.fraction) |fraction| {
            gtk.ProgressBar.setFraction(bar, fraction);
        }
    }

    /// Maps an install stage to the text shown in the progress bar.
    fn stageText(stage: builtin_dsh.Progress.Stage) [:0]const u8 {
        return switch (stage) {
            .resolve => i18n._("Locating the Node.js release…"),
            .download => i18n._("Downloading Node.js…"),
            .extract => i18n._("Unpacking Node.js…"),
            .install => i18n._("Installing dsh…"),
            .finish => i18n._("Finishing the installation…"),
        };
    }

    /// Animates the progress bar while the install reports no fraction.
    fn startPulse(self: *Self) void {
        const data = private(self);
        const bar = data.builtin_progress orelse return;
        gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, bar), 1);
        gtk.ProgressBar.setShowText(bar, 1);
        gtk.ProgressBar.setText(bar, i18n._("Preparing the built-in dsh web…"));
        data.pulse = glib.timeoutAdd(pulse_interval, &onPulse, self);
    }

    /// Stops the progress animation and hides the bar.
    fn stopPulse(self: *Self) void {
        const data = private(self);
        if (data.pulse != 0) {
            _ = glib.Source.remove(data.pulse);
            data.pulse = 0;
        }
        if (data.builtin_progress) |bar| gtk.Widget.setVisible(gobject.ext.as(gtk.Widget, bar), 0);
    }

    /// Advances the progress animation.
    fn onPulse(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const bar = private(self).builtin_progress orelse return @intFromBool(glib.SOURCE_REMOVE);
        gtk.ProgressBar.pulse(bar);
        return @intFromBool(glib.SOURCE_CONTINUE);
    }

    /// Maps a running attempt to the mode that it stores.
    fn modeOf(busy: Busy) settings.Mode {
        return switch (busy) {
            .manual => .manual,
            .user => .user_dsh,
            .builtin => .builtin_dsh,
            .idle => .none,
        };
    }

    /// Releases the settings object, the timer, and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            self.stopPulse();
            const data = private(self);
            if (data.store) |store| {
                store.writeRemember(data.remember);
                gio.Settings.sync();
                store.deinit();
                allocator.destroy(store);
                data.store = null;
            }
            // AdwBin keeps a raw pointer to its child; clear it before the
            // template tears the child down so dispose cannot unparent twice.
            adw.Bin.setChild(C.as(self, adw.Bin), null);
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }

    /// Interval of the progress animation in milliseconds.
    const pulse_interval: c_uint = 80;
};
