# Tests

## 1. Overview

- Write Zig unit tests inline in Zig files under `src/`, not in `tests/`.
- Write simulated UI and CLI tests in `tests/e2e/` with Python and pytest. Run UI tests on Wayland only; do not depend on X.Org, X11, or Xwayland.

## 2. GNOME E2E

- Run `uv run --locked pytest --e2e-prepare` online to prepare the local Fedora 44 image and runtime caches. Then run `uv run --locked pytest` to test offline with rootless Podman. The `just e2e-prepare` and `just e2e` recipes run the same commands.
- Pass `--show` from a Wayland session to watch the same test run. The Mutter Devkit viewer closes when the run ends. Pass a file under `tests/e2e/cases/` to select one scenario.
- Keep one scenario per `test_<behavior>.py` file. Use only test-local data, loopback connections and credentials-free flows. The runner keeps Podman's default restrictions; WebKitGTK may fall back to running without its inner sandbox in this container.
