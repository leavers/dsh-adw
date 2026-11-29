# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Requirements

- Zig 0.17.1
- GTK 4, libadwaita, WebKitGTK 6
- `blueprint-compiler`, `glib-compile-resources`
- `just`, `uv` for the worktree helpers

## Build

```sh
just build
./zig-out/bin/dsh-adw [URL]
```

`URL` must be `http://` or `https://`; without one the client opens
`http://127.0.0.1:3081/`. A second invocation hands its URL to the existing
window.

## Layout

- `src/*.zig` — application, window, WebView and theme selector classes
- `src/ui/*.blp` — UI templates compiled into the gresource
- `src/host/` — template plumbing and minimal WebKitGTK ABI

## Worktrees

```sh
just worktree-add feat/my-change
just worktree-switch
just worktree-remove feat/my-change
```

Worktrees live under `../.worktrees/dsh-adw`.
