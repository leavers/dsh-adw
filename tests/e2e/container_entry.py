"""Build the app or seed its runtime inside the Fedora E2E container."""

import os
import subprocess
import sys
from pathlib import Path
from tempfile import mkdtemp


def prepare(versions):
    """Fetch Zig packages and, on a cache miss, install the pinned runtime."""
    shell = subprocess.check_output(["rpm", "-q", "--qf", "%{VERSION}", "gnome-shell"])
    if not shell.startswith(b"50."):
        raise SystemExit("Expected GNOME Shell 50 in the E2E image.")
    os.environ.update(HOME="/seed", XDG_DATA_HOME="/seed")
    subprocess.run(["zig", "build", "--fetch=all"], check=True)
    if not versions:
        return
    subprocess.run(["zig", "build", "e2e-runtime"], check=True, timeout=600)
    runtime = Path("/seed/dsh-adw/runtime")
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


def test(args):
    """Run pytest on a private session bus and fresh HOME/XDG directories."""
    subprocess.run(["zig", "build", "--prefix", "/tmp/e2e-app"], check=True)
    home = Path(mkdtemp(prefix="e2e.", dir="/tmp"))
    (home / "run").mkdir(mode=0o700)
    os.environ.update(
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
            "cache_dir=/tmp/pytest-cache",
            *args,
        ],
    )


if __name__ == "__main__":
    command, *arguments = sys.argv[1:]
    if command == "prepare":
        prepare(arguments)
    else:
        test(arguments)
