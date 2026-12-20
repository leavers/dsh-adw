#!/bin/sh
# Download, verify, and unpack the pinned Zig toolchain into /opt/zig.
# Usage: scripts/ci/install-zig.sh <x86_64|aarch64>
set -eu

ZIG_VERSION=0.17.1
ZIG_X86_64=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
ZIG_AARCH64=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795

if [ $# -ne 1 ]; then
  echo "usage: $0 <x86_64|aarch64>" >&2
  exit 2
fi

arch=$1
case "$arch" in
  x86_64) checksum=$ZIG_X86_64 ;;
  aarch64) checksum=$ZIG_AARCH64 ;;
  *)
    echo "unsupported architecture: $arch" >&2
    exit 1
    ;;
esac

name="zig-$arch-linux-$ZIG_VERSION"
archive=$(mktemp "${TMPDIR:-/tmp}/zig.XXXXXX.tar.xz")
trap 'rm -f "$archive"' EXIT

curl -fsSL --retry 3 -o "$archive" \
  "https://ziglang.org/download/$ZIG_VERSION/$name.tar.xz"
echo "$checksum  $archive" | sha256sum -c -
mkdir -p /opt/zig
tar -xJf "$archive" -C /opt/zig --strip-components=1

if [ -n "${GITHUB_PATH:-}" ]; then
  echo /opt/zig >>"$GITHUB_PATH"
fi
