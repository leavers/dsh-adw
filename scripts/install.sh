#!/bin/sh
# Install dsh-adw from a GitHub release into ~/.local, for the current user.
set -eu

repo=leavers/dsh-adw
version=${DSH_ADW_VERSION:-latest}
base_url=${DSH_ADW_BASE_URL:-https://github.com/$repo/releases}
prefix=${DSH_ADW_PREFIX:-$HOME/.local}
layout=${DSH_ADW_LAYOUT:-tree}

die() {
  echo "dsh-adw: $*" >&2
  exit 1
}

# Removal takes the same layout and prefix as the install that created the files.
action=install
case ${1:-} in
  --uninstall) action=uninstall ;;
  --purge) action=purge ;;
  "") ;;
  *) die "usage: install.sh [--uninstall | --purge]" ;;
esac

# tree keeps the whole install in one directory; xdg spreads it over the
# standard prefix directories so other tools see the files where they expect.
case "$layout" in
  tree) app_dir=$prefix/opt/dsh-adw ;;
  xdg) app_dir= ;;
  *) die "DSH_ADW_LAYOUT must be 'tree' or 'xdg', not '$layout'" ;;
esac

# The desktop entry is rewritten with sed, so a prefix with these characters
# would corrupt the install.
case "$prefix" in
  *" "*) die "DSH_ADW_PREFIX must not contain spaces: $prefix" ;;
  *"|"*) die "DSH_ADW_PREFIX must not contain '|': $prefix" ;;
  *"&"*) die "DSH_ADW_PREFIX must not contain '&': $prefix" ;;
  *"\\"*) die "DSH_ADW_PREFIX must not contain '\\': $prefix" ;;
esac

# The application's own directories, wherever the prefix put the files.
data_home=${XDG_DATA_HOME:-$HOME/.local/share}
cache_home=${XDG_CACHE_HOME:-$HOME/.cache}
desktop=$prefix/share/applications/io.github.leavers.dsh-adw.desktop
schemas=$prefix/share/glib-2.0/schemas
schema=$schemas/io.github.leavers.dsh-adw.gschema.xml

# Removal needs the layout and the prefix, not a download or a full runtime.
if [ "$action" != install ]; then
  # The tree only exists under that layout; an empty operand is an error in some rm.
  rm -rf "$prefix/bin/dsh-adw"
  if [ -n "$app_dir" ]; then rm -rf "$app_dir"; fi
  rm -f "$desktop" "$schema"
  rm -f "$prefix/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg" \
    "$prefix/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg"
  # The catalogues live inside the tree, but beside it under the xdg layout.
  if [ "$layout" = xdg ]; then
    rm -f "$prefix/share/locale/en/LC_MESSAGES/dsh-adw.mo" \
      "$prefix/share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo"
  fi
  # The application publishes the same schema into the data home at runtime, so
  # an install under another prefix leaves a second copy behind.
  rm -f "$data_home/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml"
  # Recompiling reads the directory that still exists; a directory we emptied
  # would otherwise keep a cache listing a schema that is gone.
  recompile() {
    if [ -z "$(find "$1" -maxdepth 1 -name '*.gschema.xml' 2>/dev/null || true)" ]; then
      rm -f "$1/gschemas.compiled"
      return 0
    fi
    command -v glib-compile-schemas >/dev/null 2>&1 || return 0
    glib-compile-schemas "$1" || true
  }
  recompile "$schemas"
  recompile "$data_home/glib-2.0/schemas"
  # Regenerate the icon cache from whatever is left, so it stops listing an
  # icon that is gone; without the tool, only a cache we alone filled goes.
  icons=$prefix/share/icons/hicolor
  if [ -d "$icons" ]; then
    if command -v gtk4-update-icon-cache >/dev/null 2>&1; then
      gtk4-update-icon-cache -f -t "$icons" >/dev/null 2>&1 || rm -f "$icons/icon-theme.cache"
    elif [ -z "$(find "$icons" -mindepth 2 -name '*.svg' 2>/dev/null || true)" ]; then
      rm -f "$icons/icon-theme.cache"
    fi
  fi
  # Only the user data and cache are ours alone; the settings themselves live
  # in dconf and are left for the user to clear.
  if [ "$action" = purge ]; then
    rm -rf "$data_home/dsh-adw" "$cache_home/dsh-adw"
  fi
  echo "Removed dsh-adw from $prefix"
  if [ "$action" = purge ]; then
    echo "Removed $data_home/dsh-adw and $cache_home/dsh-adw"
  fi
  exit 0
fi

# Maps a requirement to the package that provides it, for the detected manager.
package_of() {
  case "$mgr/$1" in
    apt/gtk4) echo libgtk-4-1 ;;
    apt/adw) echo libadwaita-1-0 ;;
    apt/webkit) echo libwebkitgtk-6.0-4 ;;
    apt/glib-compile-schemas) echo libglib2.0-bin ;;
    dnf/adw | pacman/adw) echo libadwaita ;;
    dnf/webkit | pacman/webkit) echo webkitgtk-6.0 ;;
    dnf/glib-compile-schemas | pacman/glib-compile-schemas) echo glib2 ;;
    zypper/gtk4) echo gtk4 ;;
    zypper/adw) echo libadwaita-1-0 ;;
    zypper/webkit) echo webkitgtk-6.0 ;;
    zypper/glib-compile-schemas) echo glib2-tools ;;
    *) echo "$1" ;;
  esac
}

# Prints one install command for the missing requirements, when the manager is known.
suggest() {
  if [ -z "$mgr" ]; then
    echo "install the packages that provide:$missing"
    return
  fi
  packages=
  for need in $missing; do
    packages="$packages $(package_of "$need")"
  done
  case "$mgr" in
    pacman) echo "sudo pacman -S$packages" ;;
    *) echo "sudo $mgr install$packages" ;;
  esac
}

mgr=
for candidate in apt dnf pacman zypper; do
  if command -v "$candidate" >/dev/null 2>&1; then
    mgr=$candidate
    break
  fi
done

case "$(uname -s)" in
  Linux) ;;
  *) die "dsh-adw runs on Linux only." ;;
esac

case "$(uname -m)" in
  x86_64 | amd64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  i?86) die "dsh-adw does not publish 32-bit builds; use a 64-bit system." ;;
  *) die "unsupported architecture: $(uname -m)" ;;
esac

# Fail before downloading anything when the installer or the runtime is incomplete.
missing=
for tool in glib-compile-schemas sha256sum tar gzip mktemp; do
  command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if command -v curl >/dev/null 2>&1; then
  downloader=curl
elif command -v wget >/dev/null 2>&1; then
  downloader=wget
else
  missing="$missing curl"
fi
# ldconfig is often absent from a regular user's PATH; the loader error covers that case.
if command -v ldconfig >/dev/null 2>&1; then
  libraries=$(ldconfig -p 2>/dev/null || true)
  for library in libgtk-4.so.1:gtk4 libadwaita-1.so.0:adw libwebkitgtk-6.0.so.4:webkit; do
    case "$libraries" in
      *"${library%%:*} "*) ;;
      *) missing="$missing ${library#*:}" ;;
    esac
  done
fi
if [ -n "$missing" ]; then
  echo "dsh-adw: missing:$missing" >&2
  echo "dsh-adw: $(suggest)" >&2
  exit 1
fi

case "$version" in
  latest) release=latest/download ;;
  *) release=download/$version ;;
esac
url=$base_url/$release/dsh-adw-linux-$arch.tar.gz
archive=dsh-adw-linux-$arch.tar.gz

temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT

# Keep the release file names: the published .sha256 lists them verbatim.
echo "Downloading $url"
if [ "$downloader" = curl ]; then
  curl -fsSL "$url" -o "$temp/$archive" || die "download failed"
  curl -fsSL "$url.sha256" -o "$temp/$archive.sha256" || die "download failed"
else
  wget -q "$url" -O "$temp/$archive" || die "download failed"
  wget -q "$url.sha256" -O "$temp/$archive.sha256" || die "download failed"
fi
(cd "$temp" && sha256sum -c "$archive.sha256" >/dev/null) || die "checksum mismatch"

staged=$prefix/.dsh-adw.new
rm -rf "$staged"
mkdir -p "$staged"
tar -xzf "$temp/$archive" -C "$staged" || die "cannot extract the archive"

desktop=$prefix/share/applications/io.github.leavers.dsh-adw.desktop
schemas=$prefix/share/glib-2.0/schemas
mkdir -p "$prefix/bin" "$prefix/share/applications" "$prefix/share/icons/hicolor/scalable/apps" "$schemas"

if [ "$layout" = tree ]; then
  mkdir -p "$prefix/opt"
  # Move the old tree aside first, so an interrupted install leaves a usable copy.
  previous=$prefix/.dsh-adw.old
  rm -rf "$previous"
  if [ -d "$app_dir" ]; then mv "$app_dir" "$previous"; fi
  if ! mv "$staged" "$app_dir"; then
    if [ -d "$previous" ]; then mv "$previous" "$app_dir"; fi
    die "cannot install into $app_dir"
  fi
  rm -rf "$previous"
  ln -sfn "$app_dir/bin/dsh-adw" "$prefix/bin/dsh-adw"
  cp "$app_dir/share/applications/io.github.leavers.dsh-adw.desktop" "$desktop"
  cp "$app_dir/share/icons/hicolor/scalable/apps/"*.svg \
    "$prefix/share/icons/hicolor/scalable/apps/"
  cp "$app_dir/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml" "$schemas/"
else
  # The archive already uses the prefix layout, so it lands in place. The
  # binary must be a real file, not a symlink: it finds its catalogs and
  # schemas relative to /proc/self/exe.
  cp -a "$staged/share/." "$prefix/share/"
  mv -f "$staged/bin/dsh-adw" "$prefix/bin/dsh-adw"
fi
rm -rf "$staged"

sed -i "s|^Exec=dsh-adw|Exec=$prefix/bin/dsh-adw|" "$desktop"
# Publish the schema under XDG_DATA_HOME so gsettings and dconf-editor see it.
glib-compile-schemas "$schemas"

if command -v gtk4-update-icon-cache >/dev/null 2>&1; then
  gtk4-update-icon-cache -f -t "$prefix/share/icons/hicolor" >/dev/null 2>&1 || true
fi

echo "Installed dsh-adw to $prefix/bin/dsh-adw"
case ":$PATH:" in
  *":$prefix/bin:"*) echo "Run it with: dsh-adw" ;;
  *)
    echo "Add $prefix/bin to PATH to run dsh-adw, for example:"
    echo "  export PATH=\"$prefix/bin:\$PATH\""
    ;;
esac
