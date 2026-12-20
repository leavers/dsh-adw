#!/bin/sh
# Builds a .rpm from an install tree. Needs rpmbuild.
#
# Usage: build-rpm.sh <install-tree> <output-dir>
#
# No scriptlets: the GSettings, desktop database, and icon theme caches are
# rebuilt by the distribution's own file triggers, which ship with the packages
# listed in Requires.
set -eu
. "$(dirname "$0")/common.sh"
take_paths "$@"

work=$out/.build/rpm
stage_tree "$work/stage"
pin_mtime "$work/stage"

rm -rf "$work/rpmbuild"
for dir in BUILD BUILDROOT RPMS SOURCES SPECS SRPMS; do
  mkdir -p "$work/rpmbuild/$dir"
done
cat >"$work/rpmbuild/SPECS/dsh-adw.spec" <<EOF
Name: dsh-adw
Version: $(deb_version)
Release: 1
Summary: DeepSeek Harness wrapped with libadwaita
License: MIT
URL: https://github.com/leavers/dsh-adw
# Explicit, so the archive does not depend on which libraries happen to be
# installed where it is built.
AutoReqProv: no
Requires: gtk4
Requires: libadwaita >= 1.8
Requires: webkitgtk6.0
Requires: libsoup3
# libsoup3 only recommends a TLS backend, and weak dependencies are off in
# containers: without this the runtime download fails with NetworkFailed.
Requires: glib-networking
# The runtime download is HTTPS and glib-networking trusts the system store.
Requires: ca-certificates
# The node tarball is .tar.xz, unpacked with tar -xJf.
Requires: xz
# Official aarch64 Node.js binaries link libatomic.so.1, which Fedora does not
# pull in through the GTK/WebKit stack when weak dependencies are disabled.
Requires: libatomic
Requires: hicolor-icon-theme
Requires: desktop-file-utils
# strip and brp-strip would rewrite the binary that was just built, and the
# build-id links it adds are not reproducible. The tree is stripped already.
%global debug_package %{nil}
%global __os_install_post %{nil}

%description
DeepSeek Harness wrapped with libadwaita.

%install
mkdir -p %{buildroot}
cp -a %{_tree}/. %{buildroot}/

%files
%attr(755,root,root) /usr/bin/dsh-adw
%attr(644,root,root) /usr/share/applications/io.github.leavers.dsh-adw.desktop
%attr(644,root,root) /usr/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml
%attr(644,root,root) /usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg
%attr(644,root,root) /usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg
%attr(644,root,root) /usr/share/metainfo/io.github.leavers.dsh-adw.metainfo.xml
%attr(644,root,root) /usr/share/locale/en/LC_MESSAGES/dsh-adw.mo
%attr(644,root,root) /usr/share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo
EOF

rpmbuild -bb \
  --define "_topdir $work/rpmbuild" \
  --define "_tree $work/stage" \
  --define "dist %{nil}" \
  --target "$(rpm_arch)" \
  "$work/rpmbuild/SPECS/dsh-adw.spec" >/dev/null

mv "$work"/rpmbuild/RPMS/*/dsh-adw-*.rpm "$out/"
rm -rf "$work"
