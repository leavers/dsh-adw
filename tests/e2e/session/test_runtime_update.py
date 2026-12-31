"""Exercise built-in dsh updates using only local metadata and a private fake Node."""

import fcntl
import json
import os
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread
from time import monotonic

import pytest
from common.app_state import click_button, launch_app_in_state, open_preferences_with
from common.desktop import Desktop, Node, call, press, wait_for, win_action
from common.narration import NarrationCue
from runtime_fixture import (
    PACKAGE,
    Runtime,
    distribution,
    ed25519_keypair,
    ed25519_sign,
    install_package,
)

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.domain_update,
    pytest.mark.tier_standard,
    pytest.mark.tier_edge,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]

STABLE = "1.0.0"
RC = "2.0.0-rc.1"


class Registry:
    versions: tuple[str, ...] = (STABLE, RC)
    checks = 0
    stall = False
    disconnected_after = 0.0


@pytest.fixture
def registry(monkeypatch: pytest.MonkeyPatch):
    registry = Registry()

    class Metadata(BaseHTTPRequestHandler):
        def do_GET(self):
            registry.checks += 1
            if registry.stall:
                start = monotonic()
                self.connection.settimeout(20)
                try:
                    if self.connection.recv(1):
                        return
                except ConnectionResetError:
                    pass
                registry.disconnected_after = monotonic() - start
                return
            versions = {
                v: {"version": v, "dist": distribution(v)} for v in registry.versions
            }
            body = json.dumps({"name": PACKAGE, "versions": versions}).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Metadata) as server:
        Thread(target=server.serve_forever, daemon=True).start()
        monkeypatch.setenv(
            "DSH_ADW_TEST_REGISTRY", f"http://127.0.0.1:{server.server_port}/dsh"
        )
        try:
            yield registry
        finally:
            server.shutdown()


def write_matrix(
    runtime: Runtime,
    key: tuple[int, object],
    versions: list[str],
    *,
    include_client: bool = True,
):
    """Write a signed matrix and fresh cache metadata into the fixture cache."""
    import time
    from base64 import b64encode

    from common.dsh_runtime import app_version, runtime_versions

    cache = runtime.home / "cache/dsh-adw/compat-matrix"
    cache.mkdir(parents=True, exist_ok=True)
    _, baseline = runtime_versions()

    def _semver_key(v: str) -> tuple:
        core_s, _, pre = v.partition("-")
        core = tuple(int(p) for p in core_s.split("."))
        if not pre:
            return core, (1,)
        parts = tuple((0, int(p)) if p.isdigit() else (1, p) for p in pre.split("."))
        return core, (0, parts)

    entries = sorted(set([baseline, *versions]), key=_semver_key)
    client = app_version() if include_client else "0.0.8"
    raw = json.dumps(
        {
            "schema": 1,
            "updated_at": "2026-12-24T00:00:00Z",
            "transpose": True,
            "dsh": entries,
            "clients": {client: [".."]},
        }
    ).encode()
    sig = ed25519_sign(key[0], raw)
    (cache / "matrix.json").write_bytes(raw)
    (cache / "matrix.json.sig").write_text(b64encode(sig).decode() + "\n")
    (cache / "cached_at").write_text(str(int(time.time())))


@pytest.fixture
def runtime(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, registry: Registry):
    from base64 import b64encode

    runtime = Runtime(tmp_path)
    runtime.configure("builtin-dsh", auto_update=None)
    pub, key = ed25519_keypair()
    try:
        write_matrix(runtime, key, [STABLE])

        def set_matrix(versions: list[str], *, include_client: bool = True) -> None:
            write_matrix(runtime, key, versions, include_client=include_client)

        monkeypatch.setattr(runtime, "set_matrix", set_matrix, raising=False)
        monkeypatch.setattr(runtime, "matrix_key", key, raising=False)
        monkeypatch.setenv("DSH_ADW_MATRIX_PUBKEY", b64encode(pub).decode())
        monkeypatch.setenv("DSH_ADW_MATRIX_URL", "http://127.0.0.1:9/unreachable/")
        monkeypatch.setenv("E2E_RUNTIME", str(runtime.builtin))
        yield runtime
        for instance in runtime.launches():
            runtime.stop(instance)
        pid = runtime.home / "ci-pid"
        if pid.exists() and pid.read_text():
            runtime.stop_pid(int(pid.read_text()))
    finally:
        import ctypes

        key[1](ctypes.c_void_p(key[0]))


def loaded(desktop: Desktop, root: Node, runtime: Runtime, index: int):
    wait_for(lambda: len(runtime.launches()) > index, "a new built-in listener")
    title = runtime.launches()[index].title
    wait_for(lambda: desktop.find(root, title, "window"), title)


@contextmanager
def running(desktop: Desktop, runtime: Runtime, *, fallback: bool = False):
    """Reuse XDG state across launches and let normal shutdown reap the children."""
    index = len(runtime.launches()) + int(fallback)
    with launch_app_in_state(desktop, runtime.home) as root:
        loaded(desktop, root, runtime, index)
        yield root
        endpoint = (
            "io.github.leavers.dsh-adw",
            "/io/github/leavers/dsh_adw",
            "org.gtk.Actions",
        )
        call(desktop.session, endpoint, "Activate", "sava{sv}", "quit", [], {})
        wait_for(lambda: not desktop.application(), "normal application shutdown")


def state(runtime: Runtime):
    path = runtime.updates / "state.json"
    return json.loads(path.read_text()) if path.exists() else {}


def set_channel(runtime: Runtime, channel: str):
    """Persist a new channel and notify running keyfile-backed GSettings instances."""
    from subprocess import run

    settings_dir = runtime.home / "cache/test-schemas"
    settings_dir.mkdir(parents=True, exist_ok=True)
    from shutil import copyfile

    copyfile(
        Path(__file__).resolve().parents[3]
        / "data/io.github.leavers.dsh-adw.gschema.xml",
        settings_dir / "io.github.leavers.dsh-adw.gschema.xml",
    )
    run(["glib-compile-schemas", str(settings_dir)], check=True)
    run(
        ["gsettings", "set", "io.github.leavers.dsh-adw", "update-channel", channel],
        env=os.environ
        | {
            "GSETTINGS_SCHEMA_DIR": str(settings_dir),
            "GSETTINGS_BACKEND": "keyfile",
            "XDG_CONFIG_HOME": str(runtime.home / "config"),
            "XDG_DATA_HOME": str(runtime.home / "data"),
        },
        check=True,
    )


def prepared(runtime: Runtime):
    pending = wait_for(lambda: state(runtime).get("pending"), "a pending update")
    assert state(runtime)["current"] is None
    assert state(runtime)["trial"] is None
    (marker,) = runtime.updates.glob("slot-*/.complete")
    assert marker.read_text() == STABLE
    assert runtime.events() == [
        f"web {runtime.version}",
        f"resolve {STABLE}",
        f"ci {STABLE}",
    ]
    return pending


def retry_ready(desktop: Desktop, root: Node):
    open_preferences_with(desktop, root, ("Update Status", "Retry"))
    wait_for_retry(desktop, root)


def wait_for_retry(desktop: Desktop, root: Node):
    button = desktop.find(root, "Retry", "button")
    assert button
    sensitive = 1 << 24  # ATSPI_STATE_SENSITIVE
    wait_for(
        lambda: desktop.get(button, "Accessible.GetState")[0] & sensitive,
        "idle updater",
    )


def test_first_check_skips_rc_and_observes_cooldown(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    runtime.configure("builtin-dsh", auto_update=None, channel="stable")
    registry.versions = (RC,)
    with running(desktop, runtime) as root:
        wait_for(lambda: registry.checks, "first automatic check")
        retry_ready(desktop, root)
        assert (runtime.updates / "last-check").is_file()
        assert not state(runtime).get("pending")
        desktop.key(0xFF1B)
    with running(desktop, runtime):
        assert registry.checks == 1
        assert runtime.events() == [f"web {runtime.version}"] * 2


def test_automatic_updates_off(desktop: Desktop, runtime: Runtime, registry: Registry):
    runtime.configure("builtin-dsh", auto_update=False)
    with running(desktop, runtime) as root:
        open_preferences_with(desktop, root, ("Update Automatically", "Retry"))
        desktop.key(0xFF1B)
    assert registry.checks == 0
    assert not (runtime.updates / "last-check").exists()
    assert runtime.events() == [f"web {runtime.version}"]


@contextmanager
def offline(desktop: Desktop, runtime: Runtime):
    runtime.configure("builtin-dsh", auto_update=False)
    with running(desktop, runtime) as root:
        assert runtime.stop(runtime.launches()[0])
        wait_for(lambda: desktop.find(root, "Reconnect", "button"), "offline tab")
        yield root


def test_offline_retry_respects_another_process_upgrade(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    higher = "3.0.0"
    runtime.set_matrix([STABLE, RC, higher])
    runtime.configure("builtin-dsh", auto_update=False, channel="rc")
    with offline(desktop, runtime) as root:
        runtime.set_matrix([STABLE, RC, higher])
        # Another process activated a higher version than any candidate.
        slot = runtime.updates / "slot-0100000000000000"
        install_package(slot, higher)
        (slot / ".owned").write_text(slot.name)
        (slot / ".complete").write_text(higher)
        active = {
            "format": 1,
            "generation": 3,
            "current": {"serial": 1, "text": list(higher.encode().ljust(96, b"\0"))},
            "pending": None,
            "trial": None,
            "failed": None,
        }
        (runtime.updates / "state.json").write_text(json.dumps(active))
        retry_ready(desktop, root)
        click_button(desktop, root, "Retry")
        message = "No eligible update is available."
        wait_for(lambda: desktop.find(root, message), message)
        assert (runtime.updates / "last-check").is_file()
        assert registry.checks in (0, 1)
        assert desktop.find(root, "Last Launched Version")
        assert runtime.events() == [f"web {runtime.version}"]
        assert state(runtime) == active


@pytest.mark.parametrize("first", ["publish", "reconnect", "cancel"])
def test_offline_update_overlaps_reconnect(
    desktop: Desktop, runtime: Runtime, registry: Registry, first: str
):
    if first == "cancel":
        runtime.configure("builtin-dsh", auto_update=True, channel="rc")
    with offline(desktop, runtime) as root:
        install = runtime.home / "hold-ci"
        launch = runtime.home / "hold-launch"
        install.touch()
        retry_ready(desktop, root)
        click_button(desktop, root, "Retry")
        wait_for((runtime.home / "ci-pid").exists, "installing candidate")
        desktop.key(0xFF1B)
        launch.touch()
        click_button(desktop, root, "Reconnect")
        wait_for(lambda: len(runtime.launches()) == 2, "baseline restarting")
        progress = "Downloading and verifying the update…"
        if first == "cancel":
            runtime.configure("builtin-dsh", auto_update=True, channel="rc")
            open_preferences_with(desktop, root, (progress,))
            press(desktop, root, "Update Automatically", 0x20)
            wait_for(lambda: not (runtime.updates / ".staging").exists(), "cancelled")
            launch.unlink()
            message = "Automatic updates are off."
            wait_for(lambda: desktop.find(root, message), message)
            assert desktop.find(root, "Current Version")
            assert not state(runtime).get("pending") and registry.checks == 1
            return
        if first == "publish":
            install.unlink()
            open_preferences_with(desktop, root, (STABLE, "Start New Version Now"))
            launch.unlink()
        else:
            launch.unlink()
            loaded(desktop, root, runtime, 1)
            open_preferences_with(desktop, root, (progress,))
            install.unlink()
        wait_for(lambda: desktop.find(root, "Restart Now", "button"), "ready to switch")
        pending = state(runtime)["pending"]
        assert pending and desktop.find(root, STABLE)
        assert runtime.events().count(f"web {runtime.version}") == 2
        confirm_restart(desktop, root)
        wait_for(lambda: state(runtime)["current"] == pending, "confirmed activation")
        assert registry.checks == 1


@pytest.mark.parametrize("failure_first", [True, False])
def test_manual_failure_survives_automatic_cooldown(
    desktop: Desktop, runtime: Runtime, registry: Registry, failure_first: bool
):
    runtime.set_matrix([])
    runtime.configure("builtin-dsh", auto_update=None, channel="stable")
    registry.versions = (STABLE,)
    with running(desktop, runtime) as root:
        open_preferences_with(desktop, root, ("No eligible update is available.",))
        desktop.key(0xFF1B)
        assert runtime.stop(runtime.launches()[0])
        wait_for(lambda: desktop.find(root, "Reconnect", "button"), "offline tab")
        runtime.set_matrix([STABLE])
        registry.versions = (STABLE,)
        install = runtime.home / "hold-ci"
        launch = runtime.home / "hold-launch"
        install.touch()
        retry_ready(desktop, root)
        click_button(desktop, root, "Retry")
        pid = runtime.home / "ci-pid"
        wait_for(lambda: pid.exists() and pid.read_text(), "installing candidate")
        desktop.key(0xFF1B)
        launch.touch()
        click_button(desktop, root, "Reconnect")
        wait_for(lambda: len(runtime.launches()) == 2, "baseline restarting")
        message = "npm could not install the update."
        if failure_first:
            assert runtime.stop_pid(int(pid.read_text()))
            open_preferences_with(desktop, root, (message,))
            launch.unlink()
        else:
            launch.unlink()
            loaded(desktop, root, runtime, 1)
            open_preferences_with(
                desktop, root, ("Downloading and verifying the update…",)
            )
            assert runtime.stop_pid(int(pid.read_text()))
        wait_for_retry(desktop, root)
        assert desktop.find(root, "Current Version") and desktop.find(root, message)
        assert registry.checks == 1 and not state(runtime).get("pending")
        install.unlink()
        click_button(desktop, root, "Retry")
        wait_for(lambda: desktop.find(root, STABLE), "manual retry prepared update")
        assert registry.checks == 2 and state(runtime)["pending"]


def test_service_exit_cancels_current_check(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    runtime.set_matrix([])
    runtime.configure("builtin-dsh", auto_update=None, channel="stable")
    registry.versions = (STABLE,)
    with running(desktop, runtime) as root:
        obsolete = "No eligible update is available."
        open_preferences_with(desktop, root, (obsolete,))
        runtime.set_matrix([STABLE])
        registry.versions = (STABLE,)
        hold = runtime.home / "hold-ci"
        hold.touch()
        click_button(desktop, root, "Retry")
        wait_for((runtime.home / "ci-pid").exists, "installing candidate")
        assert runtime.stop(runtime.launches()[0])
        cancelled = "Update cancelled."
        open_preferences_with(desktop, root, (cancelled,))
        assert not (runtime.updates / ".staging").exists()
        desktop.key(0xFF1B)
        click_button(desktop, root, "Reconnect")
        loaded(desktop, root, runtime, 1)
        retry_ready(desktop, root)
        assert not desktop.find(root, obsolete)
        assert registry.checks == 1 and not state(runtime).get("pending")
        hold.unlink()
        click_button(desktop, root, "Retry")
        wait_for(lambda: desktop.find(root, STABLE), "retry after service exit")
        assert state(runtime)["pending"] and registry.checks == 2


def test_update_waits_for_relaunch(desktop: Desktop, runtime: Runtime):
    with running(desktop, runtime) as root:
        pending = prepared(runtime)
        first = runtime.launches()[0]
        assert desktop.find(root, first.title, "window")
        assert runtime.stop(first)
        click_button(desktop, root, "Reconnect")
        loaded(desktop, root, runtime, 1)
        assert runtime.events()[-1] == f"web {runtime.version}"
        assert state(runtime)["pending"] == pending
    with running(desktop, runtime) as root:
        assert runtime.events()[-1] == f"web {STABLE}"
        assert state(runtime)["current"] == pending
        assert state(runtime)["pending"] is None
        assert state(runtime)["trial"] is None
        assert runtime.stop(runtime.launches()[-1])
        click_button(desktop, root, "Reconnect")
        loaded(desktop, root, runtime, 3)
        assert runtime.events()[-1] == f"web {STABLE}"
        assert state(runtime)["current"] == pending


def test_busy_home_preserves_startup_candidate(desktop: Desktop, runtime: Runtime):
    with running(desktop, runtime):
        pending = prepared(runtime)
    with (runtime.updates / "home.lock").open() as lease:
        fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with launch_app_in_state(desktop, runtime.home) as root:
            message = "Built-in dsh is still in use. Try again after it stops."
            wait_for(lambda: desktop.find(root, message), "home in use", 15)
            fcntl.flock(lease, fcntl.LOCK_UN)
            press(desktop, root, "Use the Built-in dsh web")
            loaded(desktop, root, runtime, 1)
            assert state(runtime)["current"] == pending
            assert runtime.events()[-1] == f"web {STABLE}"


def test_switching_to_stable_discards_prepared_rc(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    runtime.set_matrix([STABLE, RC])
    registry.versions = (RC,)
    with running(desktop, runtime):
        desktop.narrate(
            f"Matrix allows {STABLE} and {RC} on rc channel",
            NarrationCue(expect="RC candidate is downloaded as pending"),
        )
        wait_for(lambda: state(runtime).get("pending"), "RC pending")
    set_channel(runtime, "stable")
    with running(desktop, runtime):
        desktop.narrate(
            "Switch update-channel to stable and restart",
            NarrationCue(expect="Prepared RC is discarded and stays unstarted"),
        )
        wait_for(lambda: not state(runtime).get("pending"), "RC discarded")
        assert runtime.events()[-1] == f"web {runtime.version}"
        assert registry.checks == 1


def test_unlisted_pending_is_not_trialed(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    with running(desktop, runtime):
        prepared(runtime)
    runtime.set_matrix([])
    before = list(runtime.events())
    with running(desktop, runtime):
        desktop.narrate(
            "Restart with a matrix that removed the pending version",
            NarrationCue(expect="Pending is discarded instead of trialed"),
        )
        wait_for(
            lambda: not state(runtime).get("pending"), "unlisted pending discarded"
        )
        assert f"web {STABLE}" not in runtime.events()[len(before) :]
        assert runtime.events()[-1] == f"web {runtime.version}"


def test_unlisted_client_pauses_automatic_updates(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    runtime.set_matrix([STABLE], include_client=False)
    message = (
        "This version of dsh-adw is not listed in the compatibility matrix; "
        "automatic dsh updates are paused."
    )
    with running(desktop, runtime) as root:
        open_preferences_with(desktop, root, ("Update Status",))
        retry_ready(desktop, root)
        click_button(desktop, root, "Retry")
        row = wait_for(lambda: desktop.find(root, message), message)
        desktop.narrate(
            "Client version missing from matrix pauses automatic updates",
            NarrationCue(target=row, expect=message),
        )
        assert registry.checks == 0 and not state(runtime).get("pending")


def confirm_restart(desktop: Desktop, root: Node):
    click_button(desktop, root, "Restart Now")
    heading = "Use the New Version of Built-in dsh?"
    wait_for(lambda: desktop.find(root, heading), heading)
    press(desktop, root, "Restart Now")


def test_restart_now(desktop: Desktop, runtime: Runtime):
    (runtime.home / "token-only").touch()
    with running(desktop, runtime) as root:
        pending = prepared(runtime)
        first = runtime.launches()[0]
        win_action(desktop, "new-window")
        press(desktop, root, "Use the Built-in dsh web")
        wait_for(
            lambda: desktop.count(root, first.title, "window") == 2,
            "both windows on the old version",
        )
        win_action(desktop, "preferences", window_id=2)
        wait_for(lambda: desktop.find(root, STABLE), "prepared version")
        confirm_restart(desktop, root)
        wait_for(lambda: state(runtime)["current"] == pending, "confirmed activation")
        if desktop.find(root, "Update Status"):
            desktop.key(0xFF1B)
        loaded(desktop, root, runtime, 1)
        updated = runtime.launches()[1]
        wait_for(
            lambda: desktop.count(root, updated.title, "window") == 2,
            "both windows using the new handshake cookie",
        )
        assert runtime.events().count(f"web {STABLE}") == 1


@pytest.mark.parametrize("fault", ["marker", "link", "baseline"])
def test_restart_now_rejects_damaged_pending(
    desktop: Desktop, runtime: Runtime, fault: str
):
    with running(desktop, runtime) as root:
        prepared(runtime)
        original = state(runtime)
        open_preferences_with(desktop, root, (STABLE,))
        (marker,) = runtime.updates.glob("slot-*/.complete")
        path = runtime.updates / "state.json"
        if fault == "link":
            path.rename(runtime.home / "original")
            path.symlink_to(runtime.home / "original")
        else:
            marker.unlink()
            if fault == "baseline":
                (runtime.home / "fail-baseline").touch()
        confirm_restart(desktop, root)
        if fault == "baseline":
            message = "Could not start built-in dsh."
        else:
            loaded(desktop, root, runtime, 1)
            message = "Update data is damaged. Using the bundled version."
        wait_for(lambda: desktop.find(root, message), message)
        assert not desktop.find(root, "Restart Now", "button")
        assert not desktop.find(root, STABLE)
        assert desktop.find(root, runtime.version)
        wait_for_retry(desktop, root)
        if fault == "baseline":
            assert desktop.find(root, "Last Launched Version")
        else:
            assert runtime.events()[-1] == f"web {runtime.version}"
        assert state(runtime) == original and marker.parent.is_dir()
        assert path.is_symlink() == marker.exists() == (fault == "link")
        assert not (runtime.updates / ".trial-cancelled").exists()


@pytest.mark.parametrize("fault", ["marker", "state", "manifest", "version"])
def test_damaged_pending_during_trial(desktop: Desktop, runtime: Runtime, fault: str):
    with running(desktop, runtime) as root:
        prepared(runtime)
        open_preferences_with(desktop, root, (STABLE,))
        hold = runtime.home / "hold-launch"
        hold.touch()
        confirm_restart(desktop, root)
        wait_for(lambda: len(runtime.launches()) >= 2, "trial listening")
        trial = runtime.launches()[1]
        original = state(runtime)
        assert original["trial"] == original["pending"]
        (marker,) = runtime.updates.glob("slot-*/.complete")
        path = runtime.updates / "state.json"
        manifest = marker.parent / "node_modules" / PACKAGE / "package.json"
        if fault == "state":
            path.rename(runtime.home / "original")
        elif fault == "manifest":
            manifest.unlink()
        elif fault == "version":
            manifest.write_text(json.dumps({"name": PACKAGE, "version": "1.0.1"}))
        else:
            marker.unlink()
        hold.unlink()
        loaded(desktop, root, runtime, 2)
        assert not Path(f"/proc/{trial.pid}").exists()
        message = "Update data is damaged. Using the bundled version."
        wait_for(lambda: desktop.find(root, message), message)
        wait_for_retry(desktop, root)
        assert not desktop.find(root, "Restart Now", "button")
        assert not desktop.find(root, STABLE)
        assert desktop.find(root, runtime.version)
        assert runtime.events()[-1] == f"web {runtime.version}"
        assert marker.parent.is_dir() and marker.exists() == (fault != "marker")
        assert not (runtime.updates / ".trial-cancelled").exists()
        if fault != "state":
            assert state(runtime) == original
            return
        assert not path.exists()
        click_button(desktop, root, "Retry")
        failed = "Could not verify the update. The current version is unchanged."
        wait_for(lambda: desktop.find(root, failed), failed)
        wait_for_retry(desktop, root)
        assert marker.exists() and not path.exists()
    with running(desktop, runtime) as root:
        open_preferences_with(desktop, root, (message,))
        click_button(desktop, root, "Retry")
        wait_for(lambda: desktop.find(root, failed), failed)
        wait_for_retry(desktop, root)
        assert marker.read_text() == STABLE and not path.exists()


@pytest.mark.parametrize("fault", ["marker", "link", "busy"])
def test_disabling_rc_rejects_damaged_pending(
    desktop: Desktop, runtime: Runtime, registry: Registry, fault: str
):
    runtime.set_matrix([STABLE, RC])
    runtime.configure("builtin-dsh", auto_update=False, channel="rc")
    registry.versions = (RC,)
    with running(desktop, runtime) as root:
        retry_ready(desktop, root)
        click_button(desktop, root, "Retry")
        wait_for(lambda: desktop.find(root, RC), "prepared RC")
        original = state(runtime)
        (marker,) = runtime.updates.glob("slot-*/.complete")
        path = runtime.updates / "state.json"
        message = "Could not verify the update. The current version is unchanged."
        with open_update_directory(runtime) as lock:
            if fault == "busy":
                fcntl.flock(lock, fcntl.LOCK_EX)
                message = "Another process is using the runtime. Try again later."
            elif fault == "link":
                path.rename(runtime.home / "original")
                path.symlink_to(runtime.home / "original")
            else:
                marker.unlink()
            set_channel(runtime, "stable")
            wait_for(lambda: desktop.find(root, message), message)
            assert not desktop.find(root, "Restart Now", "button")
            assert not desktop.find(root, RC)
            wait_for_retry(desktop, root)
        assert state(runtime) == original and marker.parent.is_dir()
        assert path.is_symlink() == (fault == "link")
        assert registry.checks == 1 and marker.exists() == (fault != "marker")
        if fault == "busy":
            click_button(desktop, root, "Retry")
            wait_for(lambda: not state(runtime)["pending"], "RC discarded")
            wait_for_retry(desktop, root)
            assert registry.checks in (1, 2) and len(runtime.launches()) == 1


@contextmanager
def open_update_directory(runtime: Runtime):
    lock = os.open(runtime.updates, os.O_DIRECTORY)
    try:
        yield lock
    finally:
        os.close(lock)


def test_restart_now_fallback_with_updates_off(desktop: Desktop, runtime: Runtime):
    with running(desktop, runtime) as root:
        pending = prepared(runtime)
        open_preferences_with(desktop, root, (STABLE,))
        press(desktop, root, "Update Automatically", 0x20)
        paused = "Ready. Automatic activation is paused."
        wait_for(lambda: desktop.find(root, paused), paused)
        (runtime.home / "reject-trial").touch()
        confirm_restart(desktop, root)
        loaded(desktop, root, runtime, 2)
        assert state(runtime)["failed"] == pending
        assert runtime.events()[-2:] == [f"web {STABLE}", f"web {runtime.version}"]
        message = "The update failed. Reverted to the previous version."
        assert desktop.find(root, message)
        desktop.key(0xFF1B)
        assert runtime.stop(runtime.launches()[-1])
        wait_for(lambda: desktop.find(root, "Reconnect", "button"), "offline tab")
        retry_ready(desktop, root)
        open_preferences_with(desktop, root, (message,))


def test_rejected_trial_falls_back_once(desktop: Desktop, runtime: Runtime):
    with running(desktop, runtime):
        pending = prepared(runtime)
    (runtime.home / "reject-trial").touch()
    attempts = len(runtime.events())
    with running(desktop, runtime, fallback=True):
        failed = state(runtime)
        assert failed["failed"] == pending
        assert failed["current"] is None
        assert failed["pending"] is None
        assert failed["trial"] is None
    with running(desktop, runtime):
        assert runtime.events()[attempts:] == [
            f"web {STABLE}",
            f"web {runtime.version}",
            f"web {runtime.version}",
        ]


def test_check_failure_after_fallback(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    with running(desktop, runtime):
        prepared(runtime)
    runtime.configure("builtin-dsh", auto_update=True, channel="rc")
    runtime.set_matrix([STABLE, RC])
    runtime.configure("builtin-dsh", auto_update=True, channel="rc")
    (runtime.home / "reject-trial").touch()
    (runtime.updates / "last-check").write_text("0")
    registry.stall = True
    with running(desktop, runtime, fallback=True) as root:
        wait_for(lambda: registry.disconnected_after, "metadata request timeout", 18)
        retry_ready(desktop, root)
        message = "The update timed out. Try again."
        assert desktop.find(root, message)
        desktop.key(0xFF1B)
        assert runtime.stop(runtime.launches()[-1])
        click_button(desktop, root, "Reconnect")
        loaded(desktop, root, runtime, 3)
        retry_ready(desktop, root)
        assert desktop.find(root, message) and registry.checks == 2


def test_trial_and_fallback_errors(desktop: Desktop, runtime: Runtime):
    with running(desktop, runtime):
        pending = prepared(runtime)
    (runtime.home / "reject-trial").touch()
    (runtime.home / "fail-baseline").touch()
    with launch_app_in_state(desktop, runtime.home) as root:
        reasons = (
            "New version — Authentication failed\nPrevious version — Process exited"
        )
        wait_for(lambda: desktop.find(root, reasons), "both startup failures")
        assert state(runtime)["failed"] == pending
        assert runtime.events()[-2:] == [f"web {STABLE}", f"web {runtime.version}"]


def test_quit_during_install(desktop: Desktop, runtime: Runtime):
    (runtime.home / "hold-ci").touch()
    with running(desktop, runtime):
        pid = runtime.home / "ci-pid"
        child = wait_for(lambda: pid.exists() and pid.read_text(), "npm ci to stall")
        assert (runtime.updates / ".staging").is_dir()
    wait_for(lambda: not Path(f"/proc/{child}").exists(), "npm child exit", 5)
    with running(desktop, runtime):
        assert runtime.events()[-1] == f"web {runtime.version}"
        assert not state(runtime).get("pending")
        assert not any(runtime.updates.glob("slot-*"))
        wait_for(lambda: not (runtime.updates / ".staging").exists(), "staging cleanup")


def test_metadata_timeout_can_retry(
    desktop: Desktop, runtime: Runtime, registry: Registry
):
    runtime.configure("builtin-dsh", auto_update=True)
    registry.stall = True
    with running(desktop, runtime) as root:
        wait_for(lambda: registry.disconnected_after, "metadata request timeout", 18)
        assert 8 <= registry.disconnected_after <= 15
        assert runtime.events() == [f"web {runtime.version}"]
        retry_ready(desktop, root)
        registry.stall = False
        click_button(desktop, root, "Retry")
        prepared(runtime)
        assert registry.checks == 2
        desktop.key(0xFF1B)
