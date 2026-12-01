#!/bin/sh
# Installs each package on its own distribution and starts the application on a
# headless Wayland compositor. Slow by nature: `just package-smoke`, never a
# pre-push check.
#
# Two modes. With an image name it assumes it already runs inside that image,
# which is how packaging.yml uses it: one container job per distribution, no
# nested containers. With no argument it drives podman over all three.
#
# Behind the install: Weston stands in for a desktop session, because a package
# that only printed a version string would prove nothing; the window has to
# survive long enough for the runtime to boot.
set -eu

in_container() {
  case $1 in
    debian:*)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends /pkg/dsh-adw_*.deb weston dbus >/dev/null
      ;;
    *fedora*)
      # dbus-run-session lives in dbus-daemon on Fedora, in dbus elsewhere.
      dnf -y -q --setopt=install_weak_deps=False install /pkg/dsh-adw-*.rpm weston dbus-daemon >/dev/null
      ;;
    archlinux:*)
      # -Syu, not -Sy: a rolling mirror drops the versions it no longer serves.
      pacman -Syu --noconfirm >/dev/null
      # -U: the package is a local file, not a repository target.
      pacman -U --noconfirm --needed /pkg/dsh-adw-*.pkg.tar.zst >/dev/null
      pacman -S --noconfirm --needed weston dbus >/dev/null
      ;;
  esac

  # The window only proves the runtime boots; nothing in the app reports a
  # missing schema, so the cache the distribution's triggers build is checked
  # here instead.
  grep -aq io.github.leavers.dsh-adw /usr/share/glib-2.0/schemas/gschemas.compiled || {
    echo "the settings schema was not compiled into the system cache" >&2
    exit 1
  }
  # The desktop entry and the icons are the parts a launch cannot prove. The
  # catalogs are asserted against the archive instead: archlinux:base ships a
  # pacman.conf that drops every non-English locale.
  test -f /usr/share/applications/io.github.leavers.dsh-adw.desktop
  test -f /usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg
  test -f /usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg

  printf 'version: '
  dsh-adw --version

  export XDG_RUNTIME_DIR=/tmp/runtime
  mkdir -p "$XDG_RUNTIME_DIR"
  chmod 700 "$XDG_RUNTIME_DIR"
  dbus-run-session -- sh -c '
    weston --backend=headless-backend.so --width=1280 --height=800 \
      --socket=wayland-smoke >/tmp/weston.log 2>&1 &
    sleep 8
    status=0
    WAYLAND_DISPLAY=wayland-smoke timeout 15 dsh-adw >/tmp/app.log 2>&1 || status=$?
    # 124 means the timer stopped a window that was still open. A process that
    # hangs during startup also survives, so this only rules out an early exit.
    if [ "$status" != 124 ]; then
      echo "the application exited with $status" >&2
      cat /tmp/app.log >&2
      tail -5 /tmp/weston.log >&2
      exit 1
    fi
    echo "launched headless"
  '
}

if [ $# -gt 0 ]; then
  in_container "$1"
  exit 0
fi

dist=${DIST:-zig-out/dist}
runtime=${RUNTIME:-podman}

[ -d "$dist" ] || {
  echo "no packages in $dist; run 'just package' first" >&2
  exit 1
}
dist=$(cd "$dist" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
command -v "$runtime" >/dev/null || {
  echo "$runtime is required" >&2
  exit 1
}

for image in ${IMAGES:-debian:13 registry.fedoraproject.org/fedora:42 archlinux:base}; do
  echo "==> $image"
  "$runtime" run --rm \
    -v "$dist:/pkg:ro" \
    -v "$here/smoke.sh:/smoke.sh:ro" \
    "$image" sh /smoke.sh "$image"
done
