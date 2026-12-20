#!/bin/sh
# Builds a .deb from an install tree. Needs dpkg-deb.
#
# Usage: build-deb.sh <install-tree> <output-dir>
#
# No maintainer scripts: the GSettings, desktop database, and icon theme caches
# are rebuilt by the distribution's own triggers, which ship with the packages
# listed in Depends.
set -eu
. "$(dirname "$0")/common.sh"
take_paths "$@"

work=$out/.build/deb
stage_tree "$work"
pin_mtime "$work"

mkdir -p "$work/DEBIAN"
cat >"$work/DEBIAN/control" <<EOF
Package: dsh-adw
Version: $(deb_version)-1
Section: net
Priority: optional
Architecture: $(deb_arch)
Maintainer: Leavers <leavers@users.noreply.github.com>
Installed-Size: $(du -sk --exclude=DEBIAN "$work" | cut -f1)
Depends: libgtk-4-1, libadwaita-1-0 (>= 1.8), libwebkitgtk-6.0-4,
 libsoup-3.0-0, glib-networking, ca-certificates, xz-utils, libatomic1,
 hicolor-icon-theme, desktop-file-utils
Description: DeepSeek Harness wrapped with libadwaita
EOF

# xz, not the zstd that Ubuntu 21.10+ defaults to: the dpkg of Debian
# derivatives such as UOS cannot unpack zstd.
dpkg-deb --build --root-owner-group -Zxz "$work" \
  "$out/dsh-adw_$(deb_version)-1_$(deb_arch).deb"
rm -rf "$work"
