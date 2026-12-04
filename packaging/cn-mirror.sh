#!/bin/sh
# Points this container's package manager at a mirror in mainland China for one
# download, then puts the distribution's own sources back.
#
# Opt-in through DSH_ADW_CN_MIRROR=1, and never left in place: an image built
# here runs on GitHub, where the distribution's own sources are the fast ones.
# The Dockerfiles call `restore` in the same layer for that reason.
#
# Usage: cn-mirror.sh apply|restore
set -eu

# Aliyun first: it still carries the older Fedora releases the checks target.
fedora_mirror=https://mirrors.aliyun.com/fedora
arch_mirror=https://mirrors.aliyun.com/archlinux
debian_mirror=https://mirrors.tuna.tsinghua.edu.cn/debian
debian_security_mirror=https://mirrors.tuna.tsinghua.edu.cn/debian-security
ubuntu_mirror=https://mirrors.tuna.tsinghua.edu.cn/ubuntu
ubuntu_security_mirror=https://mirrors.tuna.tsinghua.edu.cn/ubuntu
# One "<saved> <original>" line per rewritten file, so restore needs no guessing.
manifest=/tmp/cn-mirror.manifest

save() {
  cp "$1" "/tmp/cn-mirror.$(basename "$1")"
  echo "/tmp/cn-mirror.$(basename "$1") $1" >>"$manifest"
}

apply() {
  : >"$manifest"
  for repo in /etc/yum.repos.d/fedora.repo /etc/yum.repos.d/fedora-updates.repo; do
    [ -f "$repo" ] || continue
    save "$repo"
    # A metalink is a list of Fedora's own mirrors, which wins over any
    # baseurl; disabling it is what makes dnf take the pinned one.
    sed -i -e 's|^metalink=|#metalink=|' \
      -e "s|^#baseurl=http://download.example/pub/fedora/linux|baseurl=$fedora_mirror|" \
      "$repo"
  done
  if [ -f /etc/apt/sources.list.d/debian.sources ]; then
    save /etc/apt/sources.list.d/debian.sources
    # Security first: it is a subpath of the main archive.
    sed -i -e "s|http://deb.debian.org/debian-security|$debian_security_mirror|" \
      -e "s|http://deb.debian.org/debian|$debian_mirror|" \
      /etc/apt/sources.list.d/debian.sources
  fi
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    save /etc/apt/sources.list.d/ubuntu.sources
    # Ubuntu keeps both archives in one file, and security is a subpath here
    # too, so it is replaced first.
    sed -i -e "s|http://security.ubuntu.com/ubuntu|$ubuntu_security_mirror|" \
      -e "s|http://archive.ubuntu.com/ubuntu|$ubuntu_mirror|" \
      /etc/apt/sources.list.d/ubuntu.sources
  fi
  if [ -f /etc/pacman.d/mirrorlist ]; then
    save /etc/pacman.d/mirrorlist
    printf 'Server = %s/$repo/os/$arch\n' "$arch_mirror" \
      >/etc/pacman.d/mirrorlist
  fi
}

restore() {
  [ -f "$manifest" ] || return 0
  while read -r saved original; do
    cp "$saved" "$original"
    rm -f "$saved"
  done <"$manifest"
  rm -f "$manifest"
}

case ${1:-} in
  apply)
    case ${DSH_ADW_CN_MIRROR:-} in
      "" | 0) ;;
      1) apply ;;
      *)
        echo "unknown DSH_ADW_CN_MIRROR: $DSH_ADW_CN_MIRROR" >&2
        exit 2
        ;;
    esac
    ;;
  restore) restore ;;
  *)
    echo "usage: cn-mirror.sh apply|restore" >&2
    exit 2
    ;;
esac
