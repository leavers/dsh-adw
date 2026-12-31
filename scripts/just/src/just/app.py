"""Application build, run, and cleanup commands."""

from __future__ import annotations

import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
from collections.abc import Mapping, Sequence
from pathlib import Path

from . import demo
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

APP_ID = "io.github.leavers.dsh-adw"

CONTAINER_IMAGES = {
    "ubuntu": "ubuntu:26.10",
    "fedora": "registry.fedoraproject.org/fedora:44",
}

HEARTBEAT_INTERVAL = 10.0

NODE_OFFICIAL_URL = "https://nodejs.org/dist"
NODE_MIRROR_URL = "https://cdn.npmmirror.com/binaries/node"
NPM_REGISTRY_URL = "https://registry.npmjs.org/"


def _cn_mirror_state() -> tuple[str | None, str]:
    """Return the raw DSH_ADW_CN_MIRROR value and a human-readable state."""
    raw = os.environ.get("DSH_ADW_CN_MIRROR")
    if raw is None or raw == "":
        return raw, "unset (disabled; using distribution default sources)"
    if raw == "1":
        return raw, "1 (enabled; using mainland China package mirrors)"
    if raw == "0":
        return raw, "0 (disabled; using distribution default sources)"
    return raw, f"{raw} (invalid; only 1 enables mirrors, cn-mirror.sh will reject it)"


def _package_source(installer: str, image: str | None = None) -> str:
    """Describe the package-manager source selected by DSH_ADW_CN_MIRROR."""
    enabled = os.environ.get("DSH_ADW_CN_MIRROR") == "1"
    if installer == "apt":
        if image is not None and "debian" in image.lower():
            if enabled:
                return (
                    "apt uses https://mirrors.tuna.tsinghua.edu.cn/debian "
                    "and .../debian-security"
                )
            return "apt uses Debian's default sources (deb.debian.org)"
        if enabled:
            return "apt uses https://mirrors.tuna.tsinghua.edu.cn/ubuntu"
        return "apt uses Ubuntu's default sources (archive.ubuntu.com, security.ubuntu.com)"
    if installer == "dnf":
        if enabled:
            return (
                "dnf uses https://mirrors.aliyun.com/fedora "
                "with fallback mirrors.tuna.tsinghua.edu.cn/fedora"
            )
        return "dnf uses Fedora's default metalink mirrors"
    if installer == "pacman":
        if enabled:
            return "pacman uses https://mirrors.aliyun.com/archlinux"
        return "pacman uses Arch's default mirrorlist"
    return f"{installer} uses the distribution default sources"


def _runtime_source(raw: str | None) -> str:
    """Describe the Node.js and npm sources selected by DSH_ADW_CN_MIRROR."""
    if raw == "1":
        node = f"Node.js from {NODE_MIRROR_URL} (npmmirror)"
    else:
        node = f"Node.js from {NODE_OFFICIAL_URL} (nodejs.org)"
    return (
        f"{node}; npm package @deepseek-ai/dsh always from {NPM_REGISTRY_URL} "
        "(not affected by DSH_ADW_CN_MIRROR)"
    )


def _mirror_hint(raw: str | None, show_hint: bool) -> None:
    """Print the DSH_ADW_CN_MIRROR hint once per announced flow."""
    if show_hint and raw != "1":
        print(
            "app::run: hint: set DSH_ADW_CN_MIRROR=1 to use mainland China mirrors "
            "for OS packages and the Node.js runtime download (npm packages stay "
            f"on {NPM_REGISTRY_URL})",
            file=sys.stderr,
            flush=True,
        )


def _announce_sources(
    step: str,
    installer: str,
    image: str | None = None,
    *,
    show_hint: bool = True,
) -> None:
    """Print the image, package source, and mirror state for a build step."""
    raw, state = _cn_mirror_state()
    if image is not None:
        print(f"app::run: {step}: image {image}", flush=True)
    print(f"app::run: {step}: DSH_ADW_CN_MIRROR {state}", flush=True)
    print(f"app::run: {step}: {_package_source(installer, image)}", flush=True)
    print(f"app::run: {step}: {_runtime_source(raw)}", flush=True)
    _mirror_hint(raw, show_hint)


def _announce_runtime_sources(*, show_hint: bool = True) -> None:
    """Print the runtime download sources and mirror state before zig builds it."""
    raw, state = _cn_mirror_state()
    print(f"app::run: runtime: DSH_ADW_CN_MIRROR {state}", flush=True)
    print(
        f"app::run: runtime: zig build e2e-runtime downloads {_runtime_source(raw)}",
        flush=True,
    )
    _mirror_hint(raw, show_hint)


def _run_with_heartbeat(
    cmd: Sequence[str | Path],
    *,
    cwd: Path | None = None,
    env: Mapping[str, str] | None = None,
    interval: float = HEARTBEAT_INTERVAL,
) -> int:
    """Run cmd with inherited stdio, printing a heartbeat while it stays busy."""
    argv = [str(part) for part in cmd]
    # Match cli.run_cmd: overlay env onto the current environment.
    merged_env = {**os.environ, **env} if env is not None else None
    try:
        proc = subprocess.Popen(argv, cwd=cwd, env=merged_env)
    except FileNotFoundError:
        print(f"missing required executable: {argv[0]}", file=sys.stderr)
        return 127
    started = time.monotonic()
    try:
        while True:
            try:
                return proc.wait(timeout=interval)
            except subprocess.TimeoutExpired:
                elapsed = int(time.monotonic() - started)
                print(
                    f"app::run: {argv[0]} still running ({elapsed}s): {' '.join(argv)}",
                    file=sys.stderr,
                    flush=True,
                )
    except BaseException:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
        raise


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


def _ensure_package(
    root: Path,
    pkg_format: str,
    *,
    show_hint: bool = True,
) -> Path:
    """Build `dist/<pkg_format>/` if no package archive is present yet."""
    packages = root / "dist" / pkg_format
    pattern = "*.deb" if pkg_format == "deb" else "*.rpm"
    if not any(packages.glob(pattern)):
        raw, state = _cn_mirror_state()
        print(
            f"app::run: no {pkg_format} package in dist; running "
            f"`just package::build {pkg_format}` (DSH_ADW_CN_MIRROR {state})",
            flush=True,
        )
        _mirror_hint(raw, show_hint)
        rc = _run_with_heartbeat(["just", "package::build", pkg_format], cwd=root)
        if rc != 0:
            raise SystemExit(rc)
    return packages


def _ensure_runtime_cache(root: Path, *, show_hint: bool = True) -> Path:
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
        _announce_runtime_sources(show_hint=show_hint)
        print(f"preparing the dsh runtime in {runtime}")
        data_home = str(runtime.parent.parent)
        rc = _run_with_heartbeat(
            ["zig", "build", "e2e-runtime"],
            cwd=root,
            env={"XDG_DATA_HOME": data_home},
        )
        if rc != 0:
            raise SystemExit(rc)
    return runtime


def _run_host() -> int:
    """Build the native binary and run it on the host."""
    rc = run_cmd(["zig", "build"]).returncode
    if rc != 0:
        return rc
    return run_cmd(["zig-out/bin/dsh-adw"]).returncode


def _manifest_runtime_version(manifest_text: str) -> str:
    """Read the runtime version the Flatpak manifest builds against."""
    match = re.search(r'^runtime-version:\s*"?([^"\s]+)"?', manifest_text, re.MULTILINE)
    if match is None:
        raise SystemExit("manifest runtime-version missing")
    return match.group(1)


def _ensure_zig_dependency_tarballs(root: Path, package_dir: Path) -> None:
    """Copy host Zig dependency tarballs into the Flatpak global cache when missing."""
    package_dir.mkdir(parents=True, exist_ok=True)
    zon = (root / "build.zig.zon").read_text()
    deps = re.findall(r'\.url\s*=\s*"([^"]+)"\s*,\s*\.hash\s*=\s*"([^"]+)"', zon)
    cache_home = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    host_caches = (cache_home / "zig" / "p", Path.home() / ".cache" / "zig" / "p")
    for _url, digest in deps:
        if not digest or "/" in digest or "\\" in digest:
            continue
        target = package_dir / f"{digest}.tar.gz"
        if target.exists():
            continue
        for host_cache in host_caches:
            source = host_cache / target.name
            if source.is_file():
                shutil.copy2(source, target)
                break


def _flatpak_fast_path_ready(manifest_text: str) -> bool:
    """Return whether the installed app and SDK extensions can host the fast path."""
    if run_cmd(["flatpak", "info", "--user", APP_ID], capture=True).returncode != 0:
        return False
    runtime = run_cmd(
        ["flatpak", "info", "--user", "--show-runtime", APP_ID], capture=True
    )
    if runtime.returncode != 0:
        return False
    installed_version = runtime.stdout.strip().split("/")[-1]
    if installed_version != _manifest_runtime_version(manifest_text):
        return False
    # Borrow the builder app's SDK extensions while overriding its runtime with
    # the GNOME SDK, so blueprint-compiler and the extensions share one sandbox.
    probe = "test -x /usr/lib/sdk/ziglang/zig && test -x /usr/lib/sdk/node26/bin/node"
    result = run_cmd(
        [
            "flatpak",
            "run",
            "--runtime=org.gnome.Sdk",
            f"--runtime-version={_manifest_runtime_version(manifest_text)}",
            "--command=sh",
            "org.flatpak.Builder",
            "-c",
            probe,
        ],
        capture=True,
    )
    return result.returncode == 0


def _flatpak_instance_pids() -> set[int]:
    """Return the PIDs of running instances that flatpak reports for the app id."""
    running = run_cmd(["flatpak", "ps", "--columns=pid,app"], capture=True)
    if running.returncode != 0:
        return set()
    pids: set[int] = set()
    for line in running.stdout.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[-1] == APP_ID and fields[0].isdigit():
            pids.add(int(fields[0]))
    return pids


def _bus_owner_pid() -> int | None:
    """Return the host PID owning the app's session-bus name, if any."""
    result = run_cmd(
        [
            "gdbus",
            "call",
            "--session",
            "--dest",
            "org.freedesktop.DBus",
            "--object-path",
            "/org/freedesktop/DBus",
            "--method",
            "org.freedesktop.DBus.GetConnectionUnixProcessID",
            APP_ID,
        ],
        capture=True,
    )
    if result.returncode != 0:
        return None
    match = re.search(r"\b(\d+)\b", result.stdout)
    if match is None:
        return None
    return int(match.group(1))


def _stop_running_flatpak() -> None:
    """Stop a running instance; a second GApplication hands its CLI to the old one."""
    flatpak_pids = _flatpak_instance_pids()
    if flatpak_pids:
        run_cmd(["flatpak", "kill", APP_ID])
    owner_pid = _bus_owner_pid()
    if owner_pid is None or owner_pid in flatpak_pids:
        return
    try:
        cmdline = Path(f"/proc/{owner_pid}/cmdline").read_bytes()
    except OSError:
        return
    if b"dsh-adw" not in cmdline:
        return
    try:
        os.kill(owner_pid, signal.SIGTERM)
    except OSError:
        return
    for _ in range(20):
        if not Path(f"/proc/{owner_pid}").exists():
            return
        time.sleep(0.1)
    print(
        f"app::run: warning: process {owner_pid} still holds {APP_ID} after SIGTERM",
        file=sys.stderr,
    )


def _build_flatpak_fast(
    root: Path, manifest_text: str, cache_base: Path, zig_global: Path
) -> int:
    """Compile the app inside the GNOME SDK sandbox into a per-worktree prefix."""
    dev_dir = root / ".zig-cache" / "flatpak-dev"
    install_prefix = dev_dir / "install"
    local_cache = dev_dir / "cache"
    dev_dir.mkdir(parents=True, exist_ok=True)
    _ensure_zig_dependency_tarballs(root, zig_global / "p")
    script = (
        "export PATH=/usr/lib/sdk/ziglang:/usr/lib/sdk/node26/bin:$PATH\n"
        f"export ZIG_GLOBAL_CACHE_DIR={shlex.quote(str(zig_global))}\n"
        f"cd {shlex.quote(str(root))}\n"
        "zig build -Dflatpak=true -Dcpu=baseline -Doptimize=ReleaseSafe "
        f"--prefix {shlex.quote(str(install_prefix))} "
        f"--cache-dir {shlex.quote(str(local_cache))}"
    )
    return run_cmd(
        [
            "flatpak",
            "run",
            "--runtime=org.gnome.Sdk",
            f"--runtime-version={_manifest_runtime_version(manifest_text)}",
            f"--filesystem={root}",
            f"--filesystem={cache_base}",
            "--command=sh",
            "org.flatpak.Builder",
            "-c",
            script,
        ]
    ).returncode


def _build_flatpak_full(
    root: Path, manifest_text: str, cache_base: Path, offline: bool
) -> int:
    """Run the full flatpak-builder install with persistent Zig caches mounted."""
    flatpak_dir = root / "flatpak"
    zig_global = cache_base / "zig-flatpak" / "global"
    zig_local = cache_base / "zig-flatpak" / "local"
    zig_global.mkdir(parents=True, exist_ok=True)
    zig_local.mkdir(parents=True, exist_ok=True)
    # Keep the temporary manifest next to the original so relative `path:`
    # sources resolve the same way, on its own cache branch so concurrent
    # worktrees do not evict each other's non-dir module cache entries.
    manifest_tmp = flatpak_dir / ".dsh-adw-run.manifest.yml"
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
        shutil.rmtree(flatpak_dir / "build-dir", ignore_errors=True)
    return rc


def _run_flatpak(root: Path, offline: bool = False) -> int:
    """Build and launch the Flatpak application, using the installed sandbox when ready."""
    flatpak_dir = root / "flatpak"
    manifest_text = (flatpak_dir / "io.github.leavers.dsh-adw.yml").read_text()
    # Persistent Zig caches mounted into the module sandbox, because the
    # default module build dir (`build/dsh-adw-N`) changes on every build and
    # loses both local and global Zig caches. Keep them under XDG_CACHE_HOME.
    cache_base = (
        Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "dsh-adw"
    )

    if offline or not _flatpak_fast_path_ready(manifest_text):
        rc = _build_flatpak_full(root, manifest_text, cache_base, offline)
        if rc != 0:
            return rc
        _stop_running_flatpak()
        return run_cmd(["flatpak", "run", APP_ID]).returncode

    zig_global = cache_base / "zig-flatpak" / "global"
    rc = _build_flatpak_fast(root, manifest_text, cache_base, zig_global)
    if rc != 0:
        return rc
    install_prefix = root / ".zig-cache" / "flatpak-dev" / "install"
    _stop_running_flatpak()
    return run_cmd(
        [
            "flatpak",
            "run",
            "--user",
            f"--filesystem={install_prefix}:ro",
            f"--command={install_prefix / 'bin' / 'dsh-adw'}",
            APP_ID,
        ]
    ).returncode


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
    _announce_sources("container run", chosen_install, chosen_image)
    packages = _ensure_package(root, pkg_format, show_hint=False)
    runtime = _ensure_runtime_cache(root, show_hint=False)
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
                "just app::run --target ubuntu",
                "just app::run --target fedora --image registry.fedoraproject.org/fedora:45",
                "DSH_ADW_CN_MIRROR=1 just app::run --target ubuntu",
            ),
            epilog_note=(
                "Flatpak builds incrementally inside an SDK sandbox and launches the fresh binary\n"
                "in the installed app's sandbox; the first run, missing prerequisites, or --offline\n"
                "runs the full flatpak-builder install. Container runs draw on your Wayland\n"
                "compositor via software rendering while keeping dconf, HOME, and the session bus\n"
                "isolated inside the container (no host tray or CJK fonts)."
            ),
        )
    )
    parser.add_argument(
        "--target",
        choices=("host", "flatpak", "ubuntu", "fedora"),
        default="host",
        help=(
            "Execution target: host (default), flatpak, ubuntu, or fedora. "
            "flatpak builds incrementally in the SDK sandbox when ready, "
            "else runs the full flatpak-builder install."
        ),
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
        help=(
            "With --target flatpak, force the full flatpak-builder install with "
            "--disable-download instead of the incremental sandbox build."
        ),
    )
    args = parser.parse_args(argv)

    target = (
        "container"
        if args.target == "host" and (args.image or args.install)
        else args.target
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
    "demo": lambda argv: demo.handler(
        argv,
        announce_runtime_sources=_announce_runtime_sources,
        run_with_heartbeat=_run_with_heartbeat,
    ),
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
