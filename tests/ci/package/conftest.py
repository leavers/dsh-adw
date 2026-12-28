"""Run the installed app on a headless Weston compositor spaced away from the host.

The package is already installed before these tests run: ``scripts/ci/smoke.sh``
installs it and then starts pytest under ``dbus-run-session``, which gives every
test its own private buses.

Set ``RUNTIME_CACHE`` to a directory holding a prepared dsh runtime to skip
the first-run download; ``just package::smoke`` passes the cached one.
"""

from __future__ import annotations

import os
import subprocess
from collections.abc import Iterator
from contextlib import ExitStack
from pathlib import Path

import pytest
from common.a11y import connect_a11y, find_app, wait_for
from common.compositors import BaseCompositor, StartedCompositor, WestonCompositor
from common.services.process import log_tail, spawn
from jeepney.io.blocking import DBusConnection, open_dbus_connection

SCHEMA = "io.github.leavers.dsh-adw"
BUDGET = 30  # seconds for the page to render once the app is running


@pytest.fixture(scope="session")
def runtime_env(tmp_path_factory: pytest.TempPathFactory) -> Iterator[dict[str, str]]:
    """Start headless Weston and yield an isolated env using system schemas."""
    home = tmp_path_factory.mktemp("smoke")
    run_dir = home / "run"
    run_dir.mkdir(mode=0o700)
    prepared = os.environ.get("RUNTIME_CACHE")
    env = BaseCompositor.private_environment(
        home,
        prefix=None,
        runtime=Path(prepared) if prepared else None,
        extra={
            "XDG_RUNTIME_DIR": str(run_dir),
            "GTK_A11Y": "atspi",
            "ATSPI_DBUS_IMPLEMENTATION": "dbus-daemon",
            # A GitHub job container has no CAP_SYS_ADMIN, so bwrap cannot create
            # the namespaces WebKit's sandbox needs and the app dies in the proxy.
            "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS": "1",
        },
    )
    with ExitStack() as stack:
        WestonCompositor().start(stack, env, show=False)
        yield env


@pytest.fixture
def instance(runtime_env: dict[str, str]) -> Iterator[StartedCompositor]:
    """Start the installed app already pointed at the built-in session."""
    subprocess.run(
        ["gsettings", "set", SCHEMA, "default-mode", "builtin-dsh"],
        env=runtime_env,
        check=True,
    )
    with ExitStack() as stack:
        process, log = spawn(stack, "dsh-adw", ["dsh-adw"], runtime_env)
        yield StartedCompositor(process, lambda: log_tail(log))


@pytest.fixture
def bus(instance: StartedCompositor) -> Iterator[DBusConnection]:
    """The accessibility bus, with the installed app registered on it."""
    with ExitStack() as stack:
        session = stack.enter_context(open_dbus_connection())
        access = stack.enter_context(connect_a11y(session, timeout=BUDGET))
        wait_for(
            lambda: find_app(access),
            "dsh-adw in the accessibility tree",
            timeout=BUDGET,
        )
        yield access
