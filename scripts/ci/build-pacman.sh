#!/bin/sh
# Builds a .pkg.tar.zst from an install tree. Needs makepkg and fakeroot.
#
# Usage: build-pacman.sh <install-tree> <output-dir>
#
# makepkg refuses to run as root, so a container build has to switch user; see
# the -r check below for the message that says so.
set -eu
. "$(dirname "$0")/common.sh"
take_paths "$@"

[ "$(id -u)" -ne 0 ] || {
  echo "makepkg refuses to run as root" >&2
  exit 1
}

work=$out/.build/pacman
stage_tree "$work/stage"
pin_mtime "$work/stage"

# A prebuilt tree: PKGBUILD only copies it in. The version string keeps this
# package's own ordering (`rc.1` below 0.0.2, `.post1` above it), so the
# released version is what a user compares against.
mkdir -p "$work/build"
cat >"$work/build/PKGBUILD" <<EOF
pkgname=dsh-adw
pkgver=$(pacman_version)
pkgrel=1
pkgdesc='DeepSeek Harness wrapped with libadwaita'
arch=('$(pacman_arch)')
url='https://github.com/leavers/dsh-adw'
license=('MIT')
depends=('gtk4' 'libadwaita>=1.8' 'webkitgtk-6.0' 'libsoup3' 'glib-networking'
  'ca-certificates' 'xz' 'hicolor-icon-theme' 'desktop-file-utils')
# The tree is stripped already; makepkg's strip would rewrite it.
options=('!strip' '!debug')

package() {
  cp -a "\$startdir/stage/." "\$pkgdir/"
}
EOF
cp -a "$work/stage" "$work/build/stage"

# --nodeps: the build machine need not have the runtime libraries installed.
# --noconfirm and -f: no prompts, and overwrite a package left by an earlier run.
(cd "$work/build" && makepkg -f --nodeps --noconfirm >/dev/null)
mv "$work"/build/dsh-adw-*.pkg.tar.zst "$out/"
rm -rf "$work"
