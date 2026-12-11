#!/bin/sh
# Opens a dsh-adw window from a throwaway Ubuntu or Fedora container, for
# looking at the application by hand. Not CI: `just package-smoke` already
# checks the package headlessly.
#
# The window is drawn by the distribution's GTK on the host compositor. The
# session bus, dconf, and HOME stay inside the container, so nothing on the
# host changes and every run starts from a fresh install.
#
# Usage: manual-session.sh [ubuntu|fedora] [--image IMG] [--install apt|dnf]
# Example: manual-session.sh fedora --image registry.fedoraproject.org/fedora:45
#
# The container side reruns this file with --in-container. See ci/manual.md.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(dirname "$here")

die() {
  echo "manual-session: $*" >&2
  exit 1
}

# format_of <installer>: the dist/ subdirectory holding that package.
format_of() {
  case $1 in
    apt) echo deb ;;
    dnf) echo rpm ;;
    *) die "unknown installer: $1 (expected apt or dnf)" ;;
  esac
}

# Installs the package and starts the app; runs inside the container.
in_container() {
  install=$1
  packages=$2
  runtime=$3
  format=$(format_of "$install")
  case $format in
    deb) pattern="$packages"/dsh-adw_*.deb ;;
    rpm) pattern="$packages"/dsh-adw-*.rpm ;;
  esac

  # Only these downloads take the mirror; the app itself sees the real network.
  if [ -f /cn-mirror.sh ]; then
    if [ "$install" = apt ]; then
      # A stock Ubuntu image has no trust store, so the mirror's https cannot be
      # read before ca-certificates comes from the image's own sources.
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
      # dbus carries dbus-run-session; fonts-dejavu is the smallest set that
      # draws the interface, and the images ship no fonts of their own. Mesa's
      # software driver is what renders without a GPU.
      apt-get install -y -qq --no-install-recommends \
        $pattern dbus fonts-dejavu-core libgl1-mesa-dri libegl-mesa0 >/dev/null
      ;;
    dnf)
      dnf -y -q --setopt=install_weak_deps=False install \
        $pattern dbus-daemon dejavu-sans-fonts mesa-dri-drivers mesa-libEGL >/dev/null
      ;;
  esac
  $restore

  # A read-only cache has to be linked, not written: the app trusts the
  # .complete marker and never opens the directory for writing.
  export HOME=/root
  export XDG_DATA_HOME=/root/.local/share
  export XDG_RUNTIME_DIR=/tmp/dsh-adw-run
  mkdir -p "$XDG_RUNTIME_DIR" "$XDG_DATA_HOME/dsh-adw"
  chmod 700 "$XDG_RUNTIME_DIR"
  ln -s "$runtime" "$XDG_DATA_HOME/dsh-adw/runtime"

  # Private bus: dconf and the tray stay in here instead of touching the host.
  exec dbus-run-session -- dsh-adw
}

if [ "${1:-}" = --in-container ]; then
  shift
  in_container "$@"
  exit 0
fi

distro=
image=
install=
while [ $# -gt 0 ]; do
  case $1 in
    ubuntu | fedora)
      distro=$1
      shift
      ;;
    --image)
      [ $# -ge 2 ] || die "--image needs a value"
      image=$2
      shift 2
      ;;
    --image=*)
      image=${1#--image=}
      shift
      ;;
    --install)
      [ $# -ge 2 ] || die "--install needs a value"
      install=$2
      shift 2
      ;;
    --install=*)
      install=${1#--install=}
      shift
      ;;
    -h | --help)
      cat <<'EOF'
usage: manual-session.sh [ubuntu|fedora] [--image IMG] [--install apt|dnf]

  ubuntu           default, ubuntu:26.10
  fedora           registry.fedoraproject.org/fedora:43
  --image IMG      any image; apt or dnf is taken from its name
  --install MGR    apt or dnf, overriding that guess
EOF
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

case ${distro:-ubuntu} in
  ubuntu | fedora) ;;
  *) die "unknown distribution: $distro (use ubuntu or fedora)" ;;
esac
if [ -z "$image" ]; then
  case ${distro:-ubuntu} in
    ubuntu) image=ubuntu:26.10 ;;
    fedora) image=registry.fedoraproject.org/fedora:43 ;;
  esac
fi

if [ -z "$install" ]; then
  case $image in
    *ubuntu* | *debian*) install=apt ;;
    *fedora* | *centos* | *rhel*) install=dnf ;;
    *) die "cannot tell the installer from $image; pass --install apt or --install dnf" ;;
  esac
fi
case $install in
  apt | dnf) ;;
  *) die "unknown installer: $install (expected apt or dnf)" ;;
esac

# The app is a Wayland client of the host compositor, so there has to be one.
[ "${XDG_SESSION_TYPE:-}" = wayland ] || die "run this from a Wayland session"
[ -n "${WAYLAND_DISPLAY:-}" ] || die "WAYLAND_DISPLAY is not set"
case $WAYLAND_DISPLAY in
  /*) socket=$WAYLAND_DISPLAY ;;
  *) socket=${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/$WAYLAND_DISPLAY ;;
esac
[ -S "$socket" ] || die "no Wayland socket at $socket"
wayland=$(basename "$socket")

format=$(format_of "$install")
packages=$root/dist/$format
case $format in
  deb) found=$packages/*.deb ;;
  rpm) found=$packages/*.rpm ;;
esac
if ! ls $found >/dev/null 2>&1; then
  echo "no $format package in dist; building it"
  (cd "$root" && just package "$format")
fi

# The same cache `just package-smoke` prepares, so one 1.4 GB download serves
# both. A missing marker is a half-installed runtime the app would rewrite.
runtime=${RUNTIME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/dsh-adw/smoke/seed/dsh-adw/runtime}
case $runtime in
  */dsh-adw/runtime) ;;
  *) die "RUNTIME_CACHE must end in /dsh-adw/runtime: $runtime" ;;
esac
if [ ! -f "$runtime/.complete" ]; then
  command -v zig >/dev/null || die "zig is needed to prepare the dsh runtime"
  echo "preparing the dsh runtime in $runtime"
  (cd "$root" && XDG_DATA_HOME=${runtime%/dsh-adw/runtime} zig build e2e-runtime)
fi

command -v podman >/dev/null || die "podman is required"

# WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS: WebKit's inner sandbox cannot make
# a nested namespace under rootless podman, same as ci/smoke.
exec podman run --rm \
  --name "dsh-adw-manual-$$" \
  -e HOME=/root \
  -e LANG=C.UTF-8 \
  -e LC_ALL=C.UTF-8 \
  -e XDG_RUNTIME_DIR=/tmp/dsh-adw-run \
  -e "WAYLAND_DISPLAY=$wayland" \
  -e WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1 \
  -e "DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-}" \
  -v "$socket:/tmp/dsh-adw-run/$wayland" \
  -v "$here/manual-session.sh:/manual-session.sh:ro" \
  -v "$here/cn-mirror.sh:/cn-mirror.sh:ro" \
  -v "$packages:/pkg:ro" \
  -v "$runtime:/runtime-cache:ro" \
  "$image" sh /manual-session.sh --in-container "$install" /pkg /runtime-cache
