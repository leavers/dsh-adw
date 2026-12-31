#!/bin/sh
# Points this container's package manager at a mirror in mainland China for one
# download, then puts the distribution's own sources back.
#
# Opt-in through DSH_ADW_CN_MIRROR=1, and never left in place: an image built
# here runs on GitHub, where the distribution's own sources are the fast ones.
# The Dockerfiles call `restore` in the same layer for that reason.
#
# Usage: cn-mirror.sh apply|restore|run-step <label> <command>...
#
# run-step runs one command with start/end timing and a 5 s heartbeat while it
# is still busy, so long downloads never look stuck.
set -eu

# Aliyun first: it still carries the older Fedora releases the checks target.
fedora_mirror=https://mirrors.aliyun.com/fedora
fedora_mirror_fallback=https://mirrors.tuna.tsinghua.edu.cn/fedora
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

run_step() {
  label=$1
  shift
  start=$(date +%s)
  echo "$label started"
  # setsid without -- so dash/builtins never parse a leading '-' option wrong.
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" &
  else
    "$@" &
  fi
  pid=$!
  hb=
  (
    sleeper=
    trap 'trap - TERM INT; kill "${sleeper:-}" 2>/dev/null || true; exit 0' TERM INT
    while :; do
      sleep 5 &
      sleeper=$!
      wait "$sleeper" 2>/dev/null || true
      elapsed=$(($(date +%s) - start))
      echo "$label still running (${elapsed}s)" >&2
    done
  ) &
  hb=$!
  terminate() {
    kill "$hb" 2>/dev/null || true
    # POSIX kill takes the group as kill -TERM -PGID; dash rejects -- -PGID.
    kill -TERM "-$pid" 2>/dev/null || kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    wait "$hb" 2>/dev/null || true
    exit "$1"
  }
  trap 'terminate 143' TERM
  trap 'terminate 130' INT
  rc=0
  wait "$pid" || rc=$?
  trap - TERM INT
  kill "$hb" 2>/dev/null || true
  wait "$hb" 2>/dev/null || true
  elapsed=$(($(date +%s) - start))
  if [ "$rc" -ne 0 ]; then
    echo "$label failed after ${elapsed}s (exit $rc)" >&2
    return "$rc"
  fi
  echo "$label done in ${elapsed}s"
}

apply() {
  : >"$manifest"
  fedora_repos=
  for repo in /etc/yum.repos.d/fedora.repo /etc/yum.repos.d/fedora-updates.repo; do
    [ -f "$repo" ] || continue
    save "$repo"
    # A metalink is a list of Fedora's own mirrors, which wins over any
    # baseurl; disabling it is what makes dnf take the pinned ones. dnf5 reads
    # a whitespace-separated baseurl list in failover order; retries=5 in
    # dnf.conf retries both after a transient TLS error.
    sed -i -e 's|^metalink=|#metalink=|' \
      -e "s|^#baseurl=http://download.example/pub/fedora/linux\(.*\)|baseurl=$fedora_mirror\1 $fedora_mirror_fallback\1|" \
      "$repo"
    fedora_repos=1
  done
  if [ -n "$fedora_repos" ] && [ -f /etc/dnf/dnf.conf ]; then
    save /etc/dnf/dnf.conf
    if grep -q '^retries=' /etc/dnf/dnf.conf; then
      sed -i 's|^retries=.*|retries=5|' /etc/dnf/dnf.conf
    elif grep -q '^\[main\]' /etc/dnf/dnf.conf; then
      sed -i '/^\[main\]/a retries=5' /etc/dnf/dnf.conf
    else
      if [ -s /etc/dnf/dnf.conf ] && [ -n "$(tail -c 1 /etc/dnf/dnf.conf)" ]; then
        printf '\n' >>/etc/dnf/dnf.conf
      fi
      printf 'retries=5\n' >>/etc/dnf/dnf.conf
    fi
  fi
  if [ -n "$fedora_repos" ]; then
    echo "cn-mirror: Fedora repos use $fedora_mirror (fallback $fedora_mirror_fallback), retries=5"
  fi
  if [ -f /etc/apt/sources.list.d/debian.sources ]; then
    save /etc/apt/sources.list.d/debian.sources
    # Security first: it is a subpath of the main archive.
    sed -i -e "s|http://deb.debian.org/debian-security|$debian_security_mirror|" \
      -e "s|http://deb.debian.org/debian|$debian_mirror|" \
      /etc/apt/sources.list.d/debian.sources
    echo "cn-mirror: Debian sources use $debian_mirror (security $debian_security_mirror)"
  fi
  if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then
    save /etc/apt/sources.list.d/ubuntu.sources
    # Ubuntu keeps both archives in one file, and security is a subpath here
    # too, so it is replaced first.
    sed -i -e "s|http://security.ubuntu.com/ubuntu|$ubuntu_security_mirror|" \
      -e "s|http://archive.ubuntu.com/ubuntu|$ubuntu_mirror|" \
      /etc/apt/sources.list.d/ubuntu.sources
    echo "cn-mirror: Ubuntu sources use $ubuntu_mirror (security $ubuntu_security_mirror)"
  fi
  if [ -f /etc/pacman.d/mirrorlist ]; then
    save /etc/pacman.d/mirrorlist
    printf 'Server = %s/$repo/os/$arch\n' "$arch_mirror" \
      >/etc/pacman.d/mirrorlist
    echo "cn-mirror: Arch mirrorlist uses $arch_mirror"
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
      "" | 0)
        echo "cn-mirror: DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-unset}; keeping the distribution's default package sources (set DSH_ADW_CN_MIRROR=1 for mainland China mirrors)"
        ;;
      1) apply ;;
      *)
        echo "unknown DSH_ADW_CN_MIRROR: $DSH_ADW_CN_MIRROR" >&2
        exit 2
        ;;
    esac
    ;;
  restore) restore ;;
  run-step)
    [ $# -ge 3 ] || {
      echo "usage: cn-mirror.sh run-step <label> <command>..." >&2
      exit 2
    }
    label=$2
    shift 2
    run_step "$label" "$@"
    ;;
  *)
    echo "usage: cn-mirror.sh apply|restore|run-step <label> <command>..." >&2
    exit 2
    ;;
esac
