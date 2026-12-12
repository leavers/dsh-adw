#!/bin/sh
# Build packages and verify the archive payloads without installing them.
set -eu

usage() {
  cat <<'EOF'
just package::check — Build packages and verify the archive payloads without installing them.

Usage:
  just package::check [deb|rpm|pacman|all]... [--runtime auto|host|podman]

Options:
  --runtime MODE   Passed through to just package::build (auto, host, or podman)
  -h, --help       Show this help message and exit

Examples:
  just package::check deb
  just package::check deb rpm --runtime host
  just package::check all --runtime podman
EOF
}

# The three archives list their contents differently; strip each prefix so
# paths compare against one list.
list_archive() {
  case "$1" in
    *.deb) ar p "$1" data.tar.xz | tar -tJf - | sed 's|^\./||' ;;
    *.rpm)
      if command -v rpm >/dev/null; then
        rpm -qlp "$1" | sed 's|^/||'
      else
        bsdtar -tf "$1" | sed 's|^\./||'
      fi
      ;;
    *) tar -tf "$1" ;;
  esac
}

verify_format() {
  format=$1
  case "$format" in
    deb) pattern='dsh-adw_*.deb' ;;
    rpm) pattern='dsh-adw-*.rpm' ;;
    pacman) pattern='dsh-adw-*.pkg.tar.zst' ;;
  esac
  set -- dist/"$format"/$pattern
  [ -s "$1" ] || {
    echo "dist/$format/$pattern is missing or empty" >&2
    exit 1
  }
  files=$(list_archive "$1")
  for path in \
    usr/bin/dsh-adw \
    usr/share/applications/io.github.leavers.dsh-adw.desktop \
    usr/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml \
    usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg \
    usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg \
    usr/share/metainfo/io.github.leavers.dsh-adw.metainfo.xml \
    usr/share/locale/en/LC_MESSAGES/dsh-adw.mo \
    usr/share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo; do
    printf '%s\n' "$files" | grep -qx "$path" || {
      echo "$1 lacks $path" >&2
      exit 1
    }
  done
  # The compiled schema covers every schema on the system and is unowned.
  if printf '%s\n' "$files" | grep -q gschemas.compiled; then
    echo "$1 ships the compiled schema" >&2
    exit 1
  fi
  echo "$1 ok"
}

formats=""
expect_runtime=0
for arg in "$@"; do
  if [ "$expect_runtime" -eq 1 ]; then
    expect_runtime=0
    continue
  fi
  case "$arg" in
    -h | --help)
      usage
      exit 0
      ;;
    --runtime)
      expect_runtime=1
      ;;
    --runtime=*) ;;
    all) formats="$formats deb rpm pacman" ;;
    deb | rpm | pacman) formats="$formats $arg" ;;
  esac
done

here=$(cd "$(dirname "$0")" && pwd)
if [ -z "$formats" ]; then
  formats="deb rpm pacman"
  sh "$here/build.sh" all "$@"
else
  sh "$here/build.sh" "$@"
fi

for format in $formats; do
  verify_format "$format"
done
