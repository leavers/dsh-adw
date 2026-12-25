"""Application build, run, and cleanup commands."""

from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

from .common.cli import (
    RecipeHelp,
    dispatch_module,
    exec_cmd,
    make_parser,
    passthrough_recipe,
    repo_root,
    run_cmd,
    simple_recipe,
)

CONTAINER_IMAGES = {
    "ubuntu": "ubuntu:26.10",
    "fedora": "registry.fedoraproject.org/fedora:43",
}


def _infer_installer(image: str) -> str:
    """Guess `apt` or `dnf` from a container image name."""
    lowered = image.lower()
    if "ubuntu" in lowered or "debian" in lowered:
        return "apt"
    if any(name in lowered for name in ("fedora", "centos", "rhel")):
        return "dnf"
    print(
        f"app::run: cannot tell the installer from {image}; pass --install apt or --install dnf",
        file=sys.stderr,
    )
    raise SystemExit(2)


def _wayland_socket() -> tuple[Path, str]:
    """Locate the host Wayland socket required for container GUI sessions."""
    if os.environ.get("XDG_SESSION_TYPE", "") != "wayland":
        print("app::run: container runs require a Wayland session", file=sys.stderr)
        raise SystemExit(1)
    display = os.environ.get("WAYLAND_DISPLAY", "")
    if not display:
        print("app::run: WAYLAND_DISPLAY is not set", file=sys.stderr)
        raise SystemExit(1)
    if display.startswith("/"):
        socket = Path(display)
    else:
        runtime_dir = os.environ.get("XDG_RUNTIME_DIR", "")
        if not runtime_dir:
            print("app::run: XDG_RUNTIME_DIR is not set", file=sys.stderr)
            raise SystemExit(1)
        socket = Path(runtime_dir) / display
    if not socket.is_socket():
        print(f"app::run: no Wayland socket at {socket}", file=sys.stderr)
        raise SystemExit(1)
    return socket, socket.name


def _ensure_package(root: Path, pkg_format: str) -> Path:
    """Build `dist/<pkg_format>/` if no package archive is present yet."""
    packages = root / "dist" / pkg_format
    pattern = "*.deb" if pkg_format == "deb" else "*.rpm"
    if not any(packages.glob(pattern)):
        print(f"no {pkg_format} package in dist; building it")
        rc = run_cmd(["just", "package::build", pkg_format], cwd=root).returncode
        if rc != 0:
            raise SystemExit(rc)
    return packages


def _ensure_runtime_cache(root: Path) -> Path:
    """Return the cached dsh runtime directory, building it with zig if needed."""
    cache_home = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    default_runtime = cache_home / "dsh-adw" / "smoke" / "seed" / "dsh-adw" / "runtime"
    runtime = Path(os.environ.get("RUNTIME_CACHE", str(default_runtime)))
    if runtime.parts[-2:] != ("dsh-adw", "runtime"):
        print(
            f"app::run: RUNTIME_CACHE must end in /dsh-adw/runtime: {runtime}",
            file=sys.stderr,
        )
        raise SystemExit(2)
    if not (runtime / ".complete").is_file():
        if shutil.which("zig") is None:
            print(
                "app::run: zig is needed to prepare the dsh runtime",
                file=sys.stderr,
            )
            raise SystemExit(1)
        print(f"preparing the dsh runtime in {runtime}")
        data_home = str(runtime.parent.parent)
        rc = run_cmd(
            ["zig", "build", "e2e-runtime"],
            cwd=root,
            env={"XDG_DATA_HOME": data_home},
        ).returncode
        if rc != 0:
            raise SystemExit(rc)
    return runtime


def _run_host() -> int:
    """Build the native binary and run it on the host."""
    rc = run_cmd(["zig", "build"]).returncode
    if rc != 0:
        return rc
    return run_cmd(["zig-out/bin/dsh-adw"]).returncode


def _run_flatpak(root: Path, offline: bool = False) -> int:
    """Build, user-install, and launch the Flatpak application."""
    flatpak_dir = root / "flatpak"
    # Persistent Zig caches mounted into the module sandbox, because the
    # default module build dir (`build/dsh-adw-N`) changes on every build and
    # loses both local and global Zig caches. Keep them under XDG_CACHE_HOME.
    cache_base = (
        Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        / "dsh-adw"
        / "zig-flatpak"
    )
    zig_global = cache_base / "global"
    zig_local = cache_base / "local"
    zig_global.mkdir(parents=True, exist_ok=True)
    zig_local.mkdir(parents=True, exist_ok=True)

    # Keep the temporary manifest next to the original so relative `path:`
    # sources resolve the same way, on its own cache branch so concurrent
    # worktrees do not evict each other's non-dir module cache entries.
    manifest_src = flatpak_dir / "io.github.leavers.dsh-adw.yml"
    manifest_tmp = flatpak_dir / ".dsh-adw-run.manifest.yml"
    manifest_text = manifest_src.read_text()
    env_line = (
        "      env:\n        ZIG_GLOBAL_CACHE_DIR: /run/build/dsh-adw/zig-cache-global"
    )
    assert env_line in manifest_text, "manifest ZIG_GLOBAL_CACHE_DIR block missing"
    manifest_text = manifest_text.replace(
        env_line,
        "      build-args:\n"
        f"        - --bind-mount=/run/zig-global={zig_global}\n"
        f"        - --bind-mount=/run/zig-local={zig_local}\n"
        "      env:\n"
        "        ZIG_GLOBAL_CACHE_DIR: /run/zig-global\n"
        "        ZIG_LOCAL_CACHE_DIR: /run/zig-local",
        1,
    )
    manifest_tmp.write_text(manifest_text)

    disable_download = " --disable-download" if offline else ""
    # FLATPAK_BINARY=flatpak prevents baking /app/bin/flatpak into the exported desktop entry.
    # State stays in ./.flatpak-builder, which may be a symlink to a shared cache.
    builder_cmd = (
        f"export FLATPAK_USER_DIR=~/.local/share/flatpak && cd '{flatpak_dir}' && "
        f"flatpak-builder --user --install --force-clean{disable_download} "
        f"build-dir {manifest_tmp.name}"
    )
    try:
        rc = run_cmd(
            [
                "flatpak",
                "run",
                "--env=FLATPAK_BINARY=flatpak",
                "--command=sh",
                "org.flatpak.Builder",
                "-c",
                builder_cmd,
            ],
            cwd=flatpak_dir,
        ).returncode
    finally:
        manifest_tmp.unlink(missing_ok=True)
    if rc != 0:
        return rc
    shutil.rmtree(flatpak_dir / "build-dir", ignore_errors=True)
    return run_cmd(["flatpak", "run", "io.github.leavers.dsh-adw"]).returncode


def _run_container(
    root: Path, distro: str | None, image: str | None, install: str | None
) -> int:
    """Launch the packaged app inside an isolated podman container on the host Wayland display."""
    if shutil.which("podman") is None:
        print("app::run: podman is required for container runs", file=sys.stderr)
        return 1
    chosen_image = image or CONTAINER_IMAGES[distro or "ubuntu"]
    chosen_install = install or _infer_installer(chosen_image)
    pkg_format = "deb" if chosen_install == "apt" else "rpm"
    socket, wayland = _wayland_socket()
    packages = _ensure_package(root, pkg_format)
    runtime = _ensure_runtime_cache(root)
    container_script = Path(__file__).resolve().with_name("manual_session.sh")
    cn_mirror = root / "scripts" / "ci" / "cn-mirror.sh"

    exec_cmd(
        [
            "podman",
            "run",
            "--rm",
            "--name",
            f"dsh-adw-manual-{os.getpid()}",
            "-e",
            "HOME=/root",
            "-e",
            "LANG=C.UTF-8",
            "-e",
            "LC_ALL=C.UTF-8",
            "-e",
            "XDG_RUNTIME_DIR=/tmp/dsh-adw-run",
            "-e",
            f"WAYLAND_DISPLAY={wayland}",
            "-e",
            "WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1",
            "-e",
            f"DSH_ADW_CN_MIRROR={os.environ.get('DSH_ADW_CN_MIRROR', '')}",
            "-v",
            f"{socket}:/tmp/dsh-adw-run/{wayland}",
            "-v",
            f"{container_script}:/manual-session.sh:ro",
            "-v",
            f"{cn_mirror}:/cn-mirror.sh:ro",
            "-v",
            f"{packages}:/pkg:ro",
            "-v",
            f"{runtime}:/runtime-cache:ro",
            chosen_image,
            "sh",
            "/manual-session.sh",
            chosen_install,
            "/pkg",
            "/runtime-cache",
        ]
    )


def _run_handler(argv: list[str]) -> int:
    """Parse arguments for `just app::run` and dispatch to host, flatpak, or container."""
    parser = make_parser(
        RecipeHelp(
            "app",
            "run",
            "Build and run the application locally, as a Flatpak, or in a throwaway container.",
            examples=(
                "just app::run",
                "just app::run --target flatpak",
                "just app::run --target flatpak --offline",
                "just app::run ubuntu",
                "just app::run fedora --image registry.fedoraproject.org/fedora:45",
                "DSH_ADW_CN_MIRROR=1 just app::run ubuntu",
            ),
            epilog_note=(
                "Container runs draw on your Wayland compositor via software rendering while keeping\n"
                "dconf, HOME, and the session bus isolated inside the container (no host tray or CJK fonts)."
            ),
        )
    )
    parser.add_argument(
        "distro",
        nargs="?",
        choices=("ubuntu", "fedora"),
        help="Run a manual container session on ubuntu (ubuntu:26.10) or fedora (fedora:43).",
    )
    parser.add_argument(
        "--target",
        choices=("host", "flatpak", "ubuntu", "fedora"),
        default=None,
        help="Execution target: host (default), flatpak, ubuntu, or fedora.",
    )
    parser.add_argument(
        "--image",
        default=None,
        help="Container image override (implies container mode; inferred installer from name).",
    )
    parser.add_argument(
        "--install",
        choices=("apt", "dnf"),
        default=None,
        help="Container package manager override (apt or dnf).",
    )
    parser.add_argument(
        "--offline",
        action="store_true",
        help="With --target flatpak, pass --disable-download to flatpak-builder.",
    )
    args = parser.parse_args(argv)

    if args.distro and args.target:
        parser.error("pass either a positional distro or --target, not both")

    target = (
        args.target
        or args.distro
        or ("container" if (args.image or args.install) else "host")
    )
    if target in ("host", "flatpak") and (args.image or args.install):
        parser.error(f"--image/--install cannot be combined with --target {target}")
    if args.offline and target != "flatpak":
        parser.error("--offline is only supported with --target flatpak")

    root = repo_root()
    if target == "host":
        return _run_host()
    if target == "flatpak":
        return _run_flatpak(root, offline=args.offline)
    container_distro = target if target in ("ubuntu", "fedora") else None
    return _run_container(root, container_distro, args.image, args.install)


def _clean_action() -> int:
    """Remove build, package, and Flatpak intermediate directories."""
    root = repo_root()
    for rel in (
        ".zig-cache",
        "zig-out",
        "zig-pkg",
        "dist",
        "flatpak/build-dir",
        "flatpak/.flatpak-builder",
    ):
        shutil.rmtree(root / rel, ignore_errors=True)
    return 0


_HANDLERS = {
    "build": passthrough_recipe(
        RecipeHelp(
            "app",
            "build",
            "Compile and install the native binary into zig-out/.",
            examples=(
                "just app::build",
                "just app::build -Doptimize=ReleaseSafe",
            ),
        ),
        ["zig", "build"],
        arg_name="ZIG_ARGS",
        arg_help="Optional flags forwarded to `zig build`.",
    ),
    "run": _run_handler,
    "clean": simple_recipe(
        RecipeHelp(
            "app",
            "clean",
            "Remove build intermediates, installed artifacts, packages, and Flatpak build trees.",
            examples=("just app::clean",),
        ),
        _clean_action,
    ),
}


def dispatch(recipe: str, argv: list[str]) -> int:
    """Dispatch an `app` module recipe."""
    return dispatch_module("app", _HANDLERS, recipe, argv)
