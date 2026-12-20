"""Application target abstraction (`prefix`, `installed`, `flatpak`) for CI tests."""

from __future__ import annotations

import os
import shutil
import subprocess
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

from jeepney.io.blocking import open_dbus_connection

from common.a11y import APP_OBJ, activate_gtk_action
from common.compositors import BaseCompositor
from common.dsh_runtime import resolve_host_runtime

TargetKind = Literal["prefix", "installed", "flatpak"]

APP_ID = "io.github.leavers.dsh-adw"
TARGET_ENV = "DSH_ADW_TARGET"
FLATPAK_INSTALL_ENV = "DSH_ADW_FLATPAK_INSTALL_DIR"
_VALID_TARGETS: frozenset[str] = frozenset({"prefix", "installed", "flatpak"})
_FLATPAK_FORWARD_ENV = (
    "DEEPSEEK_BASE_URL",
    "DEEPSEEK_API_KEY",
    "DSH_TEST_LAN_HOST",
    "DSH_ADW_TEST_REGISTRY",
)


def flatpak_install_dir() -> Path:
    """Return the host user Flatpak installation directory."""
    if explicit := os.environ.get(FLATPAK_INSTALL_ENV):
        return Path(explicit).expanduser()
    if user_dir := os.environ.get("FLATPAK_USER_DIR"):
        return Path(user_dir).expanduser()
    if xdg_data := os.environ.get("XDG_DATA_HOME"):
        return Path(xdg_data).expanduser() / "flatpak"
    return Path.home() / ".local/share/flatpak"


@dataclass(frozen=True)
class AppTarget:
    """Resolve binary commands, isolated environments, and settings per target."""

    kind: TargetKind
    prefix: Path | None = None
    app_id: str = APP_ID

    @classmethod
    def current(cls) -> AppTarget:
        """Build the active target from `DSH_ADW_TARGET` and `E2E_PREFIX`."""
        raw = os.environ.get(TARGET_ENV, "prefix").strip() or "prefix"
        if raw not in _VALID_TARGETS:
            raise ValueError(
                f"{TARGET_ENV} must be one of {sorted(_VALID_TARGETS)}, got {raw!r}"
            )
        kind: TargetKind = raw  # type: ignore[assignment]
        if kind != "prefix":
            return cls(kind=kind, prefix=None)
        explicit = os.environ.get("E2E_PREFIX")
        prefix = Path(explicit) if explicit else None
        return cls(kind=kind, prefix=prefix)

    @property
    def is_flatpak(self) -> bool:
        """Return True when tests execute against the installed Flatpak image."""
        return self.kind == "flatpak"

    def binary_path(self) -> Path:
        """Return the native executable path for `prefix` or `installed` targets."""
        if self.kind == "flatpak":
            raise ValueError("Flatpak target uses `flatpak run`, not a host binary.")
        if self.prefix is not None:
            return self.prefix / "bin/dsh-adw"
        if self.kind == "prefix":
            return Path(os.environ["E2E_PREFIX"]) / "bin/dsh-adw"
        found = shutil.which("dsh-adw")
        if found is None:
            raise FileNotFoundError("dsh-adw executable not found on PATH.")
        return Path(found)

    def command(
        self,
        *args: str,
        env: Mapping[str, str] | None = None,
        extra_flatpak: Sequence[str] = (),
    ) -> list[str]:
        """Build the argv to launch `dsh-adw` under the active target."""
        if self.kind != "flatpak":
            return [str(self.binary_path()), *args]

        cmd = [
            "flatpak",
            "run",
            # Disabling WebKit's sub-sandbox runs WebKitWebProcess inside the
            # main Flatpak sandbox, where xdg-dbus-proxy only grants talk (not
            # own) for `<app-id>.Sandboxed.*` on /run/flatpak/at-spi-bus unless
            # `--a11y-own-name` is passed.
            f"--a11y-own-name={self.app_id}.Sandboxed.*",
            "--env=GTK_A11Y=atspi",
            "--env=GSETTINGS_BACKEND=keyfile",
            "--env=WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1",
        ]
        if env is not None:
            for key in _FLATPAK_FORWARD_ENV:
                if key in env:
                    cmd.append(f"--env={key}={env[key]}")
            if home := env.get("HOME"):
                workspace = Path(home) / "workspace"
                if workspace.is_dir():
                    cmd.append(f"--filesystem={workspace}:rw")
        cmd.extend(extra_flatpak)
        cmd.extend([self.app_id, *args])
        return cmd

    def prepare_env(
        self,
        tmp_path: Path,
        *,
        need_runtime: bool = False,
        extra: Mapping[str, str] | None = None,
    ) -> dict[str, str]:
        """Build an isolated environment suitable for the active target."""
        if self.kind == "flatpak":
            env = BaseCompositor.private_environment(
                tmp_path, prefix=None, runtime=None, extra=extra
            )
            (tmp_path / "workspace").mkdir(exist_ok=True)
            _prepare_flatpak_home(tmp_path, self.app_id)
            install = flatpak_install_dir()
            if install.is_dir():
                env["FLATPAK_USER_DIR"] = str(install)
            return env

        runtime = resolve_host_runtime() if need_runtime else None
        schema_prefix = (
            Path(os.environ["E2E_PREFIX"]) if self.kind == "prefix" else self.prefix
        )
        env = BaseCompositor.private_environment(
            tmp_path, prefix=schema_prefix, runtime=runtime, extra=extra
        )
        (tmp_path / "workspace").mkdir(exist_ok=True)
        return env

    def gsettings(self, env: Mapping[str, str], *args: str) -> str:
        """Run `gsettings` against the isolated keyfile store for the active target."""
        cmd = (
            [
                "flatpak",
                "run",
                "--command=gsettings",
                "--env=GSETTINGS_BACKEND=keyfile",
                self.app_id,
                *args,
            ]
            if self.kind == "flatpak"
            else ["gsettings", *args]
        )
        result = subprocess.run(
            cmd, env=dict(env), capture_output=True, text=True, check=True
        )
        return result.stdout.strip()

    def stop_instance(
        self,
        process: subprocess.Popen[bytes],
        env: Mapping[str, str],
        instance_id: str | None = None,
    ) -> None:
        """Ensure a Flatpak instance exits cleanly without killing sibling instances."""
        if self.kind != "flatpak" or process.poll() is not None:
            return
        if bus_addr := env.get("DBUS_SESSION_BUS_ADDRESS"):
            try:
                with open_dbus_connection(bus_addr) as session:
                    activate_gtk_action(session, "quit", object_path=APP_OBJ)
                process.wait(timeout=5)
                return
            except Exception:  # noqa: BLE001 - fall back to flatpak kill
                pass
        target_id = (
            instance_id
            or _find_flatpak_instance(process.pid, env)
            or _find_flatpak_by_app(self.app_id, env)
        )
        if target_id:
            subprocess.run(
                ["flatpak", "kill", target_id],
                env=dict(env),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                timeout=5,
            )
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass


def _flatpak_ps(columns: str, env: Mapping[str, str]) -> list[list[str]]:
    """Run `flatpak ps --columns=<columns>` and split each row into fields."""
    try:
        output = subprocess.check_output(
            ["flatpak", "ps", f"--columns={columns}"],
            env=dict(env),
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
    except Exception:  # noqa: BLE001 - best-effort cleanup
        return []
    return [line.split() for line in output.splitlines() if line.strip()]


def _find_flatpak_instance(pid: int, env: Mapping[str, str]) -> str | None:
    """Resolve the Flatpak instance ID whose PID descends from `pid`."""
    pids = _descendant_pids(pid)
    for parts in _flatpak_ps("instance,pid,child-pid", env):
        if len(parts) >= 2 and any(
            part.isdigit() and int(part) in pids for part in parts[1:]
        ):
            return parts[0]
    return None


def _find_flatpak_by_app(app_id: str, env: Mapping[str, str]) -> str | None:
    """Fallback instance lookup scoped to the test's isolated `XDG_RUNTIME_DIR`."""
    for parts in _flatpak_ps("instance,application", env):
        if len(parts) >= 2 and parts[1] == app_id:
            return parts[0]
    return None


def _direct_children(pid: int) -> list[int]:
    """Read direct child PIDs of `pid` across all threads in `/proc`."""
    children: list[int] = []
    for path in Path(f"/proc/{pid}/task").glob("*/children"):
        try:
            raw = path.read_text(encoding="utf-8")
        except OSError:
            continue
        children.extend(int(tok) for tok in raw.split() if tok.isdigit())
    return children


def _descendant_pids(root_pid: int) -> set[int]:
    """Return `root_pid` and its direct/indirect child PIDs from `/proc`."""
    found = {root_pid}
    queue = [root_pid]
    while queue:
        for child in _direct_children(queue.pop()):
            if child not in found:
                found.add(child)
                queue.append(child)
    return found


def _prepare_flatpak_home(tmp_path: Path, app_id: str) -> None:
    """Link the host Flatpak repo and create the sandbox keyfile directory."""
    install = flatpak_install_dir()
    if install.is_dir():
        share = tmp_path / ".local/share"
        share.mkdir(parents=True, exist_ok=True)
        link = share / "flatpak"
        if not link.exists() and not link.is_symlink():
            link.symlink_to(install, target_is_directory=True)
    settings_dir = tmp_path / ".var/app" / app_id / "config/glib-2.0/settings"
    settings_dir.mkdir(parents=True, exist_ok=True)


__all__ = [
    "APP_ID",
    "FLATPAK_INSTALL_ENV",
    "TARGET_ENV",
    "AppTarget",
    "TargetKind",
    "flatpak_install_dir",
]
