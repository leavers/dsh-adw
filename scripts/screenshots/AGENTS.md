# scripts/screenshots

Isolated 2x HiDPI GNOME Wayland screenshot and banner generator (`dsh-screenshots`).

## Usage

Run from the repository root with `uv` (never invoke `python3` directly):

```sh
uv run --locked --project scripts/screenshots -m dsh_screenshots
```

Requires `just test::e2e-prepare --sandbox bwrap` (for the cached `dsh` runtime), `gnome-shell`, `pipewire`, `wireplumber`, `dbus-run-session`, `magick`, and `rsvg-convert`.

## Outputs

- `data/images/banner/banner.webp`
- `data/images/flathub/01-main-window.webp`
- `data/images/flathub/02-connect-page.webp`
- `data/images/flathub/03-share-qr.webp`
