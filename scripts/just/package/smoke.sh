#!/bin/sh
# Install each built package on its distribution and verify headless rendering.
set -eu

usage() {
  cat <<'EOF'
just package::smoke — Install each built package on its distribution and verify headless rendering.

Usage:
  just package::smoke

Options:
  -h, --help   Show this help message and exit

Examples:
  just package::smoke
EOF
}

for arg in "$@"; do
  case "$arg" in
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "package::smoke: unexpected argument: $arg" >&2
      usage >&2
      exit 2
      ;;
  esac
done

exec sh scripts/ci/smoke.sh
