#!/bin/sh
# Build deb, rpm, and pacman packages into dist/<format>/.
set -eu

usage() {
  cat <<'EOF'
just package::build — Build deb, rpm, and pacman packages into dist/<format>/.

Usage:
  just package::build <deb|rpm|pacman|all>... [--runtime auto|host|podman]

Options:
  --runtime MODE   Where to run package tools: auto (default), host, or podman
  -h, --help       Show this help message and exit

Examples:
  just package::build deb
  just package::build all
  just package::build deb rpm --runtime podman
EOF
}

die() {
  echo "package::build: $*" >&2
  exit 2
}

tool_for() {
  case "$1" in
    deb) echo dpkg-deb ;;
    rpm) echo rpmbuild ;;
    pacman) echo makepkg ;;
  esac
}

run_podman_format() {
  format=$1
  case "$format" in
    deb)
      image=registry.fedoraproject.org/fedora:42
      # Rootless podman maps the container's root onto the host user,
      # so the archives come back owned by them.
      setup='dnf -y -q install dpkg binutils'
      build='sh scripts/ci/build-deb.sh zig-out /dist/deb'
      ;;
    rpm)
      image=registry.fedoraproject.org/fedora:42
      setup='dnf -y -q install rpm-build binutils cpio'
      build='sh scripts/ci/build-rpm.sh zig-out /dist/rpm'
      ;;
    pacman)
      image=archlinux:base
      # makepkg refuses to run as root, so the container starts as root to
      # install fakeroot, then hands a copy of the tree to a normal user. /dist
      # has to be theirs too, or the staging directory root created cannot be cleaned.
      setup='pacman -Syu --noconfirm -q fakeroot && useradd -m builder &&
        cp -a /src /tmp/src && chown -R builder /tmp/src /dist'
      build='su builder -c "sh /tmp/src/scripts/ci/build-pacman.sh /tmp/src/zig-out /dist/pacman"; chown -R 0:0 /dist'
      ;;
  esac
  # Each script needs its own distribution's package manager, so the container
  # is chosen per format rather than once for the run.
  podman run --rm \
    -e HOME=/tmp \
    -e "DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-}" \
    -v "$PWD:/src:ro" \
    -v "$PWD/dist:/dist" \
    -w /src \
    "$image" \
    sh -c "sh /src/scripts/ci/cn-mirror.sh apply; $setup; sh /src/scripts/ci/cn-mirror.sh restore; $build"
}

targets=""
runtime=auto
while [ $# -gt 0 ]; do
  case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    --runtime)
      [ $# -ge 2 ] || die "--runtime needs a value"
      runtime=$2
      shift 2
      ;;
    --runtime=*)
      runtime=${1#--runtime=}
      shift
      ;;
    -*)
      die "unknown option: $1 (run with --help for usage)"
      ;;
    *)
      targets="$targets $1"
      shift
      ;;
  esac
done

[ -n "$targets" ] || die "missing target (use deb, rpm, pacman, or all; run with --help for usage)"

case "$runtime" in
  auto | host | podman) ;;
  *) die "unknown runtime: $runtime (use auto, host, or podman)" ;;
esac

formats=""
for target in $targets; do
  case "$target" in
    all) formats="$formats deb rpm pacman" ;;
    deb | rpm | pacman) formats="$formats $target" ;;
    *) die "unknown target: $target (use deb, rpm, pacman, or all)" ;;
  esac
done

# auto keeps the whole run on one side: a host missing one tool would otherwise
# build two formats there and the third somewhere else.
if [ "$runtime" = auto ]; then
  runtime=host
  for format in $formats; do
    tool=$(tool_for "$format")
    command -v "$tool" >/dev/null || runtime=podman
  done
fi

if [ "$runtime" = host ]; then
  for format in $formats; do
    tool=$(tool_for "$format")
    command -v "$tool" >/dev/null || {
      echo "$tool is not installed; pass --runtime podman" >&2
      exit 1
    }
  done
fi

# A clean tree every time: the install step only adds files, so a removed icon
# or catalog would otherwise stay behind and still be packaged.
rm -rf zig-out dist
zig build -Dcpu=baseline -Doptimize=ReleaseSafe
mkdir -p dist

for format in $formats; do
  out=dist/$format
  if [ "$runtime" = host ]; then
    sh "scripts/ci/build-$format.sh" zig-out "$out"
  else
    run_podman_format "$format"
  fi
done

ls -l dist/*/*
