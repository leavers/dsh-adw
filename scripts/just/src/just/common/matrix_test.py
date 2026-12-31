"""Runtime end-to-end test execution helpers for the compatibility matrix."""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import selectors
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.request
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

SCHEMA = 1
ROOT = Path(__file__).resolve().parents[5]
NODE_VERSION = "26.13.1"
NODE_DIST = f"node-v{NODE_VERSION}"
PACKAGE = "@deepseek-ai/dsh"
GITHUB_REPO = "leavers/dsh-adw"


def run_checked(cmd: list[str], cwd: str | None = None) -> subprocess.CompletedProcess:
    """Run a command and raise on a non-zero exit status."""
    return subprocess.run(cmd, check=True, capture_output=True, text=True, cwd=cwd)


@dataclass(frozen=True)
class TestJob:
    """Inputs for one end-to-end compatibility test run."""

    args: argparse.Namespace
    workdir: Path
    prefix: Path
    node_dir: str


SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$"
)


def semver_key(version: str) -> tuple:
    """Sort key compatible with semantic versioning prerelease precedence."""
    m = SEMVER_RE.match(version)
    if not m:
        raise ValueError(f"Invalid semver: {version}")
    major, minor, patch, pre = (
        int(m.group(1)),
        int(m.group(2)),
        int(m.group(3)),
        m.group(4),
    )
    if pre is None:
        return (major, minor, patch, 1, ())
    parts = tuple((0, int(p)) if p.isdigit() else (1, p) for p in pre.split("."))
    return (major, minor, patch, 0, parts)


def utc_now() -> str:
    """Current UTC timestamp in ISO-8601 second precision."""
    from datetime import datetime, timezone

    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


DSH_VERSION_RE = re.compile(r'^const dsh_version = "([^"]+)";', re.MULTILINE)


def builtin_pin() -> tuple[str, str]:
    """Read the built-in dsh version and SRI integrity from builtin_dsh.zig."""
    text = (ROOT / "src" / "connect" / "builtin_dsh.zig").read_text(encoding="utf-8")
    mv = DSH_VERSION_RE.search(text)
    mi = re.search(r'^const dsh_integrity = "([^"]+)";', text, re.MULTILINE)
    if not mv or not mi:
        raise RuntimeError("builtin_dsh.zig missing pinned version/integrity")
    return mv.group(1), mi.group(1)


def write_atomic(path: Path | str, data: bytes) -> None:
    """Write bytes atomically by replacing a temporary sibling file."""
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=str(target.parent), prefix=".tmp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(tmp, target)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def check_sha256(path: Path, expected: str) -> None:
    """Verify a file's sha256 digest against an expected hex string."""
    subprocess.run(
        ["sha256sum", "-c", "-"],
        input=f"{expected}  {path}\n",
        text=True,
        check=True,
        capture_output=True,
    )


def ensure_node() -> str:
    """Return a verified local Node v26.13.1 installation directory (downloads if missing)."""
    arch = "arm64" if platform.machine() in ("aarch64", "arm64") else "x64"
    cache_base = (
        Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        / "dsh-adw"
        / "tools"
    )
    node_dir = cache_base / f"{NODE_DIST}-linux-{arch}"
    if (node_dir / "bin" / "node").exists():
        return str(node_dir)
    cache_base.mkdir(parents=True, exist_ok=True)
    base_url = f"https://nodejs.org/dist/v{NODE_VERSION}"
    archive_name = f"{NODE_DIST}-linux-{arch}.tar.xz"
    with tempfile.TemporaryDirectory(dir=str(cache_base)) as tmpdir:
        archive = Path(tmpdir) / archive_name
        urllib.request.urlretrieve(f"{base_url}/{archive_name}", archive)
        sums_text = (
            urllib.request.urlopen(f"{base_url}/SHASUMS256.txt", timeout=60)
            .read()
            .decode("utf-8")
        )
        expected = next(
            (
                ln.split()[0]
                for ln in sums_text.splitlines()
                if ln.split()[1:] == [archive_name]
            ),
            None,
        )
        if not expected:
            raise RuntimeError("Node archive missing from SHASUMS256.txt")
        check_sha256(archive, expected)
        run_checked(["tar", "-xJf", str(archive), "-C", tmpdir])
        if node_dir.exists():
            shutil.rmtree(node_dir)
        shutil.move(str(Path(tmpdir) / f"{NODE_DIST}-linux-{arch}"), str(node_dir))
    return str(node_dir)


def install_release_prefix(ref: str, workdir: Path) -> Path:
    """Download a tagged GitHub Release tarball, verify sha256, and install into a temp prefix."""
    arch = "arm64" if platform.machine() in ("aarch64", "arm64") else "x86_64"
    asset = f"dsh-adw-linux-{arch}.tar.gz"
    dl = workdir / "dl"
    dl.mkdir(parents=True, exist_ok=True)
    run_checked(
        [
            "gh",
            "release",
            "download",
            ref,
            "--repo",
            GITHUB_REPO,
            "--pattern",
            asset,
            "--pattern",
            f"{asset}.sha256",
            "--dir",
            str(dl),
        ]
    )
    archive = dl / asset
    expected = (dl / f"{asset}.sha256").read_text(encoding="utf-8").split()[0]
    subprocess.run(
        ["sha256sum", "-c", "-"],
        input=f"{expected}  {asset}\n",
        text=True,
        check=True,
        capture_output=True,
        cwd=str(dl),
    )
    unpack = workdir / "unpacked"
    unpack.mkdir(exist_ok=True)
    with tarfile.open(archive, "r:gz") as tar:
        tar.extractall(unpack, filter="data")
    entries = list(unpack.iterdir())
    root_dir = entries[0] if len(entries) == 1 and entries[0].is_dir() else unpack
    prefix = workdir / "prefix"
    (prefix / "opt").mkdir(parents=True, exist_ok=True)
    (prefix / "bin").mkdir(parents=True, exist_ok=True)
    app_dir = prefix / "opt" / "dsh-adw"
    if app_dir.exists():
        shutil.rmtree(app_dir)
    shutil.move(str(root_dir), str(app_dir))
    bin_link = prefix / "bin" / "dsh-adw"
    if bin_link.exists() or bin_link.is_symlink():
        bin_link.unlink()
    os.symlink("../opt/dsh-adw/bin/dsh-adw", bin_link)
    if (app_dir / "share").exists():
        shutil.copytree(app_dir / "share", prefix / "share", dirs_exist_ok=True)
        schemas = prefix / "share" / "glib-2.0" / "schemas"
        if schemas.exists():
            run_checked(["glib-compile-schemas", str(schemas)])
    return prefix


def prepare_client_prefix(args: argparse.Namespace, workdir: Path) -> Path:
    """Resolve or build the client binary installation tree to test."""
    ref = args.ref or args.tag_ref or args.client
    if ref != "HEAD":
        return install_release_prefix(ref, workdir)
    if args.client_prefix and (Path(args.client_prefix) / "bin" / "dsh-adw").exists():
        return Path(args.client_prefix).resolve()
    prefix = workdir / "prefix"
    run_checked(
        [
            "zig",
            "build",
            "install",
            "-Doptimize=ReleaseSafe",
            "-Dcpu=baseline",
            "--prefix",
            str(prefix.resolve()),
        ],
        cwd=str(ROOT),
    )
    return prefix.resolve()


def npm_install_candidate(
    dsh: str, workdir: Path, node_dir: str
) -> tuple[Path | None, str | None]:
    """Install candidate dsh with fixed Node and --engine-strict into an isolated prefix."""
    node_bin = Path(node_dir).resolve() / "bin"
    candidate_dir = workdir / "candidate"
    home = workdir / "home"
    home.mkdir(parents=True, exist_ok=True)
    env = {
        **os.environ,
        "PATH": f"{node_bin}:{os.environ.get('PATH', '')}",
        "HOME": str(home),
    }
    result = subprocess.run(
        [
            str(node_bin / "npm"),
            "install",
            f"--prefix={candidate_dir}",
            "--ignore-scripts",
            "--engine-strict",
            "--no-audit",
            "--no-fund",
            "--save-exact",
            f"{PACKAGE}@{dsh}",
        ],
        env=env,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        combined = (result.stderr + result.stdout).lower()
        reason = (
            "engines.node"
            if any(k in combined for k in ("ebadengine", "notsup", "engine"))
            else "npm install failed"
        )
        return None, reason
    pkg_json = candidate_dir / "node_modules" / "@deepseek-ai" / "dsh" / "package.json"
    if json.loads(pkg_json.read_text(encoding="utf-8"))["version"] != dsh:
        return None, "installed package version mismatch"
    return candidate_dir, None


def free_port() -> int:
    """Allocate an available localhost TCP port."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _read_url_chunk(
    selector: selectors.BaseSelector,
    pattern: re.Pattern[str],
    buffer: str,
) -> tuple[str, str | None]:
    """Read one ready pipe chunk and return updated buffer plus matched URL."""
    for key, _ in selector.select(timeout=0.5):
        raw = os.read(key.fd, 65536)
        if raw:
            buffer += raw.decode("utf-8", errors="replace")
    match = pattern.search(buffer)
    return buffer, match.group(0) if match else None


def start_candidate_web(
    candidate_dir: Path, node_dir: str, workdir: Path
) -> tuple[subprocess.Popen, str]:
    """Start external dsh web and return its token URL after reading output."""
    port = free_port()
    node_bin = Path(node_dir).resolve() / "bin"
    bin_js = candidate_dir / "node_modules" / "@deepseek-ai" / "dsh" / "lib" / "bin.js"
    env = {
        **os.environ,
        "PATH": f"{node_bin}:{os.environ.get('PATH', '')}",
        "HOME": str(workdir / "home"),
        "DSH_HOME": str(workdir / "dsh-home"),
    }
    proc = subprocess.Popen(
        [str(node_bin / "node"), str(bin_js), "web", "--no-open", "--port", str(port)],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=False,
        start_new_session=True,
    )
    deadline = time.time() + 60
    url_pattern = re.compile(
        rf"http://(?:127\.0\.0\.1|localhost):{port}/?\?token=[^\s]+"
    )
    buffer = ""
    selector = selectors.DefaultSelector()
    assert proc.stdout is not None
    selector.register(proc.stdout, selectors.EVENT_READ)
    try:
        while time.time() < deadline and proc.poll() is None:
            buffer, found = _read_url_chunk(selector, url_pattern, buffer)
            if found:
                return proc, found
    finally:
        selector.close()
    stop_process_group(proc)
    raise RuntimeError("dsh web did not start")


def stop_process_group(proc: subprocess.Popen) -> None:
    """Terminate a background dsh process group cleanly."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def pick_compositor() -> str:
    """Pick a compositor binary installed on the runner/host."""
    for name in ("weston", "gnome-shell", "mutter"):
        if shutil.which(name):
            return name
    raise RuntimeError("no supported Wayland compositor (weston/gnome-shell/mutter)")


def _workdir_web_pids(root: str) -> list[int]:
    """Find live processes running a `bin.js web` command inside `root`."""
    pids: list[int] = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit() or int(entry) == os.getpid():
            continue
        try:
            raw = Path(f"/proc/{entry}/cmdline").read_bytes()
        except OSError:
            continue
        args = [a.decode("utf-8", errors="ignore") for a in raw.split(b"\0") if a]
        bins = [a for a in args if "bin.js" in a]
        if "web" in args and any(
            root in a or root in str(Path(a).resolve()) for a in bins
        ):
            pids.append(int(entry))
    return pids


def _signal_pids(pids: list[int], sig: signal.Signals) -> None:
    """Send `sig` to every pid that still exists."""
    for pid in pids:
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass


def cleanup_workdir_web_processes(workdir: Path) -> None:
    """Reap detached `dsh web` processes started from this job's workdir."""
    root = str(workdir.resolve())
    victims = _workdir_web_pids(root)
    _signal_pids(victims, signal.SIGTERM)
    deadline = time.monotonic() + 4.0
    while victims and time.monotonic() < deadline:
        victims = [p for p in victims if Path(f"/proc/{p}").exists()]
        if victims:
            time.sleep(0.1)
    _signal_pids(victims, signal.SIGKILL)


def run_matrix_pytest(
    test_name: str, env_extra: dict[str, str], workdir: Path, prefix: Path
) -> tuple[str, str]:
    """Run the matrix pytest case in a private session bus and return (pass/fail, reason)."""
    try:
        return _run_matrix_pytest_inner(test_name, env_extra, workdir, prefix)
    finally:
        cleanup_workdir_web_processes(workdir)


def _run_matrix_pytest_inner(
    test_name: str, env_extra: dict[str, str], workdir: Path, prefix: Path
) -> tuple[str, str]:
    """Invoke pytest through session.py, inspect junit XML, and return the outcome."""
    junit = workdir / f"junit-{test_name}.xml"
    state = workdir / "e2e-state"
    logs = workdir / "e2e-logs"
    state.mkdir(parents=True, exist_ok=True)
    logs.mkdir(parents=True, exist_ok=True)
    env = {
        **os.environ,
        "DSH_ADW_TARGET": "prefix",
        "E2E_PREFIX": str(prefix),
        "E2E_STATE": str(state),
        "E2E_LOGS": str(logs),
        **env_extra,
    }
    proc = subprocess.run(
        [
            "uv",
            "run",
            "--locked",
            "python",
            "tests/common/session.py",
            "test",
            "tests/ci/matrix/test_matrix_compat.py",
            "-m",
            "suite_matrix",
            "--enforce-duration",
            "-k",
            test_name,
            "--compositor",
            pick_compositor(),
            "--sandbox",
            "direct",
            "-n",
            "1",
            "--tb=short",
            "--junitxml",
            str(junit),
        ],
        env=env,
        cwd=str(ROOT),
        timeout=900,
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0 or not junit.exists():
        print(proc.stdout[-8000:], file=sys.stderr)
        print(proc.stderr[-8000:], file=sys.stderr)
    for tree in sorted(logs.rglob("*.tree"))[:4]:
        print(f"=== {tree.name} ===\n{tree.read_text()[:6000]}", file=sys.stderr)
    if not junit.exists():
        raise RuntimeError("pytest produced no junit XML (infrastructure error)")
    root = ET.parse(junit).getroot()
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    tests = sum(int(s.attrib.get("tests", "0")) for s in suites)
    errors = sum(int(s.attrib.get("errors", "0")) for s in suites)
    failures = sum(int(s.attrib.get("failures", "0")) for s in suites)
    skipped = sum(int(s.attrib.get("skipped", "0")) for s in suites)
    if tests < 1 or errors > 0 or skipped >= tests:
        raise RuntimeError(
            f"pytest infrastructure/selection failure: tests={tests} errors={errors} skipped={skipped}"
        )
    if failures > 0:
        first = next(root.iter("failure"), None)
        return "fail", (
            (first.attrib.get("message") or first.text or "")[:400]
            if first is not None
            else "test assertion failed"
        )
    return "pass", ""


def write_result(path: str, result: dict) -> None:
    """Atomically write a per-pair result JSON document with tested_at timestamp."""
    write_atomic(
        path,
        (json.dumps({**result, "tested_at": utc_now()}, indent=2) + "\n").encode(
            "utf-8"
        ),
    )


def run_builtin_mode(job: TestJob) -> tuple[bool, str]:
    """Run release-gate builtin pin test against an external E2E_RUNTIME directory."""
    pin, _ = builtin_pin()
    if job.args.dsh != pin:
        raise RuntimeError(f"builtin mode tests pin {pin}, got {job.args.dsh}")
    runtime = job.workdir / "runtime"
    dsh_prefix = runtime / "dsh"
    dsh_prefix.mkdir(parents=True, exist_ok=True)
    npm_result = subprocess.run(
        [
            str(Path(job.node_dir).resolve() / "bin" / "npm"),
            "install",
            f"--prefix={dsh_prefix}",
            "--ignore-scripts",
            "--engine-strict",
            "--no-audit",
            "--no-fund",
            "--save-exact",
            f"{PACKAGE}@{pin}",
        ],
        env={
            **os.environ,
            "PATH": f"{Path(job.node_dir).resolve() / 'bin'}:{os.environ.get('PATH', '')}",
            "HOME": str(job.workdir / "home"),
        },
        capture_output=True,
        text=True,
    )
    if npm_result.returncode != 0:
        return False, "npm install failed"
    if not (runtime / "node").exists():
        os.symlink(Path(job.node_dir).resolve(), runtime / "node")
    (runtime / ".complete").write_bytes(pin.encode("utf-8"))
    env_extra = {
        "E2E_PREFIX": str(job.prefix),
        "E2E_RUNTIME": str(runtime),
        "DSH_MATRIX_EXPECT_VERSION": pin,
    }
    outcome, detail = run_matrix_pytest(
        "test_matrix_release_pin_builtin", env_extra, job.workdir, job.prefix
    )
    return outcome == "pass", detail


def run_manual_mode(job: TestJob, candidate_dir: Path) -> tuple[bool, str]:
    """Start candidate dsh web and run the manual URL pytest check, cleaning up afterwards."""
    proc = None
    try:
        proc, url = start_candidate_web(candidate_dir, job.node_dir, job.workdir)
    except RuntimeError as exc:
        return False, str(exc)
    try:
        env_extra = {
            "E2E_PREFIX": str(job.prefix),
            "DSH_MATRIX_CANDIDATE_URL": url,
            "DSH_MATRIX_EXPECT_VERSION": job.args.dsh,
        }
        outcome, detail = run_matrix_pytest(
            "test_matrix_candidate_manual_url", env_extra, job.workdir, job.prefix
        )
    finally:
        stop_process_group(proc)
    return outcome == "pass", detail


def run_test_command(args: argparse.Namespace) -> int:
    """Run one (client, dsh) pair end-to-end and write a result JSON."""
    semver_key(args.dsh)
    workdir = Path(
        tempfile.mkdtemp(
            prefix=f"matrix-{args.client}-{args.dsh}-",
            dir=os.environ.get("TMPDIR") or None,
        )
    )
    try:
        job = TestJob(
            args, workdir, prepare_client_prefix(args, workdir), ensure_node()
        )
        pair = {"client": args.client, "dsh": args.dsh}
        if args.mode == "builtin":
            ok, reason = run_builtin_mode(job)
            write_result(args.result_json, {**pair, "ok": ok, "reason": reason})
            return 0
        candidate_dir, reason = npm_install_candidate(args.dsh, workdir, job.node_dir)
        if reason or candidate_dir is None:
            write_result(
                args.result_json,
                {**pair, "ok": False, "reason": reason or "npm install failed"},
            )
            return 0
        ok, detail = run_manual_mode(job, candidate_dir)
        write_result(args.result_json, {**pair, "ok": ok, "reason": detail})
        return 0
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
