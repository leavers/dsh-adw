# src

## 1. Overview

This directory contains the Zig sources, the Blueprint templates, and the minimal C ABI declaration for WebKitGTK. Read the root `AGENTS.md` first; this file covers only `src/`.

## 2. Layout

```text
src/
├── connect/
│   ├── builtin_dsh.zig    # private Node.js + dsh runtime, installer, server
│   ├── cookie.zig         # mints a dsh-auth cookie from the shared secret
│   ├── dsh_path.zig       # locates host dsh, checks shell launch, builds PATH
│   ├── probe.zig          # classifies a URL as dsh web, plain web, or offline
│   ├── url.zig            # http(s) URL validation and its unit test
│   └── user_dsh.zig       # finds, starts, and stops the user's dsh web
├── host/
│   ├── template.zig       # extern struct + GtkWidget template plumbing
│   ├── soup.zig           # libsoup 3 ABI used by the probe and the installer
│   └── webkit.zig         # WebKitGTK 6 ABI used by web_view.zig and shortcut_bridge.zig
├── npm/
│   ├── catalog.zig        # registry versions and npm lock validation
│   └── installer.zig      # isolated npm execution, budgets and cancellation
├── session/
│   ├── background.zig     # Flatpak Background portal hold and GNOME Background Apps listing
│   ├── coordinator.zig    # resolves the three connection modes into a link
│   ├── job.zig            # runs a connection attempt off the main loop
│   ├── load.zig           # tab navigation, closed-tab history and service identity
│   ├── monitor.zig        # bounded loopback probes shared by target
│   ├── tray.zig           # optional tray: StatusNotifierItem and DBusMenu
│   └── watch.zig          # binds tabs and active shares to service generations
├── share/
│   ├── address.zig        # shareable IPv4 addresses, ranked for a phone
│   ├── framing.zig        # HTTP/1.1 body framing and chunked scanner, pure
│   ├── http.zig           # head reading, request parsing, and the rewrite for the web view
│   ├── proxy.zig          # the share port range, its listener, the stop poke, and the forwarder
│   ├── qr.zig             # QR encoder: byte mode, level Q, version 6, mask 0
│   ├── qrcode.zig         # renders a QR matrix into a GdkTexture
│   ├── relay.zig          # zio runtime, token exchange, sessions, and rotation
│   ├── session.zig        # table of devices that redeemed a token
│   └── token.zig          # the rotating share token and its URL
├── shared/
│   ├── actions.zig        # small helper for registering GSimpleActions
│   ├── diagnostics.zig    # bounded, credential-redacted About diagnostics text
│   ├── i18n.zig           # gettext catalog binding and translation helper
│   ├── names.zig          # app id, resource paths, gettext domain
│   ├── permission_store.zig # per-origin / per-dsh-home permission persistence
│   └── settings.zig       # shared GSettings schema and startup values
├── ui/
│   ├── dsh-adw.gresource.xml # stable template and icon aliases, CSS paths
│   ├── dialogs/
│   │   ├── preferences/   # fonts, header bar, tray, startup and permissions
│   │   │   └── permission_row/ # saved permission and revoke action
│   │   └── share/         # sharing switch, network chooser, link and QR code
│   ├── shared.css         # status icon spacing
│   ├── style.css          # imports widget styles in cascade order
│   ├── widgets/
│   │   ├── theme_selector/ # color swatches for Chrome and the initial page
│   │   └── url_entry_row/ # validated address row for connections and preferences
│   └── window/
│       ├── chrome/        # toolbar view, tab row, banners, theme and zoom menu
│       ├── connect_content/ # connection form used by the initial page and tabs
│       ├── header_bar/    # window handle and controls with start, mid and end slots
│       ├── init_page/     # initial connection page and its menu
│       ├── new_tab_button/ # Chrome's new-tab button and recent addresses
│       ├── tabs.zig       # page subscriptions, selection, menus and tab history
│       ├── window.blp     # ViewStack, TabOverview, Chrome and TabView
│       └── window.zig     # startup stack, win.* actions and cross-window transfers
├── update/
│   ├── launch.zig         # authenticated startup and compatibility-matrix trial/fallback
│   ├── lease.zig          # advisory locks and descriptors inherited by dsh
│   ├── manager.zig        # matrix-driven check schedule, activation and preferences observers
│   ├── matrix.zig         # cached/embedded signed matrix and refresh
│   ├── matrix_verify.zig  # matrix schema, Ed25519 verification and channel helpers
│   ├── slot_id.zig        # persistent version and installation directory identity
│   └── slots.zig          # runtime leases, publication and crash recovery
├── web/
│   ├── context_menu.zig   # right-click menu: editing actions or copy-only
│   ├── page/
│   │   ├── compat_probe.zig # page-owned boot version probe and compatibility action
│   │   ├── connection.zig # tab connection state, snapshots and cookie matching
│   │   ├── matrix_compat.zig # manual URL compatibility warning for one navigation
│   │   ├── recovery.zig   # per-tab WebKit process responsiveness and termination alerts
│   │   └── web_view.zig   # WebKitGTK wrapper, view.* actions, title-changed signal
│   ├── permissions.zig    # WebKit permission requests, state queries, notifications
│   ├── shortcut_bridge.zig # dsh desktop shortcut bridge backed by GSettings
│   ├── shortcuts/         # injected shortcut protocol and module-loader bridge scripts
│   ├── web_fonts.zig      # applies font preferences to WebKitGTK
│   └── zoom.zig           # Chromium-compatible page zoom steps
├── AGENTS.md              # this file
├── application.zig        # Adw.Application, resources, command line, accels
└── main.zig               # process entry point
```

### 2.1 Where a file goes

- Keep the entry point and Application at the `src/` root and process-wide helpers in `shared/`. Application owns `session/tray.zig` and `ui/window/window.zig` checks its `active` flag.
- Keep connection primitives in `connect/`, connection jobs and coordination in `session/`, and the sharing relay in `share/`. Import `Load` from `session/load.zig`.
- Keep npm installation and validation shared by the built-in runtime and updater in `npm/`.
- Keep page navigation and compatibility checks in `web/page/` and lower-level WebKit helpers in `web/`. Import `Connection` from `web/page/connection.zig`.
- Each Window owns one `Tabs` in its private state. It lends template widgets to `Tabs`, receives values via `win.*` actions and stops subscriptions before releasing the template.
- Keep native window controls in `ui/window/` and dialogs in `ui/dialogs/`. Move a widget to `ui/widgets/` when a second scenario embeds it.
- Keep a widget’s Zig, Blueprint and optional CSS together under `ui/` (e.g. `ui/widgets/theme_selector/{theme_selector.zig,theme-selector.blp,theme_selector.css}`). Import styles from `ui/style.css` in cascade order.
- The build discovers `.blp` and `.css` recursively. Register each compiled `.ui` under `ui/<name>.ui` and each stylesheet by relative path in `ui/dsh-adw.gresource.xml`.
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
- **Declarative UI and i18n**: Put static widget trees in `src/ui/**/*.blp` with `translation-domain "dsh-adw";` and `_()` around user-visible strings (run `just i18n::update` after changes). Wrap final types such as `gtk.Overlay` in `adw.Bin` via `gtk.Buildable.add_child`. Expose state to Blueprint via registered `pub const properties` instead of holding redundant child handles.
- **Component boundaries**: Keep helper methods non-`pub` and communicate downward via `gtk.Widget.activateAction*` and upward via GObject signals or `win.*` / `app.*` actions. Do not store `*Window` in non-`Application` state, pass or return widget/component pointers across `pub fn` or signals (or custom component pointers in `defineProperty`), traverse the widget tree (`getFirstChild`, `getParent`, `getNextSibling`, `getAncestor`), or type an action-only child handle as a custom Zig component instead of `?*gtk.Widget`.
- **Lifetimes and XDG paths**: Never `.unref()` a `GVariant` consumed by `gtk.Widget.activateActionVariant`. Use `gobject.signalConnectObject` for singletons, register `gio.Resource` before chaining up in `Application.startup`, and resolve data/cache paths via `glib.getUserDataDir()` / `glib.getUserCacheDir()` instead of reading `$XDG_*` or `$HOME`.
