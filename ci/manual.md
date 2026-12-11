# Manual usability check

`just package-smoke` proves that a package installs and renders its page
headlessly. This check is the other half: a person looks at the application on
a real desktop before a release.

## Start a session

```sh
just try                        # ubuntu:26.10
just try fedora                 # registry.fedoraproject.org/fedora:43
just try fedora --image registry.fedoraproject.org/fedora:45
just try --image ubuntu:25.10   # apt or dnf comes from the image name
```

`--install apt|dnf` overrides that guess. The first run builds the package when
`dist/` has none and prepares the dsh runtime cache, about 1.4 GB; later runs
start warm. Both need network. `DSH_ADW_CN_MIRROR=1 just try` takes the
package download from a mainland China mirror.

The window is a normal window on the host compositor, drawn by the
distribution's GTK. The container is thrown away when the app exits: settings,
logins, and `$HOME` are new every run, and the host's dconf and data
directories are never written. Rootless podman is required, because the
container's root is mapped to your user and can then read the Wayland socket.

## What to look at

| Step | Expected |
| --- | --- |
| Window opens | The connect page lists the three ways in |
| "Use the Built-in dsh web" | A progress bar, then the dsh page; this is the default install |
| `Ctrl+T` | A new tab, then `Ctrl+W` closes it and `Ctrl+Shift+T` restores it |
| `Ctrl+N` | A second window, with its own tab bar |
| `Ctrl+?` | The shortcuts dialog lists the keys below |
| `F11` | Fullscreen, and `F11` again leaves it |
| `Ctrl+=`, `Ctrl+-`, `Ctrl+0` | Zoom in, out, and back to 100% |
| `Ctrl+,` | Preferences; the theme selector switches light and dark |
| Share from the menu | Address and QR code render |
| `F1` | About shows the version and icon |
| `Ctrl+Q` | The window closes, the container exits, `podman ps` stays clean |

## Known limits

- GTK prints an accessibility-bus warning and Mesa prints ZINK/EGL warnings
  before the window appears. Both are the software-rendering fallback of a
  container with no GPU and no a11y bus, and the window still draws.
- The tray item is exported on the container's private session bus, so the
  host's tray cannot show it. Validating the tray needs a shared bus, which
  this session deliberately does not provide.
- WebKit's inner sandbox is disabled, as in `ci/smoke.sh`: a nested namespace
  is not available under rootless podman.
- The images ship no CJK fonts and the locale is `C.UTF-8`, so the interface is
  English. Chinese text renders as empty boxes.
- There is no GNOME session, portal, or notification server inside the
  container, so shell integration cannot be judged here.

## Recording the result

Where and how to record what you saw is up to you: a kata comment, the release
issue, or a note in the pull request. This file only defines the check.
