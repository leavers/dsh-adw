# Tests

## 1. Overview

- Write Zig unit tests inline in Zig files under `src/`, not in `tests/`.
- Write simulated UI and CLI tests in `tests/e2e/` with Python and pytest. Run UI tests on Wayland only; do not depend on X.Org, X11, or Xwayland.

## 2. GNOME E2E

- Capture screenshots with `Desktop.screenshot`, which calls the private Shell's `org.gnome.Shell.Screenshot` interface. Never start Xvfb, Xwayland, or any other X11 tool to inspect the UI.
- Keep host and Podman launch code in `e2e/runtimes/`. The pytest hook selects a `BaseRuntime`; both backends use `e2e/session.py` and the same scenarios.
- Run `uv run --locked pytest --e2e-prepare` online to prepare the local Fedora 44 image and runtime caches. Then run `uv run --locked pytest` to test offline with rootless Podman. The `just test::e2e-prepare` and `just test::e2e` recipes run the same commands. Everything E2E writes lives under `/tmp/dsh-adw-e2e-<uid>`, never in the application's `$XDG_CACHE_HOME/dsh-adw`; the prepared caches are disposable and a reboot drops them.
- For host testing, install the native build dependencies, GNOME Shell with headless Wayland support, Bubblewrap, D-Bus, PipeWire, WirePlumber, and AT-SPI. Run `just test::e2e-prepare --host` online, then `just test::e2e --host` offline. A private Wayland session and a loopback-only network are required; there is no fallback to the user's session or network.
- Pass `--show` in either mode from a Wayland session to watch the independent desktop in Mutter Devkit. Host mode needs the Devkit package matching the installed Mutter. Do not interact with the viewer during a run; it can forward input. The viewer closes when the run ends. Pass a file under `tests/e2e/cases/` to select one scenario.
- Drive pointer input through `Desktop.point`, `button`, and `click`, which go over the private Mutter RemoteDesktop session. Never use `xdotool` or any X11 tool.
- Keyboard input bypasses the Shell's full-screen cover pane; pointer input does not. `Desktop` clears that pane at startup, so never start the Shell without it, or every click lands on the pane instead of the app.
- Keep one scenario per `test_<behavior>.py` file. Use only test-local data, loopback connections and credentials-free flows. The runner keeps Podman's default restrictions; WebKitGTK may fall back to running without its inner sandbox in this container.
- A killed launcher must not leak. Name every per-run directory with the launcher pid (`base.run_prefix`) and give the Podman container the same pid as a label, so the next run reclaims what a `kill -9` left running. A run keeps its logs only until the next run starts.
