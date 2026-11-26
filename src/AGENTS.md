# src

## Overview

This directory contains the Zig sources, the Blueprint templates, and the minimal C ABI declaration for WebKitGTK. Read the root `AGENTS.md` first; this file covers only `src/`.

## Layout

```text
src/
├── connect/
│   ├── builtin_dsh.zig    # private Node.js + dsh runtime, installer, server
│   ├── cookie.zig         # mints a dsh-auth cookie from the shared secret
│   ├── coordinator.zig    # resolves the three connection modes into a link
│   ├── job.zig            # runs a connection attempt off the main loop
│   ├── probe.zig          # classifies a URL as dsh web, plain web, or offline
│   ├── settings.zig       # GSettings-backed default-mode and manual-url
│   ├── url.zig            # http(s) URL validation and its unit test
│   └── user_dsh.zig       # finds, starts, and stops the user's dsh web
├── host/
│   ├── template.zig       # extern struct + GtkWidget template plumbing
│   ├── soup.zig           # libsoup 3 ABI used by the probe and the installer
│   └── webkit.zig         # WebKitGTK 6 ABI used by web_view.zig
├── ui/
│   ├── chrome.blp         # overlay chrome, header revealer, popover, motion controller
│   ├── init-page.blp      # connection page: URL entry, two local modes, default switch
│   ├── style.css          # theme swatch styles
│   ├── theme-selector.blp # Adw.ToggleGroup with three color swatches
│   └── window.blp         # AdwViewStack: spinner page and web view page
├── AGENTS.md              # this file
├── actions.zig            # small helper for registering GSimpleActions
├── application.zig        # Adw.Application, resources, command line, accels
├── chrome.zig             # overlay chrome, header auto-hide, popover visibility
├── i18n.zig               # gettext catalog binding and translation helper
├── init_page.zig          # connection page; page.show-error action, linked signal
├── main.zig               # process entry point
├── names.zig              # app id, resource paths, gettext domain
├── theme_selector.zig     # theme popover content; activates app.color-scheme
├── web_view.zig           # WebKitGTK wrapper, view.* actions, title-changed signal
└── window.zig             # window state, win.* actions, connection flow
```

## GTK/GObject Coding Standards

### GObject Class Layout and Private State

Every custom widget or GObject subclass must be an `extern struct` whose first field is `parent_instance: Parent` (never append instance fields directly to the `extern struct`). Declare `Parent`, `Self`, a non-`pub` `Private` struct (with `pub var offset: c_int = 0;`), `const C = template.Common(Self, Private);`, a non-`pub` `const private = C.private;`, `getGObjectType`, `Class`, `widget`, and `dispose`. Match `Private` field names to template `id`s, and expose state to Blueprint bindings via `pub const properties` instead of caching redundant widget handles.

**Bad**

```zig
pub const Window = extern struct {
    parent_instance: adw.ApplicationWindow,
    web_view: ?*WebView = null, // breaks parent C ABI layout
};
```

**Good**

```zig
pub const Window = extern struct {
    parent_instance: Parent,
    pub const Parent = adw.ApplicationWindow;
    const Self = @This();

    const Private = struct {
        web_view: ?*WebView = null,
        disposed: bool = false,
        pub var offset: c_int = 0;
    };

    const C = template.Common(Self, Private);
    const private = C.private;

    pub const getGObjectType = C.defineClass("DshAdwWindow", &init, &.{});
    pub const Class = C.Class(classInit);
    pub const widget = C.widget;
};
```

### Declarative Blueprint Layouts and i18n

Keep static widget trees in `src/ui/*.blp`, declare `translation-domain "dsh-adw";` at the top of each template, and wrap user-visible strings in `_()` (run `just i18n-update` after changing strings). Only construct child widgets in Zig when they require construct-only properties or runtime parameters (such as `WebKit.NetworkSession`).

**Bad**

```zig
// Hand-building static widgets in Zig, or missing translation-domain / _() in .blp
const button = gtk.Button.newWithLabel("Reload");
gtk.Box.append(box, gobject.ext.as(gtk.Widget, button));
```

**Good**

```blueprint
using Gtk 4.0;
using Adw 1;

translation-domain "dsh-adw";

template $DshAdwWindow: Adw.ApplicationWindow {
  title: _("DeepSeek Harness");
  content: $DshAdwChrome {
    $DshAdwWebView web_view {}
  };
}
```

### Wrapping Final Types and Single-Child Containers

Final or opaque GTK types such as `gtk.Overlay` cannot be subclassed directly as `Parent`. Wrap them in `adw.Bin` and implement `gtk.Buildable.add_child` to forward template children into the inner container (see `src/chrome.zig`). When a custom widget wraps a single child without extra layout chrome, subclass `adw.Bin` and call `adw.Bin.setChild` directly instead of creating an empty `.blp` template with only a `gtk.Box` (see `src/web_view.zig`).

**Bad**

```zig
// Directly subclassing final type gtk.Overlay, or adding a dummy .blp with a single gtk.Box
pub const Chrome = extern struct {
    parent_instance: Parent,
    pub const Parent = gtk.Overlay;
};
```

**Good**

```zig
pub const Chrome = extern struct {
    parent_instance: Parent,
    pub const Parent = adw.Bin;
    pub const Implements = [_]type{gtk.Buildable};

    fn addChild(buildable: *gtk.Buildable, builder: *gtk.Builder, child: *gobject.Object, child_type: ?[*:0]const u8) callconv(.c) void {
        const self: *Self = @ptrCast(@alignCast(buildable));
        if (child_type == null) {
            if (gobject.ext.cast(gtk.Widget, child)) |w| {
                if (private(self).overlay) |overlay| return gtk.Overlay.setChild(overlay, w);
            }
        }
        parent_buildable.f_add_child.?(buildable, builder, child, child_type);
    }
};
```

### Construct Properties and Unified `init` Setup

Pass construct-time and GObject properties (such as `.application`, `.@"application-id"`, and `.flags`) to `gobject.ext.newInstance` instead of calling setters after construction. Register widget-owned actions, assemble runtime children, and connect to singletons inside `init` (`instanceInit`) so widgets behave identically whether instantiated from Blueprint or Zig.

**Bad**

```zig
pub fn create(app: *adw.Application) *Self {
    const self = C.newInstance();
    gtk.Window.setApplication(self.native(), gobject.ext.as(gtk.Application, app));
    self.registerActions(); // skipped when instantiated from .blp
    return self;
}
```

**Good**

```zig
pub fn new(app: *adw.Application) *Self {
    return gobject.ext.newInstance(Self, .{ .application = app });
}

fn init(self: *Self, _: *Class) callconv(.c) void {
    C.initInstance(self);
    self.registerActions();
}
```

### Component Boundaries via Actions and Signals

Actions are the public command interface of a component, and signals are its state-change notifications. Do not expose public methods for cross-component calls, and do not store a window pointer in any non-`Application` component's `Private`. Hold child pointers only to wire children, connect signals, or activate their actions.

**Bad**

```zig
// Calling imperative methods across widgets or mutating the window from a child
self.web_view.?.loadUri(uri);
self.window.?.setColorScheme(.force_dark);
```

**Good**

```zig
// Activate an action on the target widget/app, or emit a signal upward
_ = gtk.Widget.activateActionVariant(view.widget(), "view.load-uri", glib.Variant.newString(uri));
_ = gtk.Widget.activateActionVariant(self.widget(), "app.color-scheme", glib.Variant.newString("dark"));
signals.title_changed.impl.emit(self, null, .{title}, null);
```

### Action Scopes, PropertyAction, and State Sync

Register window actions with bare names on the window (`win.*`), app actions under `app.*`, and view actions via `GSimpleActionGroup` (`view.*`); install app-wide accelerators once in `Application.startup` with `gtk.Application.setAccelsForAction`. Use `gio.PropertyAction` to mirror a GObject property directly. Update stateful actions (like `app.color-scheme`) via `gio.SimpleAction.setState`, and have controls sync from the authoritative singleton (such as `adw.StyleManager.getDefault()`) in `init` and `notify::*` with a re-entrancy guard instead of hardcoding initial state in `.blp`.

**Bad**

```zig
// Hand-wrapping a property forwarder or binding global accels inside Window
actions.add(Self, self, map, .{ .name = "fullscreen", .callback = &onFullscreen });
gtk.Application.setAccelsForAction(app, "win.reload", &reload_accels);
```

**Good**

```zig
const fullscreen = gio.PropertyAction.new("fullscreen", @ptrCast(@alignCast(self)), "fullscreened");
map.addAction(gobject.ext.as(gio.Action, fullscreen));
fullscreen.unref();

// Sync from the authoritative singleton in init, and guard against no-op changes in onActiveName
```

### Reference Counting and GVariant / GObject Ownership

`gtk.Widget.activateActionVariant` consumes the floating `GVariant` passed to it; never call `.unref()` on it afterward. Prefer `glib.VariantType.checked` (via `actions.Def.parameter_type`) over `glib.VariantType.new`, which heap-allocates and leaks unless freed. Unref `gio.SimpleAction`, `gio.SimpleActionGroup`, `gio.PropertyAction`, and construct-only `WebKit.NetworkSession` once ownership is transferred; unref `gio.Resource` with `resource.unref()`.

**Bad**

```zig
const value = glib.Variant.newString(uri);
_ = gtk.Widget.activateActionVariant(self.widget(), "view.load-uri", value);
value.unref(); // already consumed; double-free triggers a critical / UAF
```

**Good**

```zig
const session = webkit.webkit_network_session_new(data_dir, cache_dir);
const object = gobject.Object.new(webkit.webkit_web_view_get_type(), "network-session", session, @as(?[*:0]const u8, null));
gobject.Object.unref(@ptrCast(@alignCast(session)));

_ = gtk.Widget.activateActionVariant(self.widget(), "view.load-uri", glib.Variant.newString(uri));
```

### Lifecycle, Startup Order, and Dispose Cleanup

In `Application.startup`, register `gio.Resource` before chaining up to the parent `startup` so GTK loads icons and `style.css` automatically (remote instances skip `startup` and must not own an unregistered resource). Perform all cleanup in `dispose` (via `C.beginDispose` / `C.dispose`), connect to singletons with `gobject.signalConnectObject`, and query `gtk.Application.getActiveWindow` instead of caching a window pointer in `Application.Private`.

**Bad**

```zig
// Registering resources after parent startup, or retaining a raw pointer via signalConnectData
gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));
_ = self.prepareResources();
_ = gobject.signalConnectData(@ptrCast(@alignCast(adw.StyleManager.getDefault())), "notify::color-scheme", @ptrCast(&onChanged), self, null, .{});
```

**Good**

```zig
_ = self.prepareResources() catch {};
gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));

_ = gobject.signalConnectObject(@ptrCast(@alignCast(adw.StyleManager.getDefault())), "notify::color-scheme", @ptrCast(&onChanged), @ptrCast(@alignCast(self)), .{});
const window = gtk.Application.getActiveWindow(gobject.ext.as(gtk.Application, self)) orelse Window.new(self.native()).native();
```

### Standard XDG Data and Cache Directories

Resolve persistent data and cache directories through `glib.getUserDataDir()` (joined with `dsh-adw/data`) and `glib.getUserCacheDir()` (joined with `dsh-adw`), and create them with `glib.mkdirWithParents(..., 0o700)`. Never read `$XDG_*` or `$HOME` environment variables manually.

**Bad**

```zig
const base = std.posix.getenv("XDG_DATA_HOME") orelse "/tmp";
const data_dir = try std.fmt.allocPrintSentinel(allocator, "{s}/dsh-adw/data", .{base}, 0);
```

**Good**

```zig
const data_dir = try ensureSubdir(glib.getUserDataDir(), "dsh-adw/data");
defer allocator.free(data_dir);
if (glib.mkdirWithParents(path, 0o700) != 0) return error.DirectoryCreateFailed;
```
