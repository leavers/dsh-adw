# dsh-adw

DeepSeek Harness wrapped with libadwaita.

## Installation

dsh-adw needs Linux, GTK 4.8 or newer, libadwaita 1.7 or newer,
WebKitGTK 6, and glibc 2.36 or newer. That means Ubuntu 25.04 and later,
Fedora 42 and later, or Debian 13 and later.

### Install Script

The script downloads a prebuilt archive from the latest release, installs it
to `~/.local/dsh-adw`, links `~/.local/bin/dsh-adw`, and adds the desktop
entry and icon. It does not compile anything.

```sh
curl -fsSL https://raw.githubusercontent.com/leavers/dsh-adw/main/scripts/install.sh | sh
```

It needs `curl` or `wget`, plus `tar`, `gzip`, and `mktemp`. If a tool or a
runtime library is missing, it stops before downloading and prints the install
command for your package manager.

To pick a release tag, an install prefix, or a local mirror, set
`DSH_ADW_VERSION`, `DSH_ADW_PREFIX`, or `DSH_ADW_BASE_URL`.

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
