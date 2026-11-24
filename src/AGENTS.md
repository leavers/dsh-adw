# src

## Overview

This directory contains the Zig sources, the Blueprint templates, and the minimal C ABI declaration for WebKitGTK. Read the root `AGENTS.md` first; this file covers only `src/`.

## Layout

```text
src/
├── host/
│   ├── template.zig       # extern struct + GtkWidget template plumbing
│   └── webkit.zig         # WebKitGTK 6 ABI used by web_view.zig
├── ui/
│   ├── style.css          # theme swatch styles
│   ├── theme-selector.blp # Adw.ToggleGroup with three color swatches
│   ├── web-view.blp       # empty Gtk.Box that hosts the WebKit view
│   └── window.blp         # window chrome, header revealer, popover
├── AGENTS.md              # this file
├── actions.zig            # small helper for registering GSimpleActions
├── application.zig        # Adw.Application, resources, command line, window lifecycle
├── i18n.zig               # gettext catalog binding and translation helper
├── main.zig               # process entry point
├── names.zig              # app id, resource paths, gettext domain, default URL
├── theme_selector.zig     # theme popover content; activates app.color-scheme
├── url.zig                # http(s) URL validation and its unit test
├── web_view.zig           # WebKitGTK wrapper, view.* actions, title-changed signal
└── window.zig             # window state, win.* actions, header auto-hide
```

## GTK/GObject style

Use the GTK/GObject ownership model instead of a plain object graph.

- A class is an `extern struct` with `parent_instance: Parent`, `Parent`, `Self`, `getGObjectType`, `Class`, `state`, `widget`, and `dispose`. `host/template.zig` supplies the class, initializer, state accessor, and widget cast; use `template.Methods(Self).state` and `template.Methods(Self).widget` instead of repeating those bodies.
- Per-instance data lives in the private `State` block. Do not add fields to the `extern struct`; its layout must match the parent class.
- Static layout belongs in Blueprint. Build widgets in Zig only when the widget needs a construct-only property or runtime data, as `web_view.zig` does for `WebKit.NetworkSession`.
- User-visible Blueprint strings use `_()` and every template declares `translation-domain "dsh-adw";`. Update `po/native/` with `just i18n-update` after changing one.
- Bind template children with `gtk.ext.impl_helpers.bindTemplateChildPrivate`; the `State` field name must match the template id.
- Actions are the public verbs of a widget. Signals are its notifications. Do not add a public method just so another widget can call it.
- Actions registered on a window are addressed as `win.*`; register the bare name (`reload`) and use the prefix in Blueprint and accels. Application actions use `app.*`. View actions are exported through the view's `GSimpleActionGroup` under `view.*`.
- When one widget needs another to act, activate an action on the other widget or on the application. When one widget needs to report a change, emit a signal and let the consumer decide what to do.
- Do not call a public method on another custom widget to change its UI. Holding a pointer for wiring is fine: append the child, connect its signal, or activate its action. Store a template child only when you need to configure its own properties, add a controller, or present it.

## Examples

Loading a URL from the window:

```zig
// Bad: if the view exposed loadUri(), the window would reach into it.
self.web_view.?.loadUri(uri);

// Good: the view owns the action; the window only activates it.
gtk.Widget.activateActionVariant(
    gobject.ext.as(gtk.Widget, self.web_view.?),
    "view.load-uri",
    glib.Variant.newString(uri),
);
```

Changing the color scheme from the theme selector:

```zig
// Bad: the selector stores the window and changes its style manager.
self.window.?.setColorScheme(.force_dark);

// Good: the selector activates the application action.
gtk.Widget.activateAction(self.widget(), "app.color-scheme", "s", "dark");
```

Reporting the page title from the view:

```zig
// Bad: the view knows about the window and calls its setter.
self.window.?.setTitle(title);

// Good: the view emits its own signal; the window connects to it.
WebView.signals.title_changed.impl.emit(self, null, .{title}, null);
```

Adding a new action:

```zig
const defs = [_]actions.Def(Self){
    .{ .name = "reload", .callback = onReload },
};

// In class or instance setup:
for (defs) |def| actions.add(Self, self, action_map, def);
```

## Memory and lifetime

- `gtk.Widget.activateActionVariant` consumes the `GVariant`. Do not call `unref` on it afterwards.
- `gio.SimpleAction` is a GObject: unref it after adding it to an action map. `gio.Resource` is not: unref it with `resource.unref()`.
- Register the gresource in `startup`, not in `create`. A remote application instance does not run `startup`, so it must not own a resource it never registered.
- Disconnect or release controllers, signal handlers, and resources in `dispose` or in the window's `destroy` handler. The window emits `closed`; the application clears its window pointer from that signal.
- WebKit's `network-session` is construct-only. Create the view with `gobject.Object.new(webkit_web_view_get_type(), "network-session", session, null)` and drop the session reference after construction.

## Validation

Run `just build` after changing Zig or Blueprint files. Run `just format` to format the tree, `just code-health check` for structure and documentation, and `just i18n-check` after changing a translated string. Run `zig build test` for `url.zig`. Use `G_DEBUG=fatal-criticals` when exercising the app so a GLib critical fails the run instead of scrolling past.
