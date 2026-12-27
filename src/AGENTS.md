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
│   ├── dsh_path.zig       # locates host dsh, checks shell launch, builds PATH
│   ├── init_page.zig      # connection page; page.show-error action, linked signal
│   ├── job.zig            # runs a connection attempt off the main loop
│   ├── probe.zig          # classifies a URL as dsh web, plain web, or offline
│   ├── url.zig            # http(s) URL validation and its unit test
│   └── user_dsh.zig       # finds, starts, and stops the user's dsh web
├── host/
│   ├── template.zig       # extern struct + GtkWidget template plumbing
│   ├── soup.zig           # libsoup 3 ABI used by the probe and the installer
│   └── webkit.zig         # WebKitGTK 6 ABI used by web_view.zig and shortcut_bridge.zig
├── preferences/
│   ├── dialog.zig         # font, header-bar, tray, startup, and permission controls
│   ├── permission_row.zig # one saved permission row with revoke button
│   └── settings.zig       # shared GSettings schema and startup values; copies a
│                          # stale installed schema over itself on start
├── session/
│   ├── background.zig     # Flatpak Background portal hold and GNOME Background Apps listing
│   ├── connection.zig     # pure connection state transitions, snapshots, cookie matching
│   ├── load.zig           # tab navigation, closed-tab history and service identity
│   ├── monitor.zig        # bounded loopback probes shared by target
│   └── watch.zig          # binds tabs and active shares to service generations
├── share/
│   ├── address.zig        # shareable IPv4 addresses, ranked for a phone
│   ├── dialog.zig         # the share switch, the link, and the QR code
│   ├── framing.zig        # HTTP/1.1 body framing and chunked scanner, pure
│   ├── http.zig           # head reading, request parsing, and the rewrite for the web view
│   ├── proxy.zig          # the share port range, its listener, the stop poke, and the forwarder
│   ├── qr.zig             # QR encoder: byte mode, level Q, version 6, mask 0
│   ├── qrcode.zig         # renders a QR matrix into a GdkTexture
│   ├── relay.zig          # zio runtime, token exchange, sessions, and rotation
│   ├── session.zig        # table of devices that redeemed a token
│   └── token.zig          # the rotating share token and its URL
├── ui/
│   ├── chrome.blp         # toolbar view: header bar, tab row, compatibility banner, theme/zoom menu
│   ├── header-bar.blp     # header bar: window handle, three slots, window controls
│   ├── init-page.blp      # connection controls and their independent menu
│   ├── permission-row.blp # row showing one remembered permission and revoke action
│   ├── preferences-dialog.blp # one modal page for fonts, header bar, tray, startup, permissions
│   ├── share-dialog.blp   # toggle, network chooser, link row, and QR code
│   ├── style.css          # custom styles for theme swatches, validation rows, and tab bar
│   ├── theme-selector.blp # Adw.ToggleGroup with three color swatches
│   ├── url-entry-row.blp  # address row with its connect button and status icon
│   └── window.blp         # AdwViewStack: spinner page and web view page
├── update/
│   ├── catalog.zig        # registry versions and npm lock validation
│   ├── installer.zig      # isolated npm execution, budgets and cancellation
│   ├── launch.zig         # authenticated startup and compatibility-matrix trial/fallback
│   ├── lease.zig          # advisory locks and descriptors inherited by dsh
│   ├── manager.zig        # matrix-driven check schedule, activation and preferences observers
│   ├── matrix.zig         # cached/embedded signed matrix and refresh
│   ├── matrix_compat.zig  # row lookup and allowed-channel version selection
│   ├── matrix_verify.zig  # matrix schema, Ed25519 verification and channel helpers
│   ├── slot_id.zig        # persistent version and installation directory identity
│   └── slots.zig          # runtime leases, publication and crash recovery
├── web/
│   ├── chrome.zig         # toolbar view, tab-view property, auto-hide, popover
│   ├── context_menu.zig   # right-click menu: editing actions or copy-only
│   ├── header_bar.zig     # headerbar CSS node with `[start]`/`[mid]`/`[end]` slots
│   ├── permission_store.zig # per-origin / per-dsh-home permission persistence
│   ├── permissions.zig    # WebKit permission requests, state queries, notifications
│   ├── shortcut_bridge.zig # dsh desktop shortcut bridge backed by GSettings
│   ├── shortcuts/         # injected shortcut protocol and module-loader bridge scripts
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
- When a file moves, update every `@import` (they are relative), the `src/` tree in this file, and any line reference in `po/native/*.po` that `just i18n::update` reports.

- Keep process ownership, subscriptions and update notifications on the GTK main loop. Workers return owned results. A tab can outlive its server, so check its target and generation before reconnecting it.
- Only the native built-in runtime uses `runtime-updates/`. Preserve the baseline `runtime/` and `dsh-home/` when cleaning candidates. Keep the Flatpak runtime read-only.
- Automatic built-in dsh updates follow the signed matrix in `data/compact/matrix.json` (`schema: 1`, `transpose` + half-open SemVer selectors with `!` exclusions, normalized to client rows and filtered by `update-channel`); local update checks never run smoke tests. Keep `pub const public_key_b64` in `src/update/matrix_verify.zig` equal to `data/compact/public_key.b64`.

### 2.2 The share relay

- `relay.zig` runs its zio runtime on the thread `start` spawned, one task per connection. Never touch widgets from a task: hand work to the main loop with `glib.idleAddOnce`. Blocking the runtime blocks every visitor, so wait with a `zio.Timeout`, not a sleep loop.
- One visitor connection carries HTTP/1.1 keep-alive (5 s idle timeout): the loop in `serve` reads a head, forwards it, and reads again until the connection ends — the visitor or `dsh web` says `close`, the server does not take an upgrade, a body cannot be framed or finishes badly, or bytes arrive past the request that was forwarded. Framing decisions live in `framing.zig` and stay pure so they are tested without sockets. The forwarder and the tunnel live in `proxy.zig` and see the relay only as a `Target`, so they hold no relay state.
- `stop` sets `Relay.stopping` and pokes the listener with one loopback connection, so the accept loop returns on its own instead of being woken from outside the runtime; `Group.cancel` then cancels every task before the relay is freed. Keep it that way: a task outliving `stop` is a use-after-free. An upgraded connection is the exception that proves the rule: its two pumps own both sockets and close them when the last one ends.

## 3. GTK/GObject Coding Standards

Run `just check::health check gtk-rules` to verify Zig and Blueprint changes against these rules.

- **Class layout and template plumbing**: Every GObject subclass must be an `extern struct` with `parent_instance: Parent` at offset 0, non-`pub` `Private` (with `pub var offset: c_int = 0;`), `const C = template.Common(Self, Private);`, non-`pub` `const private = C.private;`, and `dispose` implemented in `classInit`. Use `gobject.ext.newInstance` for construct properties and initialize actions/signals/runtime children in `init`.
- **Declarative UI and i18n**: Put static widget trees in `src/ui/*.blp` with `translation-domain "dsh-adw";` and `_()` around user-visible strings (run `just i18n::update` after changes). Wrap final types such as `gtk.Overlay` in `adw.Bin` via `gtk.Buildable.add_child`. Expose state to Blueprint via registered `pub const properties` instead of holding redundant child handles.
- **Component boundaries**: Keep helper methods non-`pub` and communicate downward via `gtk.Widget.activateAction*` and upward via GObject signals or `win.*` / `app.*` actions. Do not store `*Window` in non-`Application` state, pass or return widget/component pointers across `pub fn` or signals (or custom component pointers in `defineProperty`), traverse the widget tree (`getFirstChild`, `getParent`, `getNextSibling`, `getAncestor`), or type an action-only child handle as a custom Zig component instead of `?*gtk.Widget`.
- **Lifetimes and XDG paths**: Never `.unref()` a `GVariant` consumed by `gtk.Widget.activateActionVariant`. Use `gobject.signalConnectObject` for singletons, register `gio.Resource` before chaining up in `Application.startup`, and resolve data/cache paths via `glib.getUserDataDir()` / `glib.getUserCacheDir()` instead of reading `$XDG_*` or `$HOME`.
