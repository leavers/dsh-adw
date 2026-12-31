"""Verify `scripts/install.sh` install, uninstall, and purge for `tree` and `xdg`."""

from __future__ import annotations

import os
import re
import subprocess
from collections.abc import Iterator
from contextlib import contextmanager
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import Thread

import pytest

REPO_ROOT = Path(__file__).resolve().parents[3]
INSTALL_SCRIPT = REPO_ROOT / "scripts/install.sh"
APP_ID = "io.github.leavers.dsh-adw"


class _QuietHandler(SimpleHTTPRequestHandler):
    """Serve static release files without spamming stderr."""

    def log_message(self, format: str, *args: object) -> None:
        return


@contextmanager
def _serve_directory(directory: Path) -> Iterator[str]:
    """Expose `directory` over loopback HTTP for `DSH_ADW_BASE_URL`."""
    handler = partial(_QuietHandler, directory=str(directory))
    with ThreadingHTTPServer(("127.0.0.1", 0), handler) as server:
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}"
        finally:
            server.shutdown()
            thread.join(timeout=2)


def _stage_archive_server(archive_dir: Path, tmp_path: Path) -> tuple[Path, str]:
    """Place the release tarball and checksum under `download/<ver>/` layout."""
    arch = os.uname().machine
    if arch == "amd64":
        arch = "x86_64"
    elif arch == "arm64":
        arch = "aarch64"
    archive = archive_dir / f"dsh-adw-linux-{arch}.tar.gz"
    checksum = archive_dir / f"dsh-adw-linux-{arch}.tar.gz.sha256"
    if not archive.is_file() or not checksum.is_file():
        pytest.fail(f"Missing release archive or checksum in {archive_dir}: {archive}")

    version = os.environ.get("DSH_ADW_ARCHIVE_VERSION", "0.0.0-test")
    web_root = tmp_path / "http"
    target_dir = web_root / "download" / version
    target_dir.mkdir(parents=True)
    (target_dir / archive.name).symlink_to(archive.resolve())
    (target_dir / checksum.name).symlink_to(checksum.resolve())
    return web_root, version


def _script_env(
    tmp_path: Path, base_url: str, version: str, layout: str
) -> tuple[dict[str, str], Path]:
    """Build an isolated environment targeting a temporary prefix and XDG dirs."""
    prefix = tmp_path / f"prefix-{layout}"
    env = os.environ.copy()
    env.update(
        {
            "HOME": str(tmp_path / "home"),
            "XDG_DATA_HOME": str(tmp_path / "xdg-data"),
            "XDG_CACHE_HOME": str(tmp_path / "xdg-cache"),
            "DSH_ADW_BASE_URL": base_url,
            "DSH_ADW_VERSION": version,
            "DSH_ADW_PREFIX": str(prefix),
            "DSH_ADW_LAYOUT": layout,
        }
    )
    Path(env["HOME"]).mkdir(parents=True, exist_ok=True)
    return env, prefix


@pytest.mark.domain_packaging
@pytest.mark.tier_core
@pytest.mark.focus_correctness
@pytest.mark.suite_install_script
@pytest.mark.parametrize("layout", ["tree", "xdg"])
def test_install_uninstall_and_purge(tmp_path: Path, layout: str) -> None:
    """Install from a release archive, run `--version`, uninstall, then purge."""
    raw_dir = os.environ.get("DSH_ADW_ARCHIVE_DIR")
    if not raw_dir:
        pytest.fail("DSH_ADW_ARCHIVE_DIR must be set to test scripts/install.sh")
    web_root, version = _stage_archive_server(Path(raw_dir), tmp_path)

    with _serve_directory(web_root) as base_url:
        env, prefix = _script_env(tmp_path, base_url, version, layout)
        subprocess.run(["sh", str(INSTALL_SCRIPT)], env=env, check=True)

        binary = prefix / "bin/dsh-adw"
        assert binary.is_file()
        if layout == "xdg":
            assert not binary.is_symlink(), "xdg layout must install a real binary"
        else:
            assert binary.is_symlink(), "tree layout should symlink bin/dsh-adw"

        desktop = prefix / f"share/applications/{APP_ID}.desktop"
        schema = prefix / f"share/glib-2.0/schemas/{APP_ID}.gschema.xml"
        compiled = prefix / "share/glib-2.0/schemas/gschemas.compiled"
        icon = prefix / f"share/icons/hicolor/scalable/apps/{APP_ID}.svg"
        locale_root = prefix / "opt/dsh-adw" if layout == "tree" else prefix
        zh_mo = locale_root / "share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo"
        assert desktop.is_file()
        assert f"Exec={binary}" in desktop.read_text(encoding="utf-8")
        assert schema.is_file()
        assert compiled.is_file()
        assert icon.is_file()
        assert zh_mo.is_file()

        manifest = (REPO_ROOT / "build.zig.zon").read_text(encoding="utf-8")
        ver_match = re.search(r'\.version\s*=\s*"([^"]+)"', manifest)
        assert ver_match is not None
        ver = subprocess.run(
            [str(binary), "--version"],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        assert ver.stdout.strip() == f"dsh-adw {ver_match.group(1)}"

        data_sentinel = Path(env["XDG_DATA_HOME"]) / "dsh-adw/data/sentinel"
        cache_sentinel = Path(env["XDG_CACHE_HOME"]) / "dsh-adw/sentinel"
        data_sentinel.parent.mkdir(parents=True, exist_ok=True)
        cache_sentinel.parent.mkdir(parents=True, exist_ok=True)
        data_sentinel.write_text("keep", encoding="utf-8")
        cache_sentinel.write_text("keep", encoding="utf-8")

        subprocess.run(["sh", str(INSTALL_SCRIPT), "--uninstall"], env=env, check=True)
        assert not binary.exists() and not binary.is_symlink()
        assert not desktop.exists()
        assert not schema.exists()
        assert not compiled.exists()
        assert not icon.exists()
        assert not zh_mo.exists()
        if layout == "tree":
            assert not (prefix / "opt/dsh-adw").exists()
        assert data_sentinel.is_file(), "--uninstall must preserve user data"
        assert cache_sentinel.is_file(), "--uninstall must preserve user cache"

        subprocess.run(["sh", str(INSTALL_SCRIPT)], env=env, check=True)
        subprocess.run(["sh", str(INSTALL_SCRIPT), "--purge"], env=env, check=True)
        assert not binary.exists() and not binary.is_symlink()
        assert not (Path(env["XDG_DATA_HOME"]) / "dsh-adw").exists()
        assert not (Path(env["XDG_CACHE_HOME"]) / "dsh-adw").exists()
