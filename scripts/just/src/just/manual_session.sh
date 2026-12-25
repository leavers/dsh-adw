#!/bin/sh
# Container-side launcher for `just app::run ubuntu|fedora`.
# Runs inside a minimal Ubuntu/Fedora container where Python and uv are absent.
set -eu

install=$1
packages=$2
runtime=$3

case $install in
  apt) pattern="$packages"/dsh-adw_*.deb ;;
  dnf) pattern="$packages"/dsh-adw-*.rpm ;;
  *)
    echo "manual_session: unknown installer: $install (expected apt or dnf)" >&2
    exit 1
    ;;
esac

# Only package downloads use the CN mirror; the app itself uses normal network.
if [ -f /cn-mirror.sh ]; then
  if [ "$install" = apt ]; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
      --no-install-recommends ca-certificates >/dev/null
  fi
  sh /cn-mirror.sh apply
  restore="sh /cn-mirror.sh restore"
else
  restore=:
fi

case $install in
  apt)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      $pattern dbus fonts-dejavu-core libgl1-mesa-dri libegl-mesa0 >/dev/null
    ;;
  dnf)
    dnf -y -q --setopt=install_weak_deps=False install \
      $pattern dbus-daemon dejavu-sans-fonts mesa-dri-drivers mesa-libEGL >/dev/null
    ;;
esac
$restore

# Link the read-only cached runtime so the app trusts its .complete marker.
export HOME=/root
export XDG_DATA_HOME=/root/.local/share
export XDG_RUNTIME_DIR=/tmp/dsh-adw-run
mkdir -p "$XDG_RUNTIME_DIR" "$XDG_DATA_HOME/dsh-adw"
chmod 700 "$XDG_RUNTIME_DIR"
ln -s "$runtime" "$XDG_DATA_HOME/dsh-adw/runtime"

# Private bus keeps dconf and the tray inside the container.
exec dbus-run-session -- dsh-adw
