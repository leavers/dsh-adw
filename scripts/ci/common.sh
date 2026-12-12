# Shared by build-deb.sh, build-rpm.sh, and build-pacman.sh. Sourced, not run.
#
# Every script takes the same shape: an install tree, an output directory. The
# tree is the one `zig build` installed (zig-out, or release.yml's stage), so the
# packages always carry the binary that was just built.
#
# Usage: . "$(dirname "$0")/common.sh"

set -eu

repo=$(cd "$(dirname "$0")/../.." && pwd)

# Fails with the field it could not read rather than packaging an empty version.
read_version() {
  version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' "$repo/build.zig.zon")
  [ -n "$version" ] || {
    echo "cannot read .version from build.zig.zon" >&2
    exit 1
  }
}

# Each format's version scheme marks a pre-release below the release and a post
# release above it. A bare hyphen is consumed by the format itself: dpkg reads
# `0.0.2-rc.1` as upstream 0.0.2 with Debian revision rc.1, and rpm forbids it in
# Version outright. So `-rc.1` becomes `~rc.1` for deb and rpm (sorts below
# 0.0.2) and `rc.1` for pacman, where `~` is not recognised and `.post1` sorts
# above 0.0.2.
deb_version() {
  printf '%s\n' "$version" | sed -e 's/-\(alpha\|beta\|rc\)/~\1/' -e 's/-post/+post/'
}

pacman_version() {
  printf '%s\n' "$version" | sed -e 's/-\(alpha\|beta\|rc\)/\1/' -e 's/-post/.post/'
}

# Maps the build machine's `uname -m` to each format's architecture name.
deb_arch() {
  case $host_arch in
    x86_64) echo amd64 ;;
    aarch64) echo arm64 ;;
    *)
      echo "unsupported architecture: $host_arch" >&2
      exit 1
      ;;
  esac
}

rpm_arch() {
  case $host_arch in
    x86_64 | aarch64) echo "$host_arch" ;;
    *)
      echo "unsupported architecture: $host_arch" >&2
      exit 1
      ;;
  esac
}

pacman_arch() {
  case $host_arch in
    x86_64 | aarch64) echo "$host_arch" ;;
    *)
      echo "unsupported architecture: $host_arch" >&2
      exit 1
      ;;
  esac
}

# Copies the install tree into a private staging directory and prepares it for
# packaging: no compiled schema, and a stripped binary.
#
# gschemas.compiled covers every schema on the system and is not owned by this
# package; the distribution's trigger rebuilds it. Shipping it would overwrite
# the system-wide cache with a single-schema copy.
stage_tree() {
  staged=$1
  rm -rf "$staged"
  mkdir -p "$staged/usr"
  cp -a "$tree/bin" "$tree/share" "$staged/usr/"
  rm -f "$staged/usr/share/glib-2.0/schemas/gschemas.compiled"
  strip "$staged/usr/bin/dsh-adw"
}

# Pins one whole second for every file, as reproducible builds do. Without it
# pacman compares the tar header's whole-second mtime against the fractional
# one in .MTREE and reports every installed file as modified.
pin_mtime() {
  SOURCE_DATE_EPOCH=$(find "$1" -type f -exec stat -c %Y {} + | sort -n | tail -1)
  export SOURCE_DATE_EPOCH
}

# The two arguments every script shares: the install tree and where dist lives.
take_paths() {
  [ $# -eq 2 ] || {
    echo "usage: $0 <install-tree> <output-dir>" >&2
    exit 1
  }
  tree=$1
  out=$2
  [ -x "$tree/bin/dsh-adw" ] || {
    echo "$tree/bin/dsh-adw is missing" >&2
    exit 1
  }
  # Absolute: rpmbuild changes into the build tree, where a relative path that
  # rpmbuild did not create no longer resolves.
  tree=$(cd "$tree" && pwd)
  mkdir -p "$out"
  out=$(cd "$out" && pwd)
  host_arch=$(uname -m)
  read_version
}
