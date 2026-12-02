# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Installation

dsh-adw needs Linux, GTK 4.8 or newer, libadwaita 1.7 or newer,
WebKitGTK 6, and glibc 2.36 or newer. That means Ubuntu 25.04 and later,
Fedora 42 and later, Debian 13 and later, or Arch Linux. Only 64-bit `x86_64`
and `aarch64` systems are supported.

### Install Script

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh
```

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh
```

### Uninstall

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh -s -- --uninstall
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh -s -- --purge
```

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh -s -- --uninstall
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | DSH_ADW_LAYOUT=xdg sh -s -- --purge
```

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

### Packages

```sh
# Build .deb, .rpm and pacman packages into zig-out/dist
just package
```

## License

[MIT](LICENSE)
