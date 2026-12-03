#!/bin/sh
# Installs a package on its own distribution and starts the application on a
# headless Wayland compositor, then waits for it to reach the built-in session.
# Slow by nature: `just package-smoke`, never a pre-push check.
#
# Two modes. With arguments it assumes it already runs inside that image, which
# is how packaging-check.yml uses it: one container job per distribution, no
# nested containers. With no argument it drives podman over both images.
#
# Reaching the session is the assertion, not surviving: a package that printed a
# version string, or a window that stayed open on the connection page, would
# prove nothing about the runtime the app downloads and starts.
set -eu

# Seconds to get from a cold start into the built-in session. Measured from the
# process starting, so the timeout covers the runtime boot as well.
session_budget=30

# Starts the application against a fresh compositor and waits for the
# credentials the built-in dsh writes when it comes up. $1 is the budget in
# seconds; the elapsed time is left in $elapsed.
enter_session() {
  budget=$1
  # Each attempt starts from a clean credentials file, or the second one would
  # pass instantly on the file the first one left.
  rm -f "$credentials"
  weston --backend=headless-backend.so --width=1280 --height=800 \
    --socket=wayland-smoke >/tmp/weston.log 2>&1 &
  weston_pid=$!
  sleep 8
  started=$(date +%s)
  WAYLAND_DISPLAY=wayland-smoke dsh-adw >/tmp/app.log 2>&1 &
  app_pid=$!
  deadline=$((started + budget))
  while [ ! -f "$credentials" ] && [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 1
  done
  elapsed=$(($(date +%s) - started))
  kill "$app_pid" "$weston_pid" 2>/dev/null || true
  wait "$app_pid" 2>/dev/null || true
  if [ ! -f "$credentials" ]; then
    echo "the application did not reach a session in ${budget}s" >&2
    cat /tmp/app.log >&2
    tail -5 /tmp/weston.log >&2
    exit 1
  fi
}

in_container() {
  image=$1
  packages=$2
  # Only this download takes the mirror; the run below sees the real sources.
  sh /cn-mirror.sh apply
  case $image in
    debian:*)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      # gsettings is only this script's: the app reads the same keyfiles itself.
      apt-get install -y -qq --no-install-recommends \
        "$packages"/dsh-adw_*.deb weston dbus libglib2.0-bin >/dev/null
      ;;
    *fedora*)
      # dbus-run-session lives in dbus-daemon on Fedora, in dbus elsewhere.
      dnf -y -q --setopt=install_weak_deps=False install \
        "$packages"/dsh-adw-*.rpm weston dbus-daemon glib2 >/dev/null
      ;;
    archlinux:*)
      # -Syu, not -Sy: a rolling mirror drops the versions it no longer serves.
      pacman -Syu --noconfirm >/dev/null
      # -U: the package is a local file, not a repository target.
      pacman -U --noconfirm --needed "$packages"/dsh-adw-*.pkg.tar.zst >/dev/null
      pacman -S --noconfirm --needed weston dbus glib2 >/dev/null
      ;;
  esac
  sh /cn-mirror.sh restore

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

  # The default mode stops on the connection page, so the session has to be
  # asked for. The keyfile backend needs no dconf daemon, and the application
  # reads the same file because it runs with the same environment.
  export XDG_DATA_HOME=/tmp/data
  export XDG_CONFIG_HOME=/tmp/config
  export XDG_RUNTIME_DIR=/tmp/runtime
  export GSETTINGS_BACKEND=keyfile
  mkdir -p "$XDG_DATA_HOME/dsh-adw" "$XDG_CONFIG_HOME" "$XDG_RUNTIME_DIR"
  chmod 700 "$XDG_RUNTIME_DIR"
  gsettings set io.github.leavers.dsh-adw default-mode builtin-dsh

  # dsh writes this the moment its server is up, before the web view has loaded
  # anything; it is the first point a session exists at all.
  credentials=$XDG_DATA_HOME/dsh-adw/dsh-home/.credentials.yaml

  if [ -n "${RUNTIME_CACHE:-}" ]; then
    # Symlinked rather than copied, so a cold run installs straight into the
    # cache that CI saves afterwards and every later run starts warm.
    mkdir -p "$RUNTIME_CACHE"
    ln -sfn "$RUNTIME_CACHE" "$XDG_DATA_HOME/dsh-adw/runtime"
    if [ -f "$RUNTIME_CACHE/.complete" ]; then
      enter_session "$session_budget"
    else
      echo "populating the runtime cache; this run is not timed"
      enter_session 900
    fi
  else
    echo "installing the runtime before timing the start"
    enter_session 900
    enter_session "$session_budget"
  fi
  echo "reached a session in ${elapsed}s"
}

if [ $# -gt 0 ]; then
  in_container "$@"
  exit 0
fi

dist=${DIST:-dist}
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

# Mount the runtime cache only when there is one; an empty -v would create a
# root-owned directory in its place.
set -- run --rm \
  -v "$dist:/pkg:ro" \
  -v "$here/smoke.sh:/smoke.sh:ro" \
  -v "$here/cn-mirror.sh:/cn-mirror.sh:ro" \
  -e "DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-}"
if [ -n "${RUNTIME_CACHE:-}" ]; then
  set -- "$@" -v "$RUNTIME_CACHE:/runtime-cache" -e RUNTIME_CACHE=/runtime-cache
fi

# Arch Linux is not in CI: the release publishes deb and rpm only, and anyone
# who wants a pacman package builds and installs it locally. Add
# archlinux:base:pacman to IMAGES to check one here.
for entry in ${IMAGES:-debian:13:deb registry.fedoraproject.org/fedora:42:rpm}; do
  format=${entry##*:}
  image=${entry%:*}
  echo "==> $image"
  # A missing directory would otherwise surface as dpkg's confusing
  # "Unsupported file /pkg/deb/dsh-adw_*.deb".
  ls "$dist/$format" >/dev/null 2>&1 || {
    echo "no $format package in $dist/$format" >&2
    exit 1
  }
  "$runtime" "$@" "$image" sh /smoke.sh "$image" "/pkg/$format"
done
