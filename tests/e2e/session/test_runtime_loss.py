"""Keep the loaded page during a local dsh outage and recover on request."""

import signal
import socket
from contextlib import nullcontext
from pathlib import Path
from subprocess import Popen
from urllib.parse import urlsplit

import pytest
from common.desktop import Desktop, Node, press, wait_for, win_action
from common.narration import NarrationCue
from runtime_fixture import Launch, Runtime
from test_share import exchange, share_url

pytestmark = [
    pytest.mark.domain_session,
    pytest.mark.tier_standard,
    pytest.mark.tier_edge,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_session,
]


@pytest.fixture
def runtime(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, request: pytest.FixtureRequest
):
    runtime = Runtime(tmp_path)
    runtime.configure(request.param)
    monkeypatch.setenv("E2E_RUNTIME", str(runtime.builtin))
    yield runtime
    for instance in runtime.launches():
        runtime.stop(instance)


def loaded(desktop: Desktop, instance: Launch) -> Node:
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    wait_for(lambda: desktop.find(root, instance.title, "window"), instance.title)
    return root


def reconnect_button(desktop: Desktop, root: Node, timeout: float = 15) -> Node:
    return wait_for(
        lambda: desktop.find(root, "Reconnect", "button"), "reconnect banner", timeout
    )


def reconnect(desktop: Desktop, root: Node, runtime: Runtime, button: Node):
    """A click should start exactly one replacement and reuse the original tab."""
    (first,) = runtime.launches()
    tab = desktop.find(root, first.title, "tab")
    assert tab
    assert desktop.get(button, "Action.DoAction", "i", 0)
    wait_for(lambda: len(runtime.launches()) == 2, "a replacement dsh")
    second = runtime.launches()[1]
    assert second.port >= 13080
    wait_for(lambda: desktop.find(root, second.title, "tab"), second.title)
    wait_for(lambda: not desktop.find(root, "Reconnect", "button"), "banner dismissed")
    assert desktop.find(root, second.title, "tab") == tab
    assert desktop.count(root, role="tab") == 1
    assert runtime.launches() == [first, second]


@pytest.mark.parametrize("runtime", ["builtin-dsh", "user-dsh"], indirect=True)
@pytest.mark.parametrize(
    "exit_signal", [signal.SIGUSR1, signal.SIGKILL], ids=["normal", "crash"]
)
def test_restart_in_place(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes], exit_signal: signal.Signals
):
    first = wait_for(runtime.launches, "the first dsh launch")[0]
    root = loaded(desktop, first)
    assert runtime.stop(first, exit_signal)
    # Child exit notification must beat the two missed probes.
    reconnect(desktop, root, runtime, reconnect_button(desktop, root, 5))
    assert app.poll() is None


@pytest.fixture
def offline(desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest):
    """Launch the app while 3080 is already serving, then stop only that listener."""
    with runtime.external() as process:
        request.getfixturevalue("app")
        first = Launch(process.pid, 3080)
        root = loaded(desktop, first)
        assert process.poll() is None
    assert runtime.launches() == [first]
    return root


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
def test_manual_authenticated_route(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest
):
    settings = runtime.home / "config/glib-2.0/settings/keyfile"
    settings.write_text(
        settings.read_text().replace(
            "127.0.0.1:3080/", "127.0.0.1:3080/?token=fixture&tab=one#/chat?view=2"
        )
    )
    with runtime.external(auth=True):
        request.getfixturevalue("app")
        root = wait_for(desktop.application, "the browser window")
        wait_for(
            lambda: desktop.find(root, "?tab=one#/chat?view=2", "tab"),
            "the original route without the launch token",
        )


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
@pytest.mark.parametrize("foreign", [False, True])
def test_remote_document_retry(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest, foreign: bool
):
    """IPv4-mapped IPv6 reaches the fixture without matching a polled address."""
    settings = runtime.home / "config/glib-2.0/settings/keyfile"
    settings.write_text(
        settings.read_text().replace(
            "127.0.0.1:3080/", "[::ffff:7f00:1]:3080/?token=fixture"
        )
    )
    root = request.getfixturevalue("offline")
    (first,) = runtime.launches()
    tab = desktop.find(root, first.title, "tab")
    assert tab
    win_action(desktop, "reload")
    retry = wait_for(lambda: desktop.find(root, "Retry", "button"), "document failure")
    # Only the WebKit session can satisfy the replacement's challenge.
    with runtime.external(auth=True, foreign=foreign) as replacement:
        assert desktop.get(retry, "Action.DoAction", "i", 0)
        if foreign:
            wait_for(
                lambda: desktop.find(root, "This address no longer serves dsh web"),
                "foreign remote document",
            )
            win_action(desktop, "new-tab")
            wait_for(lambda: desktop.find(root, "Reload", "button"), "revoked copy")
            return
        title = Launch(replacement.pid, 3080).title
        wait_for(
            lambda: desktop.find(root, title, "tab") == tab, "remote document retry"
        )
        assert not desktop.find(root, "Retry", "button")


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_missing_default_starts_only_on_click(
    desktop: Desktop, runtime: Runtime, offline: Node
):
    reconnect(desktop, offline, runtime, reconnect_button(desktop, offline))


@pytest.mark.parametrize(
    ("runtime", "auth"), [("manual", False), ("user-dsh", True)], indirect=["runtime"]
)
def test_recovered_listener_keeps_document(
    desktop: Desktop, runtime: Runtime, offline: Node, auth: bool
):
    """Recognize dsh-specific 200 and 401 responses without a page reload."""
    reconnect_button(desktop, offline)
    (first,) = runtime.launches()
    with runtime.external(auth=auth) as replacement:
        if auth:
            win_action(desktop, "tab-move-new-window")
            wait_for(
                lambda: desktop.find(offline, "Choose Connection", "button"),
                "authentication after moving an offline tab",
            )
        wait_for(lambda: not desktop.find(offline, "Reconnect", "button"), "recovery")
        assert desktop.find(offline, first.title, "window")
        assert runtime.launches() == [first, Launch(replacement.pid, 3080)]
        assert replacement.poll() is None


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
def test_manual_never_spawns(desktop: Desktop, runtime: Runtime, offline: Node):
    button = reconnect_button(desktop, offline)
    (first,) = runtime.launches()
    assert desktop.get(button, "Action.DoAction", "i", 0)
    wait_for(
        lambda: desktop.find(offline, "Could not connect to dsh web"),
        "manual reconnect failure",
    )
    assert desktop.find(offline, first.title, "tab")
    assert runtime.launches() == [first]
    with runtime.external():
        # The title changes before the banner finishes hiding its button.
        wait_for(
            lambda: not desktop.find(offline, "Reconnect", "button"),
            "recovery after a failed manual retry",
        )
        assert not desktop.find(offline, "Could not connect to dsh web")
        assert desktop.find(offline, first.title, "tab")


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_unrelated_listener_is_left_alone(
    desktop: Desktop, runtime: Runtime, offline: Node
):
    button = reconnect_button(desktop, offline)
    (first,) = runtime.launches()
    with runtime.external(foreign=True) as unrelated:
        assert desktop.get(button, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(offline, "This address no longer serves dsh web"),
            "the unrelated listener to be rejected",
        )
        assert unrelated.poll() is None
        assert desktop.find(offline, first.title, "tab")
        assert runtime.launches() == [first, Launch(unrelated.pid, 3080)]
    # A verified new binding can share even while the old tab stays invalid.
    with runtime.external() as replacement:
        win_action(desktop, "new-window")
        press(desktop, offline, "Open the Default dsh web")
        loaded(desktop, Launch(replacement.pid, 3080))
        win_action(desktop, "share", window_id=2)
        press(desktop, offline, "Start Sharing", 0x20)
        wait_for(lambda: share_url(desktop, offline), "the replacement share URL")


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_listener_replacement_revokes_share(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest
):
    """A new dsh on the same port must not receive visitors of the first one."""
    with runtime.external() as process:
        request.getfixturevalue("app")
        root = loaded(desktop, Launch(process.pid, 3080))
        win_action(desktop, "share")
        press(desktop, root, "Start Sharing", 0x20)
        wait_for(lambda: share_url(desktop, root), "the share URL")
    with runtime.external() as replacement:
        wait_for(lambda: not share_url(desktop, root), "revocation on replacement", 8)
        assert desktop.find(root, "Start Sharing", "switch")
        assert replacement.poll() is None


@pytest.mark.parametrize(
    ("runtime", "action"),
    [("user-dsh", "Choose Connection"), ("manual", "Retry")],
    indirect=["runtime"],
)
def test_replacement_challenges_without_outage(
    desktop: Desktop, runtime: Runtime, offline: Node, action: str
):
    with runtime.external(auth=True):
        wait_for(
            lambda: desktop.find(offline, action, "button"), "new listener challenge"
        )


def duplicate_external(desktop: Desktop, request: pytest.FixtureRequest, pid: int):
    request.getfixturevalue("app")
    first = Launch(pid, 3080)
    root = loaded(desktop, first)
    win_action(desktop, "new-tab")
    wait_for(lambda: desktop.count(root, first.title, "tab") == 2, "duplicate tab")
    return root


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_restore_replaced_listener(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest
):
    with runtime.external() as process:
        root = duplicate_external(desktop, request, process.pid)
        win_action(desktop, "close-current-view")
        wait_for(lambda: desktop.count(root, role="tab") == 1, "closed tab")
    with runtime.external() as replacement:
        win_action(desktop, "restore-tab")
        button = wait_for(
            lambda: desktop.find(root, "Reload", "button"), "restore action"
        )
        assert desktop.get(button, "Action.DoAction", "i", 0)
        loaded(desktop, Launch(replacement.pid, 3080))
        assert desktop.count(root, role="tab") == 2


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
@pytest.mark.parametrize("close_first", [False, True], ids=["move", "closed"])
def test_revoked_share_survives_move_and_restore(
    desktop: Desktop,
    runtime: Runtime,
    request: pytest.FixtureRequest,
    close_first: bool,
):
    # Hide the listener from dsh process discovery, as in a sandbox.
    runtime.dsh = runtime.dsh.rename(runtime.home / "fixture")
    with runtime.external() as process:
        root = duplicate_external(desktop, request, process.pid)
        if close_first:
            win_action(desktop, "close-current-view")
            wait_for(lambda: desktop.count(root, role="tab") == 1, "saved tab")
        win_action(desktop, "share")
        press(desktop, root, "Start Sharing", 0x20)
        wait_for(lambda: share_url(desktop, root), "original share")
    with runtime.external(foreign=True):
        wait_for(lambda: not share_url(desktop, root), "revoked share")
    with runtime.external():
        desktop.key(0xFF1B)
        wait_for(lambda: not desktop.find(root, "Start Sharing"), "share dialog closed")
        if close_first:
            win_action(desktop, "restore-tab")
            wait_for(
                lambda: desktop.find(root, "Reload", "button"), "revoked saved tab"
            )
            return
        win_action(desktop, "tab-move-new-window")
        wait_for(lambda: desktop.count(root, role="window") == 2, "moved tab")
        expect_share_denied(desktop, root, window=2)
        win_action(desktop, "new-tab", window_id=2)
        wait_for(
            lambda: desktop.find(root, "dsh web has restarted"), "revoked duplicate"
        )
        win_action(desktop, "close-current-view", window_id=2)
        wait_for(
            lambda: not desktop.find(root, "dsh web has restarted"), "duplicate closed"
        )
        win_action(desktop, "restore-tab", window_id=2)
        wait_for(
            lambda: desktop.find(root, "dsh web has restarted"), "revoked restored tab"
        )


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
def test_share_started_after_first_failure(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest
):
    runtime.dsh = runtime.dsh.rename(runtime.home / "fixture")
    with runtime.external() as process:
        request.getfixturevalue("app")
        root = loaded(desktop, Launch(process.pid, 3080))
        win_action(desktop, "share")
        wait_for(lambda: desktop.find(root, "Start Sharing"), "share dialog")
    # Drop one health check before starting the relay, then refuse the next.
    with socket.create_server(("127.0.0.1", 3080)) as server:
        server.settimeout(8)
        server.accept()[0].close()
    press(desktop, root, "Start Sharing", 0x20)
    port = urlsplit(wait_for(lambda: share_url(desktop, root), "the share URL")).port
    assert port
    wait_for(lambda: not share_url(desktop, root), "stop on tab disconnect", 8)
    with runtime.external():
        assert port_closed(port)


@pytest.mark.parametrize("runtime", ["manual"], indirect=True)
def test_retry_revokes_saved_tab(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest
):
    runtime.dsh = runtime.dsh.rename(runtime.home / "fixture")
    with runtime.external() as process:
        root = duplicate_external(desktop, request, process.pid)
        win_action(desktop, "close-current-view")
        wait_for(lambda: desktop.count(root, role="tab") == 1, "saved tab")
    button = reconnect_button(desktop, root)
    with runtime.external(foreign=True):
        assert desktop.get(button, "Action.DoAction", "i", 0)
        wait_for(
            lambda: desktop.find(root, "This address no longer serves dsh web"),
            "foreign response on retry",
        )
    with runtime.external():
        win_action(desktop, "restore-tab")
        wait_for(lambda: desktop.find(root, "Reload", "button"), "revoked on retry")


@pytest.mark.parametrize(
    ("runtime", "external"),
    [("user-dsh", True), ("user-dsh", False), ("builtin-dsh", False)],
    indirect=["runtime"],
)
def test_share_after_new_handshake(
    desktop: Desktop, runtime: Runtime, request: pytest.FixtureRequest, external: bool
):
    choice = (
        "Use the Built-in dsh web"
        if runtime.mode == "builtin-dsh"
        else "Open the Default dsh web"
    )
    with runtime.external() if external else nullcontext():
        request.getfixturevalue("app")
        first = wait_for(runtime.launches, "original server")[0]
        root = loaded(desktop, first)
        win_action(desktop, "share")
        press(desktop, root, "Start Sharing", 0x20)
        original = wait_for(lambda: share_url(desktop, root), "original share")
        desktop.key(0xFF1B)
        wait_for(lambda: not desktop.find(root, "Start Sharing"), "dialog closed")
        challenge = runtime.home / "challenge"
        challenge.touch()
        win_action(desktop, "new-window")
        press(desktop, root, choice)
        port = urlsplit(original).port
        assert port
        wait_for(lambda: port_closed(port), "revoked original share", 6)
        challenge.unlink()
        press(desktop, root, choice)
        wait_for(lambda: desktop.count(root, first.title, "window") == 2, "reverified")
        win_action(desktop, "share", window_id=2)
        press(desktop, root, "Start Sharing", 0x20)
        new = wait_for(lambda: share_url(desktop, root), "reverified share", 6)
        assert new != original
        assert runtime.launches() == [first]


@pytest.mark.parametrize("runtime", ["user-dsh", "builtin-dsh"], indirect=True)
def test_late_probe_after_new_handshake(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes]
):
    first = wait_for(runtime.launches, "original server")[0]
    root = loaded(desktop, first)
    win_action(desktop, "new-window")
    choice = (
        "Use the Built-in dsh web"
        if runtime.mode == "builtin-dsh"
        else "Open the Default dsh web"
    )
    # Avoid walking both windows while the old probe's three-second deadline runs.
    chooser = wait_for(lambda: desktop.find(root, choice), "connection chooser")
    original, second = (
        node for _, node, role, _ in desktop.tree(root) if role == "window"
    )
    if desktop.name(second) == first.title:
        original, second = second, original
    pending = runtime.home / "probe-pending"
    (runtime.home / "hold-probe").touch()
    wait_for(pending.exists, "old probe in flight", 8)
    press(desktop, chooser, choice)
    wait_for(
        lambda: desktop.name(second) == first.title == desktop.name(original),
        "new handshake",
    )
    win_action(desktop, "share", window_id=2)
    dialog = wait_for(
        lambda: desktop.find(second, "Share via QR Code", "dialog"), "share dialog"
    )
    press(desktop, dialog, "Start Sharing", 0x20)
    url = urlsplit(wait_for(lambda: share_url(desktop, dialog), "new share"))
    assert url.port
    (runtime.home / "auth").touch()
    pending.unlink()
    wait_for(
        lambda: desktop.find(original, "Sign in to dsh web again"),
        "old tab challenge",
        8,
    )
    assert not port_closed(url.port)
    status, _, _ = exchange(url.port, f"/?{url.query}", {"Host": url.netloc})
    assert " 303 " in status
    assert runtime.launches() == [first]


@pytest.mark.parametrize("runtime", ["builtin-dsh"], indirect=True)
def test_late_probe_after_closing_original(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes]
):
    first = wait_for(runtime.launches, "original server")[0]
    root = loaded(desktop, first)
    pending = runtime.home / "probe-pending"
    (runtime.home / "hold-probe").touch()
    wait_for(pending.exists, "old probe in flight", 8)
    win_action(desktop, "new-tab")
    wait_for(lambda: desktop.count(root, first.title, "tab") == 2, "duplicate")
    win_action(desktop, "close-other-tabs")
    wait_for(lambda: desktop.count(root, role="tab") == 1, "original closed")
    (runtime.home / "auth").touch()
    pending.unlink()
    wait_for(
        lambda: desktop.find(root, "Sign in to dsh web again"), "revoked duplicate", 8
    )
    expect_share_denied(desktop, root)
    win_action(desktop, "restore-tab")
    wait_for(lambda: desktop.find(root, "Reload", "button"), "revoked original")
    assert runtime.launches() == [first]


def expect_share_denied(desktop: Desktop, root: Node, window: int = 1):
    win_action(desktop, "share", window_id=window)
    press(desktop, root, "Start Sharing", 0x20)
    wait_for(
        lambda: desktop.find(root, "Only a local dsh web can be shared."),
        "share denied",
    )
    desktop.key(0xFF1B)
    wait_for(lambda: not desktop.find(root, "Start Sharing"), "share dialog closed")


def port_closed(port: int) -> bool:
    with socket.socket() as probe:
        probe.settimeout(0.5)
        return probe.connect_ex(("127.0.0.1", port)) != 0


@pytest.mark.parametrize("runtime", ["builtin-dsh"], indirect=True)
def test_challenge_then_foreign_revokes_history(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes]
):
    first = wait_for(runtime.launches, "built-in server")[0]
    root = loaded(desktop, first)
    win_action(desktop, "new-tab")
    wait_for(lambda: desktop.count(root, first.title, "tab") == 2, "duplicate")
    win_action(desktop, "close-current-view")
    wait_for(lambda: desktop.count(root, role="tab") == 1, "saved tab")
    drop = runtime.home / "drop"
    drop.touch()
    button = reconnect_button(desktop, root)
    # Only the authenticated retry sees the unrelated page, never the monitor.
    challenge = runtime.home / "challenge"
    challenge.touch()
    drop.unlink()
    assert desktop.get(button, "Action.DoAction", "i", 0)
    wait_for(
        lambda: desktop.find(root, "This address no longer serves dsh web"),
        "foreign response after challenge",
    )
    challenge.unlink()
    win_action(desktop, "restore-tab")
    wait_for(lambda: desktop.find(root, "Reload", "button"), "revoked history")
    assert runtime.launches() == [first]


@pytest.mark.parametrize("runtime", ["builtin-dsh"], indirect=True)
def test_loss_revokes_open_share(desktop: Desktop, runtime: Runtime, app: Popen[bytes]):
    first = wait_for(runtime.launches, "the built-in dsh launch")[0]
    root = loaded(desktop, first)
    win_action(desktop, "share")
    press(desktop, root, "Start Sharing", 0x20)
    port = urlsplit(wait_for(lambda: share_url(desktop, root), "the share URL")).port
    assert port
    with socket.create_connection(("127.0.0.1", port), timeout=1):
        pass
    assert runtime.stop(first)
    wait_for(lambda: not share_url(desktop, root), "the stale link to disappear", 5)
    assert desktop.find(root, "Start Sharing", "switch")
    assert port_closed(port)
    assert app.poll() is None


@pytest.mark.parametrize("runtime", ["builtin-dsh"], indirect=True)
def test_reconnect_only_reloads_requesting_window(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes]
):
    first = wait_for(runtime.launches, "the built-in dsh launch")[0]
    root = loaded(desktop, first)
    win_action(desktop, "new-window")
    press(desktop, root, "Use the Built-in dsh web")
    wait_for(
        lambda: desktop.count(root, first.title, "window") == 2,
        "two windows on the same dsh",
    )
    assert runtime.stop(first)
    wait_for(
        lambda: desktop.count(root, "Disconnected from dsh web", "group") == 2,
        "both windows to report the loss",
        5,
    )
    # An obscured window may expose only the banner, without its children.
    window = next(
        node
        for _, node, role, _ in desktop.tree(root)
        if role == "window" and desktop.find(node, "Reconnect", "button")
    )
    reconnect(desktop, window, runtime, reconnect_button(desktop, window))
    assert desktop.count(root, role="tab") == 2
    assert desktop.count(root, first.title, "window") == 1
    assert app.poll() is None


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_user_dsh_silent_recovery_on_same_port(
    desktop: Desktop, runtime: Runtime, app: Popen[bytes]
):
    """A same-home restarted listener with a valid cookie dismisses the banner."""
    first = wait_for(runtime.launches, "the first dsh launch")[0]
    root = loaded(desktop, first)
    assert runtime.stop(first)
    reconnect_button(desktop, root, 5)
    banner = wait_for(
        lambda: desktop.find(root, "Disconnected from dsh web", "group"),
        "the disconnect banner",
        5,
    )
    desktop.narrate(
        "Reconnect banner appears after dsh disconnects",
        NarrationCue(
            target=banner,
            expect="Reconnect and Dismiss buttons are visible in the banner",
        ),
    )
    assert desktop.find(root, "Dismiss", "button")
    with runtime.external(auth=True, port=first.port):
        wait_for(
            lambda: not desktop.find(root, "Reconnect", "button"),
            "banner auto-dismiss after verified same-port restart",
            10,
        )
        assert not desktop.find(root, "Dismiss", "button")
        assert not desktop.find(root, "Choose Connection", "button")
        assert not desktop.find(root, "Disconnected from dsh web", "group")
        assert desktop.find(root, first.title, "tab")
        desktop.narrate(
            "Same-home listener restarted on the same port with a valid cookie",
            NarrationCue(expect="Banner disappears and the original tab remains"),
        )
    assert app.poll() is None


@pytest.mark.parametrize("runtime", ["user-dsh"], indirect=True)
def test_dismiss_banner_keeps_outage_state_and_reshows_on_change(
    desktop: Desktop, runtime: Runtime, offline: Node
):
    """Dismiss hides the banner without restoring sharing or hiding warnings."""
    reconnect_button(desktop, offline)
    dismiss = wait_for(lambda: desktop.find(offline, "Dismiss", "button"), "dismiss")
    desktop.narrate(
        "Click Dismiss to hide the disconnect banner",
        NarrationCue(
            target=dismiss,
            expect="Banner hides, while sharing remains denied",
        ),
    )
    assert desktop.get(dismiss, "Action.DoAction", "i", 0)
    wait_for(lambda: not desktop.find(offline, "Dismiss", "button"), "banner hidden")
    expect_share_denied(desktop, offline)
    desktop.narrate(
        "Dismiss only hides the banner without restoring sharing",
        NarrationCue(
            expect="Sharing remains denied until the external listener changes"
        ),
    )
    with runtime.external(foreign=True):
        wait_for(
            lambda: desktop.find(offline, "This address no longer serves dsh web"),
            "banner reshows on state change",
            15,
        )
        reshown = wait_for(
            lambda: desktop.find(
                offline, "This address no longer serves dsh web", "group"
            ),
            "the changed banner group",
            5,
        )
        desktop.narrate(
            "Banner reappears after the external listener changes",
            NarrationCue(
                target=reshown,
                expect="Banner reports that this address no longer serves dsh web",
            ),
        )
