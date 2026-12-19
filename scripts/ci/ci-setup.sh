#!/bin/sh
# Installs what one check needs on an ubuntu-26.04 runner. Called by
# .github/workflows/checks.yml; nothing here belongs in the packaging image,
# which only builds packages against the supported library floor.
#
# Usage: ci-setup.sh format|static|health|unit-tests|ci-weston|ci-mutter
set -eu

target=${1:?usage: ci-setup.sh format|static|health|unit-tests|ci-weston|ci-mutter}

# The runner image removes /var/cache/apt/archives after every install, so the
# downloaded .deb files go here instead and the cache action restores them.
apt_cache=${DSH_ADW_APT_CACHE:-$HOME/.cache/dsh-adw/apt}
# Tarballs and unpacked trees for the tools Ubuntu does not package.
tool_cache=${DSH_ADW_TOOL_CACHE:-$HOME/.cache/dsh-adw/tools}
bin_dir=$HOME/.local/bin
mkdir -p "$apt_cache/partial" "$tool_cache" "$bin_dir"
# The tools land in $bin_dir, which the later steps get from GITHUB_PATH; the
# script needs them on its own PATH first.
PATH="$bin_dir:$PATH"
export PATH

apt_install() {
  sudo apt-get -o Dir::Cache::archives="$apt_cache" -y \
    --no-install-recommends install "$@"
}

# Downloads one pinned binary and checks its digest. A cached tarball is
# verified too, so a poisoned or truncated cache entry cannot get through.
fetch() {
  url=$1 dest=$2 digest=$3
  if [ ! -f "$dest" ] || ! echo "$digest  $dest" | sha256sum -c - >/dev/null 2>&1; then
    curl -fsSL --retry 3 -o "$dest" "$url"
  fi
  echo "$digest  $dest" | sha256sum -c - >/dev/null
}

# The archive's single binary goes to $bin_dir under its tool name.
unpack() {
  tar -xzf "$1" -C "$tool_cache"
  install -m 0755 "$tool_cache/$2" "$bin_dir/$3"
}

zig_version=0.17.1
zig_sha256=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a

install_uv() {
  fetch https://github.com/astral-sh/uv/releases/download/0.13.12/uv-x86_64-unknown-linux-gnu.tar.gz \
    "$tool_cache/uv.tar.gz" \
    0bc2e0afabc7791518b20545e54bc5dec8c401b4063ce4b5060133a73210f8ee
  unpack "$tool_cache/uv.tar.gz" uv-x86_64-unknown-linux-gnu/uv uv
}

# The three projects need Python 3.15, which the runner does not have.
install_python() {
  uv python install 3.15 --no-bin
}

# Ubuntu's blueprint-compiler is 0.19: it has no working `lint`, which would
# silently disable the gtk-rules lint, and its `format` disagrees with 0.22.
# It needs PyGObject, which comes from the distribution rather than pip.
install_blueprint() {
  apt_install python3-gi python3-pip gir1.2-gtk-4.0 gir1.2-adw-1
  python3 -m pip install -q --break-system-packages --no-deps \
    blueprint-compiler==0.22.2
}

# `just --fmt --check` is stable from 1.50; Ubuntu ships 1.45.
install_just() {
  fetch https://github.com/casey/just/releases/download/1.59.0/just-1.59.0-x86_64-unknown-linux-musl.tar.gz \
    "$tool_cache/just.tar.gz" \
    409044617b6f06517c1035e55ca38c8c856ff8b650e41bc2aa1ef82d5903a23e
  unpack "$tool_cache/just.tar.gz" just just
}

install_zig() {
  fetch "https://ziglang.org/download/$zig_version/zig-x86_64-linux-$zig_version.tar.xz" \
    "$tool_cache/zig.tar.xz" "$zig_sha256"
  mkdir -p "$tool_cache/zig"
  tar -xJf "$tool_cache/zig.tar.xz" -C "$tool_cache/zig" --strip-components=1
  ln -sfn "$tool_cache/zig/zig" "$bin_dir/zig"
}

install_build_tools() {
  install_uv
  install_python
  install_blueprint
  install_just
  install_zig
  # What build.zig links against, and the msgfmt it runs.
  apt_install libgtk-4-dev libadwaita-1-dev libsoup-3.0-dev \
    libwebkitgtk-6.0-dev gettext pkg-config
}

install_ci_test_deps() {
  install_build_tools
  apt_install "$@" dbus libglib2.0-bin at-spi2-core ca-certificates glib-networking
}

sudo apt-get -qq update

# Every target syncs the code-health environment, and tree-sitter has no wheel
# for Python 3.15, so uv builds it from source: that needs a compiler and the C
# headers, which none of the targets' own packages guarantee.
apt_install gcc libc6-dev

case "$target" in
  format)
    install_uv
    install_python
    install_blueprint
    install_just
    install_zig
    # Ubuntu has no tombi or dockerfmt, and its shfmt is older than the one
    # developers run, so all three are pinned upstream.
    fetch https://github.com/mvdan/sh/releases/download/v3.14.1/shfmt_v3.14.1_linux_amd64 \
      "$tool_cache/shfmt" \
      76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf
    install -m 0755 "$tool_cache/shfmt" "$bin_dir/shfmt"
    fetch https://github.com/tombi-toml/tombi/releases/download/v1.11.3/tombi-cli-1.11.3-x86_64-unknown-linux-musl.tar.gz \
      "$tool_cache/tombi.tar.gz" \
      36672279d05f093455f01fa5a2799a8cc2162a9195cbbb23f0f8d1107d0de497
    unpack "$tool_cache/tombi.tar.gz" tombi-cli-1.11.3-x86_64-unknown-linux-musl/tombi tombi
    fetch https://github.com/reteps/dockerfmt/releases/download/v0.6.0/dockerfmt-v0.6.0-linux-amd64.tar.gz \
      "$tool_cache/dockerfmt.tar.gz" \
      c77c7fe6c068de8d2132cbc00b3d17e53e8bcd0ae2bb14f0dadf42c8f6206247
    unpack "$tool_cache/dockerfmt.tar.gz" dockerfmt dockerfmt
    ;;
  static | unit-tests)
    install_build_tools
    ;;
  ci-weston)
    install_ci_test_deps weston
    ;;
  ci-mutter)
    install_ci_test_deps mutter pipewire wireplumber gstreamer1.0-tools \
      gstreamer1.0-pipewire gstreamer1.0-plugins-base gstreamer1.0-plugins-good \
      zbar-tools
    ;;
  health)
    install_uv
    install_python
    install_blueprint
    install_just
    # The gtk-rules check reads the introspection XML to resolve inherited
    # properties. Without it, every `bind template.<x>` becomes a finding.
    apt_install libgtk-4-dev libadwaita-1-dev libgirepository1.0-dev pkg-config
    ;;
  *)
    echo "unknown target: $target" >&2
    exit 2
    ;;
esac

# Drop root-owned apt lock/partial dirs so actions/cache can archive $apt_cache.
sudo rm -rf "$apt_cache/partial" "$apt_cache/lock"
sudo chmod -R a+rX "$apt_cache"

# The tools live in $bin_dir, which is not on PATH for the later steps.
echo "$bin_dir" >>"${GITHUB_PATH:-/dev/stdout}"
