# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Installation

### Prerequisites

Only `x86_64` and `aarch64` Linux systems are supported.

- glibc >= 2.36
- GTK >= 4.8
- libadwaita >= 1.7
- WebKitGTK 6

These distributions qualify:

- Ubuntu 25.04 and later
- Fedora 42 and later
- Debian 13 and later
- Arch Linux

### Install Script

```sh
# Install into one tree under ~/.local/opt/dsh-adw
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh
```

```sh
# Install into the XDG directories instead of one tree
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh
```

### Uninstall

```sh
# Remove the program and keep your data
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh -s -- --uninstall
# Remove the program along with your data and cache
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh -s -- --purge
```

```sh
# Remove an install that used DSH_ADW_LAYOUT=xdg, keeping your data
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh -s -- --uninstall
# Same, and remove your data and cache too
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh -s -- --purge
```

## Development

### Prerequisites

The runtime libraries above plus their development headers, and:

- Zig 0.17.1
- `blueprint-compiler`, `glib-compile-resources`
- `just`, `uv` for the worktree helpers

### Build And Run

```sh
# Build the binary into zig-out/bin
just build
```

```sh
# Open the app, optionally on a given URL
./zig-out/bin/dsh-adw [URL]
```

### Packages

```sh
# Build all three packages into zig-out/dist
just package
```

```sh
# Build only one of them: deb, rpm, or pacman
just package deb
```

## License

[MIT](LICENSE)
