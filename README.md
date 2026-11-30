# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Installation

dsh-adw needs Linux, GTK 4.8 or newer, libadwaita 1.7 or newer,
WebKitGTK 6, and glibc 2.36 or newer. That means Ubuntu 25.04 and later,
Fedora 42 and later, or Debian 13 and later. Only 64-bit `x86_64` and
`aarch64` systems are supported.

### Install Script

The script downloads a prebuilt archive from the latest release, installs it
to `~/.local/dsh-adw`, links `~/.local/bin/dsh-adw`, and adds the desktop
entry and icon. It does not compile anything.

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh
```

It needs `curl` or `wget`, plus `tar`, `gzip`, `sha256sum`, and `mktemp`. If
a tool or a runtime library is missing, it stops before downloading and prints
the install command for your package manager. Every download is checked
against the `.sha256` published with the release.

To pick a release tag, an install prefix, or a local mirror, set
`DSH_ADW_VERSION`, `DSH_ADW_PREFIX`, or `DSH_ADW_BASE_URL`. Set a version on
the right side of the pipe, or a shell variable on the left will only reach
`curl`:

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh \
  | DSH_ADW_VERSION=0.0.1 sh
```

If `~/.local/bin` is not on `PATH`, the script prints the line to add. To
uninstall, remove `~/.local/dsh-adw`, `~/.local/bin/dsh-adw`, the
`io.github.leavers.dsh-adw.desktop` and `.svg` files under `~/.local/share`,
and the schema files under `~/.local/share/glib-2.0/schemas`.

## Development

### Requirements

The runtime libraries above with their development headers, plus:

- Zig 0.17.1
- `blueprint-compiler`, `glib-compile-resources`
- `just`, `uv` for the worktree helpers

### Build And Run

```sh
just build
./zig-out/bin/dsh-adw [URL]
```

## License

[MIT](LICENSE)
