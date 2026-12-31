#!/bin/sh
# Installs a package on its own distribution, then runs tests/ci/package under it.
# Slow by nature: `just package::smoke`, never a pre-push check.
#
# Two modes. With arguments it assumes it already runs inside that image and
# installs there, which is how package-smoke.yml uses it: one matrix job per
# distribution, no nested containers. With no argument it drives podman over
# every entry of scripts/ci/smoke-images.jsonl.
#
# The assertions live in tests/ci/package, so CI and a local run check the same
# things: the files the package installed, and that the app renders its WebKit
# page on a headless compositor.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
# Trailing slash dropped: in the driver mode this script is mounted at
# /smoke.sh, so '//' paths would be built and pytest cannot relativise them.
here=${here%/}
# Where smoke-prepare.sh put the interpreter and the test dependencies.
prepared=${SMOKE_PREPARED:-/opt/smoke}

# format_of <installer>: the dist/ subdirectory holding that package.
format_of() {
  case $1 in
    apt) echo deb ;;
    dnf) echo rpm ;;
    *) echo "$1" ;;
  esac
}

# Installs the package and the compositor inside the image this script runs in.
in_container() {
  install=$1
  format=$(format_of "$install")
  # The packages root has one directory per format, matching dist/.
  packages=$2/$format
  case $format in
    deb) pattern="$packages"/dsh-adw_*.deb ;;
    rpm) pattern="$packages"/dsh-adw-*.rpm ;;
    pacman) pattern="$packages"/dsh-adw-*.pkg.tar.zst ;;
    *)
      echo "unknown installer: $install" >&2
      exit 1
      ;;
  esac

  # Only these downloads take the mirror; the tests see the real sources.
  # Absent in CI, where the image keeps its own sources.
  if [ -f /cn-mirror.sh ]; then
    sh /cn-mirror.sh apply
    restore_sources="sh /cn-mirror.sh restore"
  else
    restore_sources=:
  fi
  case $install in
    apt)
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      # The rest is this script's, not the app's: gsettings and the a11y bus
      # for the tests, and ca-certificates because a cold run downloads the
      # runtime and glib-networking refuses TLS with an empty trust store.
      apt-get install -y -qq --no-install-recommends \
        $pattern weston dbus libglib2.0-bin at-spi2-core \
        ca-certificates >/dev/null
      ;;
    dnf)
      # at-spi2-core carries the accessibility bus; dbus-run-session lives in
      # dbus-daemon on Fedora and in dbus elsewhere.
      dnf -y -q --setopt=install_weak_deps=False install \
        $pattern weston dbus-daemon glib2 at-spi2-core \
        ca-certificates >/dev/null
      ;;
    pacman)
      # -Syu, not -Sy: a rolling mirror drops the versions it no longer serves.
      pacman -Syu --noconfirm >/dev/null
      # -U: the package is a local file, not a repository target.
      pacman -U --noconfirm --needed $pattern >/dev/null
      pacman -S --noconfirm --needed weston dbus glib2 at-spi2-core \
        ca-certificates >/dev/null
      ;;
  esac
  $restore_sources

  # Every test gets its own session buses, including the accessibility one.
  # -m pytest, never bin/pytest: that shebang names a path on the caller's host.
  # --confcutdir keeps pytest from loading tests/conftest.py (which dispatches
  # sandboxes and expects a source-tree build).
  tests_root=${SMOKE_TESTS_ROOT:-$(cd "$here/../../tests" && pwd)}
  pyproject=${SMOKE_PYPROJECT:-$(cd "$here/../.." && pwd)/pyproject.toml}
  tests=$tests_root/ci/package
  locales=${SMOKE_LOCALES-true}
  case $locales in
    true) marker_expr="suite_package" ;;
    false) marker_expr="suite_package and not suite_package_locales" ;;
    *)
      echo "SMOKE_LOCALES must be 'true' or 'false', got: $locales" >&2
      exit 1
      ;;
  esac
  PYTHONPATH=$prepared/pyfiles:$tests_root dbus-run-session -- \
    "$prepared/python/current/bin/python3" -m pytest \
    "$tests" --ignore="$tests/test_install_script.py" \
    -c "$pyproject" \
    -m "$marker_expr" --enforce-duration \
    --confcutdir="$tests" -p common.duration_guard.plugin \
    -q -p no:cacheprovider
}

if [ $# -gt 0 ]; then
  in_container "$@"
  exit 0
fi

dist=${DIST:-dist}
runtime=${RUNTIME:-podman}
repo=$(cd "$here/../.." && pwd)
images=$here/smoke-images.jsonl

[ -d "$dist" ] || {
  echo "no packages in $dist; run 'just package::build' first" >&2
  exit 1
}
dist=$(cd "$dist" && pwd)
command -v "$runtime" >/dev/null || {
  echo "$runtime is required" >&2
  exit 1
}

# The interpreter and the test dependencies are built here and mounted in: the
# images carry neither, and installing them once per image would be slower.
prepared=${SMOKE_PREPARED_HOST:-${XDG_CACHE_HOME:-$HOME/.cache}/dsh-adw/smoke}
if [ ! -d "$prepared/python/current" ]; then
  echo "preparing $prepared"
  sh "$here/smoke-prepare.sh" "$prepared"
fi

# The built-in runtime, prepared the way package-smoke.yml's prepare job does
# it. The 30 s budget measures the page, not a 1.4 GB download, so the download
# happens here and every run afterwards starts warm.
runtime_cache=${RUNTIME_CACHE:-$prepared/seed/dsh-adw/runtime}
case $runtime_cache in
  */dsh-adw/runtime) ;;
  *)
    echo "RUNTIME_CACHE must end in /dsh-adw/runtime: $runtime_cache" >&2
    exit 1
    ;;
esac
if [ ! -f "$runtime_cache/.complete" ]; then
  echo "preparing the runtime in $runtime_cache"
  XDG_DATA_HOME=${runtime_cache%/dsh-adw/runtime} zig build e2e-runtime
fi

set -- run --rm \
  -v "$here/smoke.sh:/smoke.sh:ro" \
  -v "$here/cn-mirror.sh:/cn-mirror.sh:ro" \
  -v "$repo/tests:/tests:ro" \
  -v "$repo/pyproject.toml:/pyproject.toml:ro" \
  -v "$dist:/pkg:ro" \
  -v "$prepared:/opt/smoke:ro" \
  -v "$runtime_cache:/runtime-cache:ro" \
  -e SMOKE_TESTS_ROOT=/tests \
  -e SMOKE_PYPROJECT=/pyproject.toml \
  -e RUNTIME_CACHE=/runtime-cache \
  -e "DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-}"

failed=
while IFS= read -r entry; do
  image=$(printf '%s' "$entry" | sed -n 's/.*"image": *"\([^"]*\)".*/\1/p')
  install=$(printf '%s' "$entry" | sed -n 's/.*"install": *"\([^"]*\)".*/\1/p')
  locales=$(printf '%s' "$entry" | sed -n 's/.*"locales": *\([a-z0-9_]*\)[[:space:],}].*/\1/p')
  [ -n "$image" ] || continue
  case $locales in
    true | false) ;;
    *)
      echo "invalid or missing 'locales' field in $images: $entry" >&2
      exit 1
      ;;
  esac
  format=$(format_of "$install")
  echo "==> $image"
  # A missing directory would otherwise surface as dpkg's confusing
  # "Unsupported file /pkg/deb/dsh-adw_*.deb".
  ls "$dist/$format" >/dev/null 2>&1 || {
    echo "no $format package in $dist/$format" >&2
    exit 1
  }
  "$runtime" "$@" -e "SMOKE_LOCALES=$locales" "$image" sh /smoke.sh "$install" /pkg ||
    failed="$failed $image"
done <"$images"

[ -z "$failed" ] || {
  echo "failed:$failed" >&2
  exit 1
}
