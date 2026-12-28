//! Startup connection page. The controls live in `ConnectContent` so a tab can
//! show the same chooser when the user asks for "Other".
const adw = @import("adw");
const gio = @import("gio");
const glib = @import("glib");
const gobject = @import("gobject");
const gtk = @import("gtk");
const connect_content = @import("../connect_content/connect_content.zig");
const ConnectContent = connect_content.ConnectContent;
const LinkedSignal = connect_content.LinkedSignal;
const actions = @import("../../../shared/actions.zig");
const template = @import("../../../host/template.zig");

/// Setup page embedding the connection chooser inside a header bar.
pub const InitPage = extern struct {
    /// Embedded parent instance required at offset 0 for GObject subclassing.
    parent_instance: Parent,

    /// Base GObject class (`Adw.Bin`).
    pub const Parent = adw.Bin;

    /// Alias for this subclass type.
    const Self = @This();

    /// Per-instance private state registered with GType.
    const Private = struct {
        /// Guard preventing duplicate cleanup during GObject disposal.
        disposed: bool = false,

        /// Byte offset populated by GObject for private instance data lookup.
        pub var offset: c_int = 0;
    };

    /// Shared GObject class and instance plumbing.
    const C = template.Common(Self, Private);

    /// Registers and returns the `dsh-adw-init-page` GType.
    pub const getGObjectType = C.defineClass("dsh-adw-init-page", &init, &.{});

    /// GObject class struct generated for `InitPage`.
    pub const Class = C.Class(classInit);

    /// Custom GObject signals emitted by `InitPage`.
    pub const signals = struct {
        /// Carries a resolved connection to the window's new tab.
        pub const linked = LinkedSignal(Self);
    };

    /// Loads the template and forwards the embedded chooser's signal.
    fn classInit(class_pointer: *anyopaque) callconv(.c) void {
        _ = ConnectContent.getGObjectType();
        const class: *Class = @ptrCast(@alignCast(class_pointer));
        class.setTemplate("/ui/init-page.ui");
        class.bindTemplateChild("connect_content");
        signals.linked.register();
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    /// Casts this instance to its `Gtk.Widget` base type.
    pub const widget = C.widget;

    /// Initializes the template, registers the page action, and forwards `linked`.
    fn init(self: *Self, _: *Class) callconv(.c) void {
        C.initInstance(self);
        self.registerActions();
        const content = C.templateChild(self, "connect_content", ConnectContent);
        _ = ConnectContent.signals.linked.connect(content, *Self, &onContentLinked, self, .{});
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
            .callback = &forwardShowError,
            .parameter_type = "s",
        });
        gtk.Widget.insertActionGroup(self.widget(), "page", gobject.ext.as(gio.ActionGroup, group));
        gobject.Object.unref(@ptrCast(@alignCast(group)));
    }

    /// Forwards a failure message to the embedded connection controls.
    fn forwardShowError(_: *gio.SimpleAction, parameter: ?*glib.Variant, data: ?*anyopaque) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const content = C.templateChild(self, "connect_content", ConnectContent);
        _ = gtk.Widget.activateActionVariant(content.widget(), "page.show-error", parameter);
    }

    /// Re-emits the chooser's resolved link for the window.
    fn onContentLinked(_: *ConnectContent, payload: *glib.Variant, self: *Self) callconv(.c) void {
        signals.linked.emit(self, null, .{payload}, null);
    }

    /// Disposes template children and chains to the parent.
    fn dispose(self: *Self) callconv(.c) void {
        if (C.beginDispose(self)) {
            // AdwBin keeps a raw pointer to its child; clear it before the
            // template tears the child down so dispose cannot unparent twice.
            adw.Bin.setChild(C.as(self, adw.Bin), null);
            C.disposeTemplate(self);
        }
        C.chainDispose(self);
    }
};
