"""Preferences and persistent application state shared by GNOME scenarios."""

import os
from contextlib import contextmanager
from pathlib import Path
from subprocess import Popen, TimeoutExpired
from tempfile import TemporaryFile

from common.desktop import Desktop, Node, wait_for


def click_button(desktop: Desktop, root: Node, name: str):
    """Wait for a GTK button and trigger its primary AT-SPI action."""
    node = wait_for(lambda: desktop.find(root, name, "button"), f"button {name!r}")
    assert desktop.get(node, "Action.DoAction", "i", 0), f"Could not click {name!r}"


def open_preferences_with(
    desktop: Desktop, root: Node, expected_labels: tuple[str, ...]
):
    """Open Preferences and wait until every `expected_labels` row is visible."""
    desktop.activate("preferences")
    for label in expected_labels:
        wait_for(lambda text=label: desktop.find(root, text), f"saved {label!r}")


@contextmanager
def launch_app_in_state(desktop: Desktop, state_dir: Path):
    """Run one `dsh-adw` instance against an existing `state_dir` XDG root."""
    data = state_dir / "data" / "dsh-adw"
    data.mkdir(parents=True, exist_ok=True)
    (state_dir / "workspace").mkdir(exist_ok=True)
    runtime_link = data / "runtime"
    if not runtime_link.exists():
        runtime_link.symlink_to(os.environ["E2E_RUNTIME"], target_is_directory=True)
    prefix = Path(os.environ["E2E_PREFIX"])
    env = os.environ | {
        "HOME": str(state_dir),
        "XDG_DATA_HOME": str(data.parent),
        "XDG_CONFIG_HOME": str(state_dir / "config"),
        "XDG_CACHE_HOME": str(state_dir / "cache"),
        "GSETTINGS_SCHEMA_DIR": str(prefix / "share/glib-2.0/schemas"),
    }
    with TemporaryFile() as log:
        process = Popen([prefix / "bin/dsh-adw"], env=env, stdout=log, stderr=log)
        try:
            wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")
            root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
            assert process.poll() is None
            yield root
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except TimeoutExpired:
                    process.kill()
                    process.wait()
            wait_for(lambda: not desktop.application(), "dsh-adw to exit cleanly")
            log.seek(0)
            output = log.read().decode(errors="replace")
            assert "CRITICAL" not in output, f"app logged critical:\n{output}"
