# flatpak

## 1. Overview

The Flatpak manifest and the npm sources that let its build run offline. Read the root `AGENTS.md` first; this file covers only `flatpak/`. Nothing here is submitted to Flathub yet.

```text
flatpak/
├── io.github.leavers.dsh-adw.yml  # the manifest: runtime, finish-args, modules
├── package.json                    # the dsh dependency the image bundles
├── package-lock.json               # its lock; the generator reads this
├── node-sources.json               # generated offline sources for `npm ci`
└── AGENTS.md                       # this file
```

## 2. Manifest rules

- The image builds from `org.gnome.Platform//51` and bundles every build and run dependency: Node.js, dsh, and pnpm all end up under `/app`. There is no network access during the build.
- `.github/workflows/release-verify.yml` builds and tests this manifest in CI.
- The image ships Node.js and dsh under `/app/lib/dsh-adw/runtime`, so the code must keep the download path working for the plain tarball.
- `-Dflatpak=true` is set only by this manifest and decides two facts at compile time: the sandbox hides the host `dsh`, and the image ships a runtime. `just check::static` compiles that branch.
- The image pins `dsh`: upgrading it means a new release of the application. The data directory holds only `dsh-home`, the user's own state, and never a runtime copy that could shadow `/app`.
- `dsh` therefore has two version numbers: this `package.json` and `dsh_version` in `src/connect/builtin_dsh.zig`. `just check::static` fails when they disagree, so change both in the same commit.
- `node_modules` is trimmed before it is copied into `/app`: source maps, markdown, non-declaration TypeScript and the packages' own `test`/`docs` directories go, about 400 MB of the 640 MB. They are reachable only through the `source` export condition, which Node never selects. Keep the `*.d.ts` files and the licence files; dropping the `libreoffice-kit-wasm` assets breaks office previews, so leave them.
- The manifest grants `--share=ipc` alongside `--socket=fallback-x11` so X11-only desktops can use XShm; Wayland sessions do not expose the X11 socket.
- The manifest grants exactly one host path, `--filesystem=~/.dsh`, read-write: dsh keeps its sessions and credentials there and the sandbox gets no other host-home path. Never widen it to `home`, `host`, or another directory. A user who revokes the grant in Flatseal loses "Open the Default dsh web" again, and the settings dialog then points at Flatseal.
- Once `~/.dsh` is granted, the image's own runtime runs against the host directory on the first free port from 13080 upward — never 3080, which is `dsh web`'s own default and often taken.
- The sandbox cannot see host processes through `/proc`. Record only the verified loopback port in `$XDG_CACHE_HOME/dsh-adw/default-dsh.log`. Recheck it before trying 3080. Legacy logs supply only the port. Never reuse a launch token or take ownership of a discovered process.

## 3. Regenerating sources

`flatpak/node-sources.json` must be regenerated after any change to the dsh version in `package.json`:

```sh
uv tool install flatpak-node-generator
flatpak-node-generator npm -o flatpak/node-sources.json flatpak/package-lock.json
```

`flatpak/package.json` must keep a `name` field or the generator fails.

## 4. Building

Build from `flatpak/` with the builder app. It only maps the system installation, so `FLATPAK_USER_DIR` must be exported inside the same shell as `flatpak-builder`, or the build fails with `org.gnome.Sdk/x86_64/51 not installed`.

```sh
flatpak run --env=FLATPAK_BINARY=flatpak --command=sh org.flatpak.Builder -c "export FLATPAK_USER_DIR=~/.local/share/flatpak && cd $PWD && flatpak-builder --user --install --force-clean build-dir io.github.leavers.dsh-adw.yml"
```

`FLATPAK_BINARY` must be the bare name `flatpak`, never a path. libflatpak writes it into the exported `.desktop` and launcher script, and without it the builder substitutes its own `/app/bin/flatpak`, which no host resolves: GLib then drops the entry, and because a desktop ID in a higher-priority directory masks the same ID below, the distro package's entry disappears with it. A path would work on common distributions but pins a `/nix/store` path on NixOS that dies at the next flatpak upgrade. The bare name also resolves through `PATH` there.

`just app::run --target flatpak` is the development entry point. When `io.github.leavers.dsh-adw` is user-installed against the manifest's runtime version and `org.flatpak.Builder` runs against `org.gnome.Sdk//<runtime-version>` with the `ziglang` and `node26` extensions, it compiles incrementally with `zig build -Dflatpak=true` inside that SDK sandbox into `<repo>/.zig-cache/flatpak-dev/install` (global Zig cache under `$XDG_CACHE_HOME/dsh-adw/zig-flatpak/global`) and launches the fresh binary inside the installed app's sandbox, borrowing `/app/lib/dsh-adw/runtime`, the portal identity, and the session-bus permissions from the installed image. Otherwise — first run, runtime version mismatch, missing prerequisites, or `--offline` — it runs the full `flatpak-builder --user --install --force-clean` install above and removes `flatpak/build-dir` afterwards; `--offline` adds `--disable-download`. A failed incremental build returns non-zero without falling back. Before launching either path it stops any instance holding the `io.github.leavers.dsh-adw` app id — killing the Flatpak sandbox, or terminating a native `dsh-adw` that owns the session-bus name (which `flatpak kill` cannot reach) — because a same-app-id GApplication forwards its command line to the old instance and exits.

After a manual `flatpak-builder` build, delete `flatpak/build-dir` (about 1.4 GB; `just app::run` already removes it); `just check::format` walks the tree and stalls on it. Two builders must never run at once: one `Emptying app dir` deletes the other's install.

## 5. Checking it without seizing the screen

Never run the image on the user's desktop. `scripts/just/src/just/flatpak_session.sh <mode> [command]` starts a private headless GNOME Shell on its own bus and private `HOME`, links only `~/.local/share/flatpak` in, and runs the image against it. It prints the window classes and the app's CRITICAL count, and runs `command` while the app is up.

```sh
just test::flatpak-smoke # none mode: the init page, window classes, CRITICAL count
just test::flatpak-smoke builtin-dsh 'ss -ltn | grep 1308' # drives the running app
```

The mode must be a schema value: `none`, `manual`, `user-dsh`, or `builtin-dsh`. To see the row without the grant, add `--nofilesystem=~/.dsh` to the `flatpak run` in the script's command form. `flatpak run` locates installations through `$HOME`, so the script links the real `~/.local/share/flatpak` instead of copying it; everything the app writes stays under the temporary `HOME`. Accessibility stays off (`GTK_A11Y=none`) because a private bus has no registry and GTK aborts without one.

`flatpak ps --columns=pid,app` lists instances and `flatpak kill io.github.leavers.dsh-adw` stops one; the `command` column errors.
