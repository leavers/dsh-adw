"""Deliver a pending connection to its tab after the original window closes."""

from pathlib import Path
from subprocess import Popen

import pytest
from common.a11y import APP_OBJ
from common.desktop import Desktop, Node, press, wait_for, win_action
from common.narration import NarrationCue
from e2e.session.runtime_fixture import Runtime
from e2e.tab_helpers import CONTROL, chord, drag, shrink, tab_boxes, tabs, window_count

from .test_new_tab_menu import activate_menu_item, menu_items

pytestmark = [
    pytest.mark.domain_tabs,
    pytest.mark.domain_connect,
    pytest.mark.tier_edge,
    pytest.mark.focus_correctness,
    pytest.mark.suite_e2e_ui,
]

CONNECT = "Connect to Dsh"


@pytest.fixture
def runtime(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    runtime = Runtime(tmp_path)
    runtime.configure("none")
    monkeypatch.setenv("E2E_RUNTIME", str(runtime.builtin))
    (tmp_path / "hold-launch").touch()
    yield runtime
    for instance in runtime.launches():
        runtime.stop(instance)


def open_page(desktop: Desktop, root: Node, window_id: int, title: str):
    desktop.activate(
        "load-uri",
        ("s", f"data:text/html,<title>{title}</title>"),
        object_path=f"{APP_OBJ}/window/{window_id}",
    )
    wait_for(lambda: desktop.find(root, title, "window"), title)


@pytest.fixture
def moved(
    desktop: Desktop,
    runtime: Runtime,
    app: Popen[bytes],
    request: pytest.FixtureRequest,
) -> Node:
    root = wait_for(desktop.application, "the application")
    open_page(desktop, root, 1, "Original")
    win_action(desktop, "open-builtin")
    wait_for(runtime.launches, "the loopback listener waiting to announce its URL")
    tab = wait_for(lambda: desktop.find(root, CONNECT, "tab"), "the pending tab")
    desktop.narrate(
        "Move the connecting tab and close the original window",
        NarrationCue(target=tab, expect="The new window keeps the pending tab"),
    )
    method = getattr(request, "param", "action")
    if method in ("menu", "drag"):
        # Keep the tab strip below GNOME Shell’s first-session notification.
        shrink(desktop, (40, 200, 700, 420))
    if method == "drag":
        left, top = desktop.origin()
        x, y = tab_boxes(desktop, root)[1]
        drag(desktop, (left + x + 40, top + y + 17), (1100, 700), steps=20)
    elif method == "menu":
        desktop.right_click(tab)
        wait_for(lambda: menu_items(desktop, root), "the tab context menu", 5)
        activate_menu_item(desktop, root, "Move Tab to New Window", 2)
    else:
        win_action(desktop, "tab-move-new-window")
    wait_for(lambda: window_count(desktop) == 2, "the new window")
    win_action(desktop, "close")
    wait_for(lambda: window_count(desktop) == 1, "the original window to close")
    assert app.poll() is None
    return wait_for(lambda: desktop.find(root, CONNECT, "window"), "the destination")


def finish(desktop: Desktop, runtime: Runtime, target: Node) -> str:
    (instance,) = runtime.launches()
    (runtime.home / "hold-launch").unlink()
    wait_for(lambda: desktop.find(target, instance.title, "tab"), instance.title)
    assert tabs(desktop, target, instance.title) == 1
    assert not tabs(desktop, target, CONNECT)
    assert runtime.launches() == [instance]
    return instance.title


@pytest.mark.parametrize("moved", ["menu", "drag"], indirect=True)
def test_connect_after_transfer(desktop: Desktop, runtime: Runtime, moved: Node):
    title = finish(desktop, runtime, moved)
    assert tabs(desktop, moved) == 1
    assert desktop.name(moved) == title


def test_connect_in_background(desktop: Desktop, runtime: Runtime, moved: Node):
    open_page(desktop, moved, 2, "Foreground")
    title = finish(desktop, runtime, moved)
    assert desktop.name(moved) == "Foreground"
    assert tabs(desktop, moved) == 2
    first = desktop.find(moved, title, "tab")
    second = desktop.find(moved, "Foreground", "tab")
    assert first and second
    assert (
        desktop.get(first, "Component.GetExtents", "u", 1)[0]
        < desktop.get(second, "Component.GetExtents", "u", 1)[0]
    )


def test_background_connection_keeps_chooser(
    desktop: Desktop, runtime: Runtime, moved: Node
):
    open_page(desktop, moved, 2, "Foreground")
    win_action(desktop, "choose-connection", 2)
    choice = "Use the Built-in dsh web"
    wait_for(lambda: desktop.find(moved, choice), "the connection chooser")

    # The first anonymous probe starts when the new WebView binds its target.
    (runtime.home / "hold-probe").touch()
    (runtime.home / "hold-launch").unlink()
    pending = runtime.home / "probe-pending"
    wait_for(pending.exists, "the background tab's probe")
    pending.unlink()
    assert desktop.name(moved) == "Foreground"
    assert desktop.find(moved, choice)

    # Closing the selected tab exposes the loaded title without leaving the chooser.
    win_action(desktop, "close-current-view", 2)
    (instance,) = runtime.launches()
    wait_for(lambda: desktop.name(moved) == instance.title, "the loaded background tab")
    assert desktop.find(moved, choice)


def test_connect_after_second_move(desktop: Desktop, runtime: Runtime, moved: Node):
    open_page(desktop, moved, 2, "Middle")
    chord(desktop, 0xFF09, CONTROL)
    wait_for(lambda: desktop.name(moved) == CONNECT, "the pending tab selected")
    win_action(desktop, "tab-move-new-window", 2)
    wait_for(lambda: desktop.name(moved) == "Middle", "the middle window left behind")
    root = wait_for(desktop.application, "the application")
    last = wait_for(lambda: desktop.find(root, CONNECT, "window"), "the last window")
    title = finish(desktop, runtime, last)
    assert desktop.name(last) == title
    assert tabs(desktop, moved) == tabs(desktop, last) == 1


def test_close_moved_tab_keeps_shared_launch(
    desktop: Desktop, runtime: Runtime, moved: Node
):
    win_action(desktop, "open-builtin", 2)
    wait_for(lambda: tabs(desktop, moved, CONNECT) == 2, "a second waiting tab")
    win_action(desktop, "close-other-tabs", 2)
    wait_for(lambda: tabs(desktop, moved) == 1, "the moved tab to close")
    finish(desktop, runtime, moved)
    assert tabs(desktop, moved) == 1


def test_failed_transfer_can_retry(desktop: Desktop, runtime: Runtime, moved: Node):
    (first,) = runtime.launches()
    assert runtime.stop(first)
    failure = "The built-in runtime could not be installed."
    wait_for(lambda: desktop.find(moved, failure), "the failure in the new window")
    assert tabs(desktop, moved, CONNECT) == 1
    (runtime.home / "hold-launch").unlink()
    press(desktop, moved, "Use the Built-in dsh web")
    wait_for(lambda: len(runtime.launches()) == 2, "the retry")
    title = runtime.launches()[1].title
    wait_for(lambda: desktop.name(moved) == title, "the retry to load in place")
    assert tabs(desktop, moved) == 1
