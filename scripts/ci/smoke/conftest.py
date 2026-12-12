"""Run the installed app on a headless compositor spaced away from the host.

The package is already installed before these tests run: ``scripts/ci/smoke.sh``
installs it and then starts pytest under ``dbus-run-session``, which gives every
test its own private buses.

Set ``RUNTIME_CACHE`` to a directory holding a prepared dsh runtime to skip
    the first-run download; ``just package::smoke`` passes the cached one.
"""

import os
from collections.abc import Iterator
from pathlib import Path
from subprocess import DEVNULL, Popen, run

import pytest
from a11y import app, connect, wait_for

DISPLAY = "wayland-smoke"
MODES = "io.github.leavers.dsh-adw"
TITLE = "DeepSeek Harness"
BUDGET = 30  # seconds for the page to render once the app is running


@pytest.fixture(scope="session")
def runtime(tmp_path_factory: pytest.TempPathFactory) -> Iterator[Path]:
    """Start weston headless, so the app has a display nobody else shares."""
    home = tmp_path_factory.mktemp("smoke")
    for name in ("run", "data", "config", "cache"):
        (home / name).mkdir()
    os.chmod(home / "run", 0o700)
    os.environ |= {
        "XDG_RUNTIME_DIR": str(home / "run"),
        "XDG_DATA_HOME": str(home / "data"),
        "XDG_CONFIG_HOME": str(home / "config"),
        "XDG_CACHE_HOME": str(home / "cache"),
        "GSETTINGS_BACKEND": "keyfile",
        "GTK_A11Y": "atspi",
        "ATSPI_DBUS_IMPLEMENTATION": "dbus-daemon",
        # A GitHub job container has no CAP_SYS_ADMIN, so bwrap cannot create
        # the namespaces WebKit's sandbox needs and the app dies in the proxy.
        "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1",
        "WAYLAND_DISPLAY": DISPLAY,
    }
    if prepared := os.environ.get("RUNTIME_CACHE"):
        # Symlinked, not copied: a cold run installs straight into the cache CI
        # saves afterwards, and every later run starts warm.
        (home / "data/dsh-adw").mkdir()
        (home / "data/dsh-adw/runtime").symlink_to(prepared)
    weston = Popen(
        [
            "weston",
            "--backend=headless-backend.so",
            "--width=1280",
            "--height=800",
            f"--socket={DISPLAY}",
        ],
        stdout=DEVNULL,
        stderr=DEVNULL,
    )
    try:
        wait_for(lambda: (home / "run" / DISPLAY).exists(), "weston's socket")
        yield home
    finally:
        weston.terminate()
        weston.wait(timeout=BUDGET)


@pytest.fixture
def instance(runtime: Path) -> Iterator[Popen[bytes]]:
    """Start the installed app already pointed at the built-in session."""
    run(["gsettings", "set", MODES, "default-mode", "builtin-dsh"], check=True)
    log = (runtime / "app.log").open("wb")
    process = Popen(["dsh-adw"], stdout=log, stderr=log)
    try:
        yield process
    finally:
        process.terminate()
        try:
            process.wait(timeout=BUDGET)
        except TimeoutError:
            process.kill()
        log.close()


@pytest.fixture
def app_log(runtime: Path) -> Path:
    """Where the app fixture writes stderr; a failing test prints it."""
    return runtime / "app.log"


@pytest.fixture
def bus(instance: Popen[bytes]):
    """The accessibility bus, with the app registered on it."""
    _, accessible = connect()
    wait_for(lambda: app(accessible, "dsh-adw"), "dsh-adw in the accessibility tree")
    return accessible
