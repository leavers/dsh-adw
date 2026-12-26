"""Build and run pytest inside the selected sandbox's private D-Bus session."""

from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path
from tempfile import mkdtemp

_TESTS_DIR = str(Path(__file__).resolve().parents[1])
if _TESTS_DIR not in sys.path:
    sys.path.insert(0, _TESTS_DIR)

from common.dsh_runtime import build_app, prepare_runtime  # noqa: E402


def test(args: list[str]) -> None:
    """Run pytest on a private session bus and fresh HOME/XDG directories."""
    home = Path(mkdtemp(prefix="e2e.", dir=os.environ.get("E2E_STATE", "/tmp")))
    target = os.environ.get("DSH_ADW_TARGET", "prefix").strip() or "prefix"
    prefix: Path | None = None
    if target == "prefix":
        existing_prefix = os.environ.get("E2E_PREFIX")
        if existing_prefix and (Path(existing_prefix) / "bin/dsh-adw").is_file():
            prefix = Path(existing_prefix)
        else:
            prefix = build_app(home / "app")
    run = home / "run"
    run.mkdir(mode=0o700)
    # Fresh profiles would let the Shell welcome dialog capture test input.
    settings = home / "config/glib-2.0/settings/keyfile"
    settings.parent.mkdir(parents=True)
    settings.write_text("[org/gnome/shell]\nwelcome-dialog-last-shown-version='40.0'\n")
    env_updates = {
        "DSH_ADW_E2E_SESSION": "1",
        "DBUS_SYSTEM_BUS_ADDRESS": f"unix:path={run / 'system-bus'}",
        "HOME": str(home),
        "XDG_RUNTIME_DIR": str(home / "run"),
        "XDG_CONFIG_HOME": str(home / "config"),
        "XDG_DATA_HOME": str(home / "data"),
        "XDG_CACHE_HOME": str(home / "cache"),
        "GDK_BACKEND": "wayland",
        # Set before dbus-daemon starts so services it activates (like
        # xdg-desktop-portal, triggered by gnome-shell at startup) see GNOME.
        "XDG_CURRENT_DESKTOP": "GNOME",
        "XDG_SESSION_DESKTOP": "GNOME",
        "XDG_SESSION_TYPE": "wayland",
        "GSETTINGS_BACKEND": "keyfile",
        "GTK_A11Y": "atspi",
        "ATSPI_DBUS_IMPLEMENTATION": "dbus-daemon",
        "GIO_USE_NETWORK_MONITOR": "base",
    }
    if prefix is not None:
        env_updates["E2E_PREFIX"] = str(prefix)
    else:
        os.environ.pop("E2E_PREFIX", None)
    os.environ.update(env_updates)
    bus = "dbus-run-session"
    os.execvp(
        bus,
        [
            bus,
            "--",
            sys.executable,
            "-m",
            "pytest",
            "-o",
            f"cache_dir={home / 'pytest-cache'}",
            *args,
        ],
    )


def main() -> None:
    """Parse the session command and forward pytest arguments unchanged."""
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    # Pytest owns all options after `test`, including --help.
    commands.add_parser("test", add_help=False, help="run pytest")
    for command in ("prepare-host", "prepare-container"):
        prepare_command = commands.add_parser(command, help="prepare runtime caches")
        prepare_command.add_argument("versions", nargs="*", metavar="VERSION")

    options, pytest_args = parser.parse_known_args()
    if options.command == "test":
        test(pytest_args)
        return
    if pytest_args:
        parser.error(f"unrecognized arguments: {' '.join(pytest_args)}")
    if len(options.versions) not in (0, 2):
        parser.error("preparation takes both Node and dsh versions, or neither")
    if options.command == "prepare-container":
        shell = subprocess.check_output(
            ["rpm", "-q", "--qf", "%{VERSION}", "gnome-shell"]
        )
        if not shell.startswith(b"50."):
            raise SystemExit("Expected GNOME Shell 50 in the E2E image.")
        os.environ["HOME"] = "/seed"
    prepare_runtime(options.versions)


if __name__ == "__main__":
    main()
