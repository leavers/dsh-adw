# src

## 1. Overview

This directory contains the Zig sources, the Blueprint templates, and the minimal C ABI declaration for WebKitGTK. Read the root `AGENTS.md` first; this file covers only `src/`.

## 2. Layout

```text
src/
├── connect/
│   ├── builtin_dsh.zig    # private Node.js + dsh runtime, installer, server
│   ├── cookie.zig         # mints a dsh-auth cookie from the shared secret
│   ├── coordinator.zig    # resolves the three connection modes into a link
│   ├── init_page.zig      # connection page; page.show-error action, linked signal
│   ├── job.zig            # runs a connection attempt off the main loop
│   ├── probe.zig          # classifies a URL as dsh web, plain web, or offline
│   ├── url.zig            # http(s) URL validation and its unit test
│   └── user_dsh.zig       # finds, starts, and stops the user's dsh web
├── host/
│   ├── template.zig       # extern struct + GtkWidget template plumbing
│   ├── soup.zig           # libsoup 3 ABI used by the probe and the installer
│   └── webkit.zig         # WebKitGTK 6 ABI used by web_view.zig
├── preferences/
│   ├── dialog.zig         # font, header-bar, tray, and startup controls
│   └── settings.zig       # shared GSettings schema and startup values; copies a
│                          # stale installed schema over itself on start
├── share/
│   ├── address.zig        # shareable IPv4 addresses, ranked for a phone
│   ├── dialog.zig         # the share switch, the link, and the QR code
│   ├── http.zig           # request parsing and the rewrite for the web view
│   ├── qr.zig             # QR encoder: byte mode, level Q, version 6, mask 0
│   ├── qrcode.zig         # renders a QR matrix into a GdkTexture
│   ├── relay.zig          # listener, token exchange, and the TCP forwarder
│   ├── session.zig        # table of devices that redeemed a token
│   └── token.zig          # the rotating share token and its URL
├── ui/
│   ├── chrome.blp         # toolbar view: header bar, tab row, theme/zoom menu
│   ├── header-bar.blp     # header bar: window handle, three slots, window controls
│   ├── init-page.blp      # connection controls and their independent menu
│   ├── preferences-dialog.blp # one modal page for fonts, header bar, tray, startup
│   ├── share-dialog.blp   # toggle, network chooser, link row, and QR code
│   ├── style.css          # theme swatch styles
│   ├── theme-selector.blp # Adw.ToggleGroup with three color swatches
│   ├── url-entry-row.blp  # address row with its connect button and status icon
│   └── window.blp         # AdwViewStack: spinner page and web view page
├── web/
│   ├── chrome.zig         # toolbar view, tab-bar landing zone, auto-hide, popover
│   ├── context_menu.zig   # right-click menu: editing actions or copy-only
│   ├── header_bar.zig     # headerbar CSS node with `[start]`/`[mid]`/`[end]` slots
│   ├── shortcuts_dialog.zig # Adw.ShortcutsDialog built from action names
│   ├── web_fonts.zig      # applies font preferences to WebKitGTK
│   ├── web_view.zig       # WebKitGTK wrapper, view.* actions, title-changed signal
│   └── zoom.zig           # Chromium-compatible page zoom steps
├── widgets/
│   ├── theme_selector.zig # theme popover content; activates app.color-scheme
│   └── url_entry_row.zig  # address entry with validation, connect, and status icons
├── AGENTS.md              # this file
├── actions.zig            # small helper for registering GSimpleActions
├── application.zig        # Adw.Application, resources, command line, accels
├── i18n.zig               # gettext catalog binding and translation helper
├── main.zig               # process entry point
├── names.zig              # app id, resource paths, gettext domain
├── tray.zig               # optional tray: StatusNotifierItem and DBusMenu
└── window.zig             # window state, win.* actions, connection flow
```

### 2.1 Where a file goes

- The `src/` top level holds only `application.zig`, `window.zig`, `main.zig`, and global declarations shared across features: `actions.zig`, `i18n.zig`, `names.zig`, and `tray.zig`. The tray is one process-wide object: `application.zig` owns it, `window.zig` consults its `active` flag.
- Add a new subdirectory for a new scenario; do not grow an existing one past its own concern. `connect/` owns every way of reaching a `dsh web` and the page that drives them, `web/` owns the browser surface and its chrome, `preferences/` owns settings and their dialog, `share/` owns the relay that lends the local web view to another device, `widgets/` owns reusable custom widgets that two or more scenarios embed.
- A widget belongs in `widgets/` only once a second scenario embeds it. A widget that a single scenario owns stays next to that scenario.
- Keep Blueprint files together in `ui/` and name them after the class they build (`src/widgets/theme_selector.zig` ↔ `src/ui/theme-selector.blp`). Register a new template in `blueprint_names` in `build.zig`.
- When a file moves, update every `@import` (they are relative), the `src/` tree in this file, and any line reference in `po/native/*.po` that `just i18n-update` reports.

## 3. GTK/GObject Coding Standards

Run `just code-health gtk-rules` to verify Zig and Blueprint changes against these rules. See [the GTK rules guide](../scripts/code-health/docs/gtk-rules.md) for rule details, error fixes, and code examples.

- **Class layout and template plumbing**: Every GObject subclass must be an `extern struct` with `parent_instance: Parent` at offset 0, non-`pub` `Private` (with `pub var offset: c_int = 0;`), `const C = template.Common(Self, Private);`, non-`pub` `const private = C.private;`, and `dispose` implemented in `classInit`. Use `gobject.ext.newInstance` for construct properties and initialize actions/signals/runtime children in `init`.
- **Declarative UI and i18n**: Put static widget trees in `src/ui/*.blp` with `translation-domain "dsh-adw";` and `_()` around user-visible strings (run `just i18n-update` after changes). Wrap final types such as `gtk.Overlay` in `adw.Bin` via `gtk.Buildable.add_child`. Expose state to Blueprint via registered `pub const properties` instead of holding redundant child handles.
- **Component boundaries**: Keep helper methods non-`pub` and communicate downward via `gtk.Widget.activateAction*` and upward via GObject signals or `win.*` / `app.*` actions. Do not store `*Window` in non-`Application` state, pass or return widget/component pointers across `pub fn` / signals / properties, traverse the widget tree (`getFirstChild`, `getParent`, `getNextSibling`, `getAncestor`), or type an action-only child handle as a custom Zig component instead of `?*gtk.Widget`.
- **Lifetimes and XDG paths**: Never `.unref()` a `GVariant` consumed by `gtk.Widget.activateActionVariant`. Use `gobject.signalConnectObject` for singletons, register `gio.Resource` before chaining up in `Application.startup`, and resolve data/cache paths via `glib.getUserDataDir()` / `glib.getUserCacheDir()` instead of reading `$XDG_*` or `$HOME`.
