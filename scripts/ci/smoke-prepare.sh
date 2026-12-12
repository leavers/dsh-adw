#!/bin/sh
# Prepares the interpreter and the test dependencies scripts/ci/smoke needs, into
# one directory that CI caches and every distribution mounts at /opt/smoke. The
# images themselves install nothing but the package.
#
# The host's python cannot be used: the tests run inside the package's own
# image, whose glibc and python are whatever that distribution ships. uv's
# standalone build works on all of them.
set -eu

out=${1:?usage: smoke-prepare.sh <out-dir>}
repo=$(cd "$(dirname "$0")/../.." && pwd)
rm -rf "$out"
mkdir -p "$out"

export UV_PYTHON_INSTALL_DIR="$out/python"
uv python install 3.15 --no-bin
# uv's own version alias names an absolute path, which the containers mount
# elsewhere; keep one relative link instead.
rm -f "$out/python/cpython-3.15-$"*
ln -sfn "$(cd "$out/python" && ls -d cpython-3.15.*-*)" "$out/python/current"

# --target, not a venv: a venv bakes absolute paths into pyvenv.cfg and its
# bin/python symlink, and the containers mount this tree somewhere else.
uv export --locked --project "$repo" --no-emit-project --no-header \
  --format requirements-txt >"$out/requirements.txt"
uv pip install --python "$out/python/current/bin/python3" \
  --target "$out/pyfiles" -r "$out/requirements.txt"

rm -rf "$out/python/.temp" "$out/python/.lock"
