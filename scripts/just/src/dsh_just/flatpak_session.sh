#!/bin/sh
# Run the installed Flatpak image inside a private headless GNOME session, so
# checking it never takes over the display of whoever is sitting at the machine.
set -eu

app=io.github.leavers.dsh-adw
root=$(mktemp -d "${TMPDIR:-/tmp}/dsh-adw-flatpak.XXXXXX")
# The document portal may still be writing under $root/run when the session
# ends, so the first removal can lose a race against it.
trap 'rm -rf "$root" || { sleep 0.5; rm -rf "$root"; }; true' EXIT INT TERM

# The image is installed for the real user; only the app's own state is private.
# `flatpak run` finds installations through $HOME, so link that one path.
mkdir -p "$root/home/.local/share" "$root/run"
mkdir -p "$root/home/.var/app/$app/config/glib-2.0/settings"
chmod 700 "$root/run"
ln -s "$HOME/.local/share/flatpak" "$root/home/.local/share/flatpak"
# A fresh profile would let the Shell welcome dialog swallow the first input.
printf "[io/github/leavers/dsh-adw]\ndefault-mode='%s'\n" "${1:-none}" \
  >"$root/home/.var/app/$app/config/glib-2.0/settings/keyfile"
[ $# -eq 0 ] || shift

export HOME="$root/home" XDG_RUNTIME_DIR="$root/run"
# Accessibility has no registry on this private bus, and GTK aborts without it.
export GTK_A11Y=none ATSPI_DBUS_IMPLEMENTATION=dbus-daemon DSH_ADW_SESSION="$root"

# Not `exec`: that would replace this shell and leave the temporary HOME behind.
status=0
dbus-run-session -- sh -eu -c '
  dir=$DSH_ADW_SESSION
  shell() {
    gdbus call --session --dest org.gnome.Shell --object-path /org/gnome/Shell \
      --method org.gnome.Shell.Eval "$1"
  }
  echo "[org/gnome/shell]
welcome-dialog-last-shown-version='"'"'40.0'"'"'" \
    >>"$HOME/.var/app/io.github.leavers.dsh-adw/config/glib-2.0/settings/keyfile"

  gnome-shell --wayland --no-x11 --unsafe-mode \
    --wayland-display wayland-0 --headless --virtual-monitor 1280x800 \
    >"$dir/shell.log" 2>&1 &
  for _ in $(seq 300); do shell "1+1" >/dev/null 2>&1 && break; sleep 0.1; done
  shell "1+1" >/dev/null 2>&1 || { echo "Shell never answered; see $dir/shell.log" >&2; exit 1; }

  flatpak run --env=GTK_A11Y=none io.github.leavers.dsh-adw >"$dir/app.log" 2>&1 &
  app_pid=$!
  for _ in $(seq 300); do
    [ "$(shell "global.get_window_actors().length" 2>/dev/null)" = "(true, '"'"'0'"'"')" ] || break
    sleep 0.1
  done
  # The driving command runs while the app is up; without one, report the window.
  if [ $# -gt 0 ]; then sh -c "$*"; else shell "global.get_window_actors().map(a => a.meta_window.get_wm_class())"; fi

  # Killing the `flatpak run` client leaves the sandboxed process behind.
  flatpak kill io.github.leavers.dsh-adw >/dev/null 2>&1 || true
  kill $app_pid 2>/dev/null || true
  wait $app_pid 2>/dev/null || true
  echo "--- app log ---"
  cat "$dir/app.log"
  echo "--- CRITICAL: $(grep -c CRITICAL "$dir/app.log" || true) ---"
' sh "$@" || status=$?
exit $status
