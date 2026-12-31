# Tests

## 1. Overview

- Write Zig unit tests inline in Zig files under `src/`, not in `tests/`.
- Write simulated UI and CLI tests with Python and pytest under `tests/ci/` (fast PR regression suite) and `tests/e2e/` (heavy GNOME desktop integration). Run UI tests on Wayland only; do not depend on X.Org, X11, or Xwayland.
- Keep shared test infrastructure under `tests/common/`:
  - `compositors/`: `weston` (`a11y`), `mutter` (`a11y`, `input`, `capture`), and `gnome_shell` (`a11y`, `input`, `capture`, `shell`).
  - `sandbox/`: `podman` (default), `bwrap`, and `direct` (used by PR CI and unnested host runs).
  - `marks.py`: `@compositor(...)`, `@sandbox(...)`, and `@requires(...)` decorators (`CLI > decorator > podman + gnome-shell`), plus re-exported `@duration_limit`.
  - `duration_guard/`: stdlib function-level call-phase duration guard shared by pytest and the unittest runner (60s limit enforced only when `--enforce-duration` is passed; local runs warn only).
  - `narration.py`: observation overlay and step-mode config, validation, and GNOME Shell JS templates.
  - `app_state.py` for relaunching with saved preferences and checking settings across domains.
  - `a11y.py`, `desktop.py`, `dsh_runtime.py`, `mock_llm.py`, `session.py`, and `target.py` (`AppTarget`: `prefix`, `installed`, `flatpak` via `DSH_ADW_TARGET`).

## 2. Fast PR CI Suite (`tests/ci/`)

- Run `just test::ci` (`--sandbox direct` locally if nested namespaces are unavailable). Filter with `-m "not target_flatpak"` for native/`DSH_ADW_TARGET=installed` runs, or `-m "suite_flatpak"` for `DSH_ADW_TARGET=flatpak`.
- `test_cli.py`, `test_connect.py`, `test_prefs.py`, and `test_tray.py` target `@compositor("weston")` and drive GTK/WebKit via AT-SPI and `org.gtk.Actions`. `test_tray.py` splits into `target_native` and `target_flatpak` cases.
- `test_user_dsh.py` runs the cached real CLI as a user command under a temporary HOME, kills the app's child, then uses the original tab to open a workspace created during the outage. Its dedicated Mutter step has a one-minute limit after cache preparation and app installation. Direct mode needs a clean runner because the app discovers an existing default `dsh web` before launching the command. Use `--sandbox bwrap` on a workstation with a running service. Tagged `suite_user_dsh` + `target_native` (excluded by `-m "... and not target_flatpak"` on Flatpak runs).
- `test_chat.py` and `test_qr_share.py` target `@compositor("mutter")` (`@requires("a11y", "input")` / `"capture"`) and drive built-in `dsh` against `MockLlmServer` (`DEEPSEEK_BASE_URL` / `DEEPSEEK_API_KEY`).
- Tagging and duration guard: pytest markers are registered in `pyproject.toml` with `--strict-markers` across five multi-select, non-exclusive dimensions (`domain_*`, `tier_*`, `focus_*`, `suite_*`, `target_*`). CI workflows select tests solely with `-m` expressions (never environment-variable skipping) and pass `--enforce-duration`. `tests/unit/test_tags.py` enforces marker registration, required dimensions (`domain_*`, `tier_*`, `focus_*`, `suite_*`), and absence of env-based skips. `@duration_limit(seconds)` overrides the 60s call-phase limit for a test; avoid it and optimize runtime instead. `--narrate` and `--step` disable the duration check.
- `matrix/test_matrix_compat.py` tests real npm-installed dsh versions against a client prefix for the compatibility matrix. Tagged `suite_matrix` and excluded from default `just test::ci` runs; run it via `python3 scripts/ci/compat_matrix.py test`.
- `package/` holds installed-package smoke tests (`test_install.py` and `test_session.py`, invoked inside each distribution container by `scripts/ci/smoke.sh` with `-c pyproject.toml`, `--confcutdir`, and `-m` driven by `scripts/ci/smoke-images.jsonl`'s `locales` flag for `suite_package_locales`) plus `test_install_script.py` (`suite_install_script`; verifies `scripts/install.sh` `tree`/`xdg` install, `--uninstall`, and `--purge` against a release archive directory, failing if `DSH_ADW_ARCHIVE_DIR` is missing). Excluded from default `just test::ci` runs.
- `flatpak/` holds Flatpak-specific verification (`test_flatpak.py` and `test_flatpak_background.py`, tagged `suite_flatpak` + `target_flatpak`; `test_flatpak_background.py` fails explicitly if `xdg-desktop-portal-gnome` is absent). Excluded from default `just test::ci` runs.

## 3. GNOME E2E (`tests/e2e/`)

- `session/` covers connection recovery, sharing and built-in updates. Keep the fake executables in `session/runtime_fixture.py` and their state under the test home. `common/dsh_runtime.py` builds with `-De2e=true` so `session/test_runtime_update.py` can supply a loopback registry via `DSH_ADW_TEST_REGISTRY`. Use the same option when providing an `E2E_PREFIX` for update tests.
- Capture screenshots with `Desktop.screenshot`, which uses the compositor's `capture` backend (`org.gnome.Shell.Screenshot` on GNOME Shell, PipeWire ScreenCast + GStreamer on Mutter). Never start Xvfb, Xwayland, or any other X11 tool to inspect the UI.
- Run `just test::e2e-prepare` online to prepare the local Fedora 44 image and runtime caches. Then run `just test::e2e` to test offline with rootless Podman. Everything E2E writes defaults to `/tmp/dsh-adw-e2e-<uid>` (overridable via `DSH_ADW_E2E_CACHE`), never in the application's `$XDG_CACHE_HOME/dsh-adw`.
- For host testing with Bubblewrap isolation, install native build dependencies, GNOME Shell with headless Wayland support, Bubblewrap, D-Bus, PipeWire, WirePlumber, and AT-SPI. Run `just test::e2e-prepare --sandbox bwrap` online, then `just test::e2e --sandbox bwrap` offline.
- Pass `--show` from a Wayland session to watch the independent desktop in Mutter Devkit. Do not interact with the viewer during a run; it can forward input. Pass a domain directory or file under `tests/e2e/` (`window/`, `tabs/`, `webview/`, `session/`) to select scenarios.
- Add observation captions in English (no i18n) with `desktop.narrate(text, NarrationCue(target=..., expect=...))` at key steps: `--show --narrate` draws a bottom caption and optional target frame, holds for `--narrate-hold` / `DSH_E2E_HOLD` seconds (default 1.5), and requires `gnome-shell`. `--step` pauses before each step and reads `n`/Enter (next), `c` (continue), or `q`/EOF (abort) from TTY stdin; it works without `--show`, adds `-s` and podman `-i`, and rejects non-TTY input. Without these flags `narrate()` is a no-op.
- Drive pointer and keyboard input through `Desktop.point`, `button`, `click`, `key`, `chord`, and `type_text` over Mutter RemoteDesktop (`input` capability). Never use `xdotool` or any X11 tool.
- Organize E2E tests by domain under `tests/e2e/<domain>/test_<behavior>.py` (`window/`, `tabs/`, `webview/`, `session/`). Use only test-local data, loopback connections, and credentials-free flows.
- Name every per-run directory with the launcher pid (`dsh_runtime.run_prefix`) and label Podman containers with the same pid so the next run reclaims anything left behind.
