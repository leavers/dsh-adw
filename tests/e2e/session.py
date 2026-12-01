"""Build and run the E2E app in the selected private GNOME session."""

import argparse
import os
import subprocess
import sys
from pathlib import Path
from tempfile import mkdtemp


def prepare(versions: list[str]):
    """Fetch Zig packages and, on a cache miss, install the pinned runtime."""
    seed = Path(os.environ["HOME"])
    os.environ["XDG_DATA_HOME"] = str(seed)
    subprocess.run(["zig", "build", "--fetch=all"], check=True)
    if not versions:
        return
    subprocess.run(["zig", "build", "e2e-runtime"], check=True, timeout=600)
    runtime = seed / "dsh-adw/runtime"
    node = [str(runtime / "node/bin/node")]
    installed = [
        subprocess.check_output([*node, "--version"], text=True).strip(),
        subprocess.check_output(
            [
                *node,
                "-p",
                'require("./dsh/node_modules/@deepseek-ai/dsh/package.json").version',
            ],
            cwd=runtime,
            text=True,
        ).strip(),
    ]
    if installed != versions:
        raise SystemExit(f"Expected runtime {versions}, got {installed}.")


def test(args: list[str]):
    """Run pytest on a private session bus and fresh HOME/XDG directories."""
    home = Path(mkdtemp(prefix="e2e.", dir=os.environ.get("E2E_STATE", "/tmp")))
    prefix = home / "app"
    subprocess.run(["zig", "build", "--prefix", str(prefix)], check=True)
    run = home / "run"
    run.mkdir(mode=0o700)
    # Fresh profiles would let the Shell welcome dialog capture test input.
    settings = home / "config/glib-2.0/settings/keyfile"
    settings.parent.mkdir(parents=True)
    settings.write_text("[org/gnome/shell]\nwelcome-dialog-last-shown-version='40.0'\n")
    os.environ.update(
        DSH_ADW_E2E_SESSION="1",
        E2E_PREFIX=str(prefix),
        DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={run / 'system-bus'}",
        HOME=str(home),
        XDG_RUNTIME_DIR=str(home / "run"),
        XDG_CONFIG_HOME=str(home / "config"),
        XDG_DATA_HOME=str(home / "data"),
        XDG_CACHE_HOME=str(home / "cache"),
        GDK_BACKEND="wayland",
        GSETTINGS_BACKEND="keyfile",
        GTK_A11Y="atspi",
        ATSPI_DBUS_IMPLEMENTATION="dbus-daemon",
    )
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


def main():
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
    prepare(options.versions)


if __name__ == "__main__":
    main()
