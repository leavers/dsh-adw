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

# Run one command through cn-mirror.sh's heartbeat runner when mounted.
if [ -f /cn-mirror.sh ]; then
  run_step() { sh /cn-mirror.sh run-step "$@"; }
else
  run_step() {
    label=$1
    shift
    start=$(date +%s)
    echo "$label started"
    rc=0
    "$@" || rc=$?
    elapsed=$(($(date +%s) - start))
    if [ "$rc" -ne 0 ]; then
      echo "$label failed after ${elapsed}s (exit $rc)" >&2
      return "$rc"
    fi
    echo "$label done in ${elapsed}s"
  }
fi

show_sources() {
  stage=$1
  case ${DSH_ADW_CN_MIRROR:-} in
    1) state="enabled (DSH_ADW_CN_MIRROR=1)" ;;
    "" | 0)
      state="disabled (DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-unset}); set DSH_ADW_CN_MIRROR=1 for mainland China mirrors"
      ;;
    *)
      state="invalid DSH_ADW_CN_MIRROR=$DSH_ADW_CN_MIRROR (only 1 enables mirrors)"
      ;;
  esac
  case $install in
    apt)
      hosts=$(grep -hE '^(URIs:|deb )' /etc/apt/sources.list.d/*.sources \
        /etc/apt/sources.list 2>/dev/null |
        sed -n 's|.*://\([^/ ]*\).*|\1|p' | sort -u | tr '\n' ' ')
      [ -n "$hosts" ] || hosts="distribution default apt mirrors"
      ;;
    dnf)
      hosts=$(grep -h '^baseurl=' /etc/yum.repos.d/*.repo 2>/dev/null |
        sed 's/^baseurl=//' | tr '[:blank:]' '\n' |
        sed -n 's|^[A-Za-z]*://\([^/]*\).*|\1|p' | sort -u | tr '\n' ' ')
      [ -n "$hosts" ] || hosts="Fedora metalink (distribution default mirrors)"
      ;;
  esac
  echo "manual_session: [$stage] $state; package source hosts: ${hosts% }"
}

# Only package downloads use the CN mirror; the app itself uses normal network.
if [ -f /cn-mirror.sh ]; then
  restore="sh /cn-mirror.sh restore"
  trap 'sh /cn-mirror.sh restore 2>/dev/null || true' EXIT
  # Minimal Ubuntu images may lack CA certificates, so install them through the
  # distribution's default sources before switching apt to HTTPS mirrors.
  if [ "$install" = apt ]; then
    export DEBIAN_FRONTEND=noninteractive
    show_sources "apt-get update (ca-certificates)"
    run_step "manual_session: apt-get update (prepare ca-certificates)" \
      apt-get update
    show_sources "install ca-certificates"
    run_step "manual_session: install ca-certificates" \
      apt-get install -y --no-install-recommends ca-certificates
  fi
  run_step "manual_session: apply package mirrors" sh /cn-mirror.sh apply
else
  restore=:
fi

case $install in
  apt)
    export DEBIAN_FRONTEND=noninteractive
    show_sources "apt-get update"
    run_step "manual_session: apt-get update" apt-get update
    show_sources "apt-get install"
    run_step "manual_session: apt-get install" apt-get install -y \
      --no-install-recommends \
      $pattern dbus fonts-dejavu-core libgl1-mesa-dri libegl-mesa0
    ;;
  dnf)
    show_sources "dnf install"
    run_step "manual_session: dnf install" dnf -y \
      --setopt=install_weak_deps=False install \
      $pattern dbus-daemon dejavu-sans-fonts mesa-dri-drivers mesa-libEGL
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
