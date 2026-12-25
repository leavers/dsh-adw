"""Check Flatpak run arguments against a fake flatpak, zig, and gdbus on PATH."""

import os
import shutil
import signal
import subprocess
import tempfile
import threading
import unittest
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
APP_ID = "io.github.leavers.dsh-adw"
READY = {
    "FAKE_INFO_RC": "0",
    "FAKE_SANDBOX_RC": "0",
    "FAKE_PS_OUTPUT": "",
    "FAKE_SHOW_RUNTIME": "org.gnome.Platform/x86_64/51",
}

FAKE_FLATPAK = """#!/bin/sh
{
  printf '=== flatpak'
  for a in "$@"; do printf ' %s' "$a"; done
  printf '\\n'
} >> "$CALLS_LOG"
case "${1:-}" in
  info)
    case " $* " in
      *" --show-runtime "*)
        printf '%s\\n' "${FAKE_SHOW_RUNTIME:-org.gnome.Platform/x86_64/51}"
        ;;
    esac
    exit "${FAKE_INFO_RC:-0}"
    ;;
  ps)
    [ -z "${FAKE_PS_OUTPUT:-}" ] || printf '%s\\n' "$FAKE_PS_OUTPUT"
    exit 0
    ;;
  kill)
    printf 'kill %s\\n' "$*" >> "$CALLS_LOG"
    exit 0
    ;;
esac
for a in "$@"; do
  case "$a" in
    *"test -x /usr/lib/sdk/ziglang/zig"*)
      exit "${FAKE_SANDBOX_RC:-0}"
      ;;
    *"zig build"*)
      sh -c "$a"
      exit $?
      ;;
    *"flatpak-builder"*)
      mkdir -p "$REPO_ROOT/flatpak/build-dir"
      for last in "$@"; do :; done
      mf=${last##* }
      cat "$REPO_ROOT/flatpak/$mf" >> "$CALLS_LOG" 2>/dev/null || true
      exit "${FAKE_BUILDER_RC:-0}"
      ;;
  esac
done
exit 0
"""

FAKE_ZIG = """#!/bin/sh
{
  printf 'zig'
  for a in "$@"; do printf ' %s' "$a"; done
  printf '\\n'
} >> "$CALLS_LOG"
exit "${FAKE_ZIG_RC:-0}"
"""

FAKE_GDBUS = """#!/bin/sh
{
  printf 'gdbus'
  for a in "$@"; do printf ' %s' "$a"; done
  printf '\\n'
} >> "$CALLS_LOG"
if [ -n "${FAKE_BUS_PID:-}" ]; then
  printf '(uint32 %s,)\\n' "$FAKE_BUS_PID"
  exit 0
fi
exit 1
"""


def _prepare(base: Path, overrides: dict[str, str]) -> tuple[dict[str, str], Path]:
    """Create an isolated repo, fake HOME, and PATH tools for one recipe run."""
    home = base / "home"
    fake_bin = base / "bin"
    repo = base / "repo"
    (home / ".local/share/flatpak").mkdir(parents=True, exist_ok=True)
    fake_bin.mkdir(parents=True, exist_ok=True)
    (repo / "flatpak").mkdir(parents=True, exist_ok=True)
    shutil.copy2(
        ROOT / "flatpak" / "io.github.leavers.dsh-adw.yml",
        repo / "flatpak" / "io.github.leavers.dsh-adw.yml",
    )
    shutil.copy2(ROOT / "build.zig.zon", repo / "build.zig.zon")
    sentinel = repo / "flatpak" / "build-dir"
    sentinel.mkdir()
    (sentinel / "sentinel").write_text("")
    calls_log = base / "calls"
    calls_log.write_text("")
    for name, body in (
        ("flatpak", FAKE_FLATPAK),
        ("zig", FAKE_ZIG),
        ("gdbus", FAKE_GDBUS),
    ):
        tool = fake_bin / name
        tool.write_text(body)
        tool.chmod(0o755)
    env = {
        **os.environ,
        "HOME": str(home),
        "PATH": f"{fake_bin}:{os.environ['PATH']}",
        "XDG_CACHE_HOME": str(base / "cache"),
        "CALLS_LOG": str(calls_log),
        "REPO_ROOT": str(repo),
        **overrides,
    }
    return env, calls_log


def _workspace_snapshot() -> tuple[str, bool, int | None, bool]:
    """Capture real-workspace state that the recipe tests must never change."""
    status = subprocess.run(
        ["git", "status", "--short"],
        cwd=ROOT,
        text=True,
        capture_output=True,
        check=True,
    ).stdout
    dev_dir = ROOT / ".zig-cache" / "flatpak-dev"
    return (
        status,
        (ROOT / "flatpak" / "build-dir").exists(),
        dev_dir.stat().st_mtime_ns if dev_dir.exists() else None,
        (ROOT / "flatpak" / ".dsh-adw-run.manifest.yml").exists(),
    )


def _spawn_sleeper(base: Path, name: str) -> subprocess.Popen[bytes]:
    """Start a process whose cmdline contains `name` and reap it asynchronously."""
    script = base / name
    script.write_text("#!/bin/sh\nwhile :; do sleep 1; done\n")
    script.chmod(0o755)
    proc = subprocess.Popen(
        [str(script)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    threading.Thread(target=proc.wait, daemon=True).start()
    return proc


def _kill_sleeper(proc: subprocess.Popen[bytes]) -> None:
    """Ensure a test sleeper process is gone."""
    if proc.poll() is None:
        proc.kill()
    proc.wait()


@contextmanager
def _sleeper(base: Path, name: str) -> Iterator[subprocess.Popen[bytes]]:
    """Yield a sleeper process and always clean it up."""
    proc = _spawn_sleeper(base, name)
    try:
        yield proc
    finally:
        _kill_sleeper(proc)


class FlatpakRunRecipe(unittest.TestCase):
    def _invoke(self, env: dict[str, str], *args: str) -> subprocess.CompletedProcess:
        """Run `just app::run` in the temp repo and assert the real workspace is untouched."""
        before = _workspace_snapshot()
        result = subprocess.run(
            [
                "uv",
                "run",
                "--locked",
                "--project",
                str(ROOT / "scripts/just"),
                "-m",
                "just",
                "app",
                "run",
                *args,
            ],
            cwd=env["REPO_ROOT"],
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
        )
        self.assertEqual(_workspace_snapshot(), before)
        return result

    def _run_ready(self, base: Path, *args: str, **overrides: str) -> str:
        """Run the recipe expecting success and return the recorded calls."""
        env, calls_log = _prepare(base, {**READY, **overrides})
        result = self._invoke(env, *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return calls_log.read_text()

    def _run_with_bus_owner(
        self, base: Path, sleeper: subprocess.Popen[bytes], **overrides: str
    ) -> str:
        """Run the fast-path recipe with `sleeper` owning the app's bus name."""
        return self._run_ready(
            base,
            "--target",
            "flatpak",
            FAKE_BUS_PID=str(sleeper.pid),
            **overrides,
        )

    def test_fast_path_skips_builder_and_kills_running_instance(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            text = self._run_ready(
                base,
                "--target",
                "flatpak",
                FAKE_PS_OUTPUT=f"1234 {APP_ID}",
            )
            repo = base / "repo"
            install = repo / ".zig-cache" / "flatpak-dev" / "install"
            local_cache = repo / ".zig-cache" / "flatpak-dev" / "cache"
            cache_base = base / "cache" / "dsh-adw"
            self.assertNotIn("flatpak-builder", text)
            self.assertIn("test -x /usr/lib/sdk/ziglang/zig", text)
            self.assertIn("--runtime=org.gnome.Sdk", text)
            self.assertIn("--runtime-version=51", text)
            self.assertIn(f"--filesystem={repo}", text)
            self.assertIn(f"--filesystem={cache_base}", text)
            self.assertIn(
                f"zig build -Dflatpak=true -Dcpu=baseline -Doptimize=ReleaseSafe "
                f"--prefix {install} --cache-dir {local_cache}",
                text,
            )
            self.assertIn(f"kill {APP_ID}", text)
            self.assertIn(
                f"flatpak run --user --filesystem={install}:ro "
                f"--command={install / 'bin' / 'dsh-adw'} {APP_ID}",
                text,
            )
            self.assertTrue((repo / "flatpak" / "build-dir" / "sentinel").exists())

    def test_launch_skips_kill_without_running_instance(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            text = self._run_ready(base, "--target", "flatpak")
            install = base / "repo" / ".zig-cache" / "flatpak-dev" / "install"
            local_cache = base / "repo" / ".zig-cache" / "flatpak-dev" / "cache"
            self.assertNotIn(f"kill {APP_ID}", text)
            self.assertIn(
                f"zig build -Dflatpak=true -Dcpu=baseline -Doptimize=ReleaseSafe "
                f"--prefix {install} --cache-dir {local_cache}",
                text,
            )
            self.assertIn(
                f"flatpak run --user --filesystem={install}:ro "
                f"--command={install / 'bin' / 'dsh-adw'} {APP_ID}",
                text,
            )

    def test_fast_build_failure_does_not_fall_back(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            env, calls_log = _prepare(base, {**READY, "FAKE_ZIG_RC": "1"})
            result = self._invoke(env, "--target", "flatpak")
            self.assertNotEqual(result.returncode, 0)
            text = calls_log.read_text()
            install = base / "repo" / ".zig-cache" / "flatpak-dev" / "install"
            self.assertIn("zig build -Dflatpak=true", text)
            self.assertNotIn("flatpak-builder", text)
            self.assertNotIn(f"kill {APP_ID}", text)
            self.assertNotIn(f"--command={install / 'bin' / 'dsh-adw'}", text)

    def test_missing_prerequisites_fall_back_to_builder(self) -> None:
        for overrides in (
            {"FAKE_INFO_RC": "1", "FAKE_SANDBOX_RC": "0"},
            {"FAKE_INFO_RC": "0", "FAKE_SANDBOX_RC": "1"},
            {
                "FAKE_INFO_RC": "0",
                "FAKE_SANDBOX_RC": "0",
                "FAKE_SHOW_RUNTIME": "org.gnome.Platform/x86_64/50",
            },
        ):
            with (
                self.subTest(overrides=overrides),
                tempfile.TemporaryDirectory() as tmp,
            ):
                base = Path(tmp)
                text = self._run_ready(base, "--target", "flatpak", **overrides)
                self.assertNotIn("zig build -Dflatpak=true", text)
                self.assertIn("flatpak-builder --user --install --force-clean ", text)
                self.assertNotIn("--disable-download", text)
                self.assertIn("--bind-mount=/run/zig-global=", text)
                self.assertIn("ZIG_LOCAL_CACHE_DIR: /run/zig-local", text)
                self.assertIn(f"flatpak run {APP_ID}", text)
                self.assertFalse((base / "repo" / "flatpak" / "build-dir").exists())

    def test_full_builder_failure_cleans_build_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            env, calls_log = _prepare(
                base, {"FAKE_INFO_RC": "1", "FAKE_BUILDER_RC": "1"}
            )
            shutil.rmtree(base / "repo" / "flatpak" / "build-dir")
            result = self._invoke(env, "--target", "flatpak")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("flatpak-builder", calls_log.read_text())
            self.assertFalse((base / "repo" / "flatpak" / "build-dir").exists())

    def test_offline_forces_full_builder_and_target_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            text = self._run_ready(base, "--target", "flatpak", "--offline")
            self.assertNotIn("zig build -Dflatpak=true", text)
            self.assertIn(
                "flatpak-builder --user --install --force-clean --disable-download ",
                text,
            )
            self.assertIn(f"flatpak run {APP_ID}", text)
            self.assertFalse((base / "repo" / "flatpak" / "build-dir").exists())

            env, _ = _prepare(base, READY)
            result = self._invoke(env, "--offline")
            self.assertNotEqual(result.returncode, 0)

    def test_native_bus_owner_is_terminated(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            _sleeper(Path(tmp), "dsh-adw") as sleeper,
        ):
            text = self._run_with_bus_owner(Path(tmp), sleeper)
            sleeper.wait(timeout=5)
            self.assertEqual(sleeper.returncode, -signal.SIGTERM)
            self.assertIn("GetConnectionUnixProcessID", text)
            self.assertNotIn(f"kill {APP_ID}", text)

    def test_flatpak_instance_owner_uses_flatpak_kill(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            _sleeper(Path(tmp), "dsh-adw") as sleeper,
        ):
            text = self._run_with_bus_owner(
                Path(tmp), sleeper, FAKE_PS_OUTPUT=f"{sleeper.pid} {APP_ID}"
            )
            self.assertIn(f"kill {APP_ID}", text)
            self.assertIsNone(sleeper.poll())

    def test_unrelated_bus_owner_is_not_killed(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            _sleeper(Path(tmp), "unrelated-process") as sleeper,
        ):
            self._run_with_bus_owner(Path(tmp), sleeper)
            self.assertIsNone(sleeper.poll())

    def test_host_zig_dependency_tarballs_copied(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            host_cache = base / "cache" / "zig" / "p"
            host_cache.mkdir(parents=True)
            digests = (
                "zio-0.20.1-xHbVVI0wLwDgE2dXWDCWH0UfCQYEhnBYHs1Td12oAGeR",
                "gobject-0.3.2-Skun7LuIogBbEh-6WrLeEzMaRCnOMB3eOf__RaPYSMCZ",
            )
            for digest in digests:
                (host_cache / f"{digest}.tar.gz").write_text(digest)
            self._run_ready(base, "--target", "flatpak")
            package_dir = base / "cache" / "dsh-adw" / "zig-flatpak" / "global" / "p"
            for digest in digests:
                self.assertEqual((package_dir / f"{digest}.tar.gz").read_text(), digest)


if __name__ == "__main__":
    unittest.main()
