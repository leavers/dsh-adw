# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Installation

dsh-adw needs Linux, GTK 4.8 or newer, libadwaita 1.7 or newer,
WebKitGTK 6, and glibc 2.36 or newer. That means Ubuntu 25.04 and later,
Fedora 42 and later, or Debian 13 and later. Only 64-bit `x86_64` and
`aarch64` systems are supported.

### Install Script

The script downloads a prebuilt archive from the latest release, installs it
to `~/.local/opt/dsh-adw`, links `~/.local/bin/dsh-adw`, and adds the desktop
entry, the icon, and the settings schema. It does not compile anything.

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh
```

To remove it again:

```sh
rm -rf ~/.local/opt/dsh-adw ~/.local/bin/dsh-adw \
  ~/.local/share/applications/io.github.leavers.dsh-adw.desktop \
  ~/.local/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg \
  ~/.local/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml
```

Set `DSH_ADW_LAYOUT=xdg` to install the files into the standard prefix
directories instead: the binary as a real file in `~/.local/bin`, and the
catalogs, desktop entry, icon, and schema under `~/.local/share`. Then the
removal is:

```sh
rm -rf ~/.local/bin/dsh-adw \
  ~/.local/share/locale/{en,zh_CN}/LC_MESSAGES/dsh-adw.mo \
  ~/.local/share/applications/io.github.leavers.dsh-adw.desktop \
  ~/.local/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg \
  ~/.local/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml
```

It needs `curl` or `wget`, plus `tar`, `gzip`, `sha256sum`, and `mktemp`. If
a tool or a runtime library is missing, it stops before downloading and prints
the install command for your package manager. Every download is checked
against the `.sha256` published with the release.

To pick a release tag, an install prefix, a layout, or a local mirror, set
`DSH_ADW_VERSION`, `DSH_ADW_PREFIX`, `DSH_ADW_LAYOUT`, or
`DSH_ADW_BASE_URL`. Set them on the right side of the pipe, or a shell
variable on the left will only reach `curl`:

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh \
  | DSH_ADW_VERSION=0.0.2 sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh \
  | DSH_ADW_LAYOUT=xdg sh
```

If `~/.local/bin` is not on `PATH`, the script prints the line to add.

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
