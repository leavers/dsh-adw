# dsh-adw

Linux-only GTK4/libadwaita client for DeepSeek Harness.

## Architecture

- `src/application.zig` owns the `Adw.Application` and the window lifecycle.
- `src/window.zig` owns the window chrome and translates `win.*` actions.
- `src/web_view.zig` wraps WebKitGTK and exposes `view.*` actions plus a
  `title-changed` signal.
- `src/theme_selector.zig` only emits `app.color-scheme`; it has no public API.
- `src/ui/*.blp` declares UI. Do not build widget trees in Zig when a template
  can express it.
- Classes use `extern struct` plus `host/template.zig`; state lives in the
  private `State` block.
- Cross-widget communication uses GActions and GSignals. Do not hold a pointer
  to another custom widget and call its methods.

## Constraints

- No `src/platform/` split; this project only targets Linux.
- Data lives in `$XDG_DATA_HOME/dsh-adw/{data,cache}`.
- The tray is out of scope. The planned GTK4 StatusNotifierItem work is tracked
  in the task database.
- Keep the gobject dependency pinned to the version in `build.zig.zon`.

## Commands

```sh
just build
zig build test
```
