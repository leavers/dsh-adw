"""Check source visibility, progress heartbeats, and shell syntax for app::run."""

import io
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts" / "just" / "src"))

from just import app  # noqa: E402

BUILD_SCRIPT = ROOT / "scripts" / "just" / "package" / "build.sh"
CN_MIRROR_SCRIPT = ROOT / "scripts" / "ci" / "cn-mirror.sh"
MANUAL_SESSION_SCRIPT = ROOT / "scripts" / "just" / "src" / "just" / "manual_session.sh"


@contextmanager
def _mirror_env(value: str | None, **extra: str):
    """Set or unset DSH_ADW_CN_MIRROR for one test block."""
    with mock.patch.dict(os.environ, extra, clear=False):
        if value is None:
            os.environ.pop("DSH_ADW_CN_MIRROR", None)
        else:
            os.environ["DSH_ADW_CN_MIRROR"] = value
        yield


def _capture() -> tuple[io.StringIO, io.StringIO]:
    """Return stdout and stderr buffers for redirect_*."""
    return io.StringIO(), io.StringIO()


def _process_exited_or_zombie(pid: int) -> bool:
    """Report that /proc/<pid> is gone or a zombie."""
    try:
        stat = Path(f"/proc/{pid}/stat").read_text()
    except OSError:
        return True
    try:
        state = stat.rsplit(")", 1)[1].split()[0]
    except IndexError:
        return True
    return state == "Z"


@contextmanager
def _ensure_env(value: str | None, **extra: str):
    """Capture output and stub the heartbeat for one _ensure_* call."""
    out, err = _capture()
    with (
        _mirror_env(value, **extra),
        mock.patch.object(app, "_run_with_heartbeat", return_value=0) as run,
        redirect_stdout(out),
        redirect_stderr(err),
    ):
        yield out, err, run


@contextmanager
def _container_env():
    """Stub container dependencies and capture output for _run_container."""
    out, err = _capture()
    with (
        _mirror_env(None),
        mock.patch.object(app.shutil, "which", return_value="/usr/bin/podman"),
        mock.patch.object(
            app,
            "_wayland_socket",
            return_value=(Path("/tmp/wayland-test"), "wayland-test"),
        ),
        mock.patch.object(
            app, "_ensure_package", return_value=Path("/tmp/pkg")
        ) as ensure_package,
        mock.patch.object(
            app, "_ensure_runtime_cache", return_value=Path("/tmp/rt")
        ) as ensure_runtime,
        mock.patch.object(
            app, "exec_cmd", side_effect=RuntimeError("stop before podman")
        ),
        redirect_stdout(out),
        redirect_stderr(err),
    ):
        yield out, err, ensure_package, ensure_runtime


class EnsurePackageProgress(unittest.TestCase):
    def test_missing_package_announces_flow_state_and_hint_without_os_sources(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with _ensure_env(None) as (out, err, run):
                packages = app._ensure_package(root, "rpm")
        self.assertEqual(packages, root / "dist" / "rpm")
        run.assert_called_once_with(["just", "package::build", "rpm"], cwd=root)
        text = out.getvalue()
        self.assertIn("no rpm package in dist", text)
        self.assertIn("`just package::build rpm`", text)
        self.assertIn("DSH_ADW_CN_MIRROR unset", text)
        self.assertNotIn("Fedora's default metalink mirrors", text)
        self.assertNotIn("Ubuntu", text)
        self.assertIn("hint: set DSH_ADW_CN_MIRROR=1", err.getvalue())

    def test_hidden_hint_suppresses_the_hint(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with _ensure_env(None) as (out, err, _):
                app._ensure_package(Path(tmp), "deb", show_hint=False)
        self.assertIn("`just package::build deb`", out.getvalue())
        self.assertNotIn("hint:", err.getvalue())

    def test_enabled_mirror_reports_enabled_state_without_hint(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            with _ensure_env("1") as (out, err, _):
                app._ensure_package(Path(tmp), "rpm")
        text = out.getvalue()
        self.assertIn("DSH_ADW_CN_MIRROR 1 (enabled", text)
        self.assertNotIn("mirrors.aliyun.com", text)
        self.assertNotIn("nodejs.org/dist", text)
        self.assertNotIn("hint:", err.getvalue())


class RuntimeCacheProgress(unittest.TestCase):
    def test_runtime_build_announces_node_npm_sources_and_runs_with_heartbeat(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            runtime = base / "cache" / "dsh-adw" / "runtime"
            with (
                _ensure_env("1", RUNTIME_CACHE=str(runtime)) as (out, err, run),
                mock.patch.object(app.shutil, "which", return_value="/usr/bin/zig"),
            ):
                result = app._ensure_runtime_cache(base)
        self.assertEqual(result, runtime)
        run.assert_called_once_with(
            ["zig", "build", "e2e-runtime"],
            cwd=base,
            env={"XDG_DATA_HOME": str(base / "cache")},
        )
        text = out.getvalue()
        self.assertIn("DSH_ADW_CN_MIRROR 1 (enabled", text)
        self.assertIn("Node.js from https://cdn.npmmirror.com/binaries/node", text)
        self.assertNotIn("nodejs.org/dist", text)
        self.assertIn("https://registry.npmjs.org/", text)
        self.assertIn("not affected by DSH_ADW_CN_MIRROR", text)

    def test_runtime_build_without_mirror_announces_official_node_source(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            runtime = base / "cache" / "dsh-adw" / "runtime"
            with (
                _ensure_env(None, RUNTIME_CACHE=str(runtime)) as (out, err, _),
                mock.patch.object(app.shutil, "which", return_value="/usr/bin/zig"),
            ):
                result = app._ensure_runtime_cache(base)
        self.assertEqual(result, runtime)
        text = out.getvalue()
        self.assertIn("DSH_ADW_CN_MIRROR unset", text)
        self.assertIn("Node.js from https://nodejs.org/dist", text)
        self.assertNotIn("cdn.npmmirror.com", text)
        self.assertIn("https://registry.npmjs.org/", text)
        self.assertIn("not affected by DSH_ADW_CN_MIRROR", text)
        self.assertIn("hint: set DSH_ADW_CN_MIRROR=1", err.getvalue())


class RunContainerSourceSummary(unittest.TestCase):
    def test_container_run_prints_image_source_and_hint_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with _container_env() as (out, err, ensure_package, ensure_runtime):
                with self.assertRaises(RuntimeError):
                    app._run_container(root, "ubuntu", None, None)
        self.assertIn("image ubuntu:26.10", out.getvalue())
        self.assertIn("DSH_ADW_CN_MIRROR unset", out.getvalue())
        self.assertIn("apt uses Ubuntu's default sources", out.getvalue())
        self.assertIn("Node.js from https://nodejs.org/dist", out.getvalue())
        self.assertIn("https://registry.npmjs.org/", out.getvalue())
        self.assertEqual(err.getvalue().count("hint: set DSH_ADW_CN_MIRROR=1"), 1)
        ensure_package.assert_called_once_with(root, "deb", show_hint=False)
        ensure_runtime.assert_called_once_with(root, show_hint=False)

    def test_container_run_with_debian_image_matches_debian_sources(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with _container_env() as (out, err, ensure_package, ensure_runtime):
                with self.assertRaises(RuntimeError):
                    app._run_container(root, None, "debian:13", None)
        self.assertIn("image debian:13", out.getvalue())
        self.assertIn(
            "apt uses Debian's default sources (deb.debian.org)", out.getvalue()
        )
        self.assertNotIn("Ubuntu's default sources", out.getvalue())
        ensure_package.assert_called_once_with(root, "deb", show_hint=False)


class PythonHeartbeat(unittest.TestCase):
    def test_interrupt_terminates_child_and_kills_after_wait_timeout(self) -> None:
        proc = mock.Mock()
        proc.wait.side_effect = [
            KeyboardInterrupt(),
            subprocess.TimeoutExpired("cmd", 5),
        ]
        with (
            mock.patch.object(app.subprocess, "Popen", return_value=proc),
            self.assertRaises(KeyboardInterrupt),
        ):
            app._run_with_heartbeat(["sh", "-c", "sleep 60"])
        proc.terminate.assert_called_once_with()
        self.assertEqual(proc.wait.call_count, 2)
        proc.kill.assert_called_once_with()

    def test_heartbeat_on_command_that_ticks_past_interval(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            rc = app._run_with_heartbeat(["sh", "-c", "sleep 0.25"], interval=0.05)
        self.assertEqual(rc, 0)
        self.assertIn("still running", err.getvalue())

    def test_failing_command_keeps_its_exit_code(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            rc = app._run_with_heartbeat(
                ["sh", "-c", "sleep 0.25; exit 7"], interval=0.05
            )
        self.assertEqual(rc, 7)
        self.assertIn("still running", err.getvalue())

    def test_env_overlays_the_current_environment(self) -> None:
        rc = app._run_with_heartbeat(
            ["sh", "-c", 'test "$FOO" = bar && test -n "$PATH"'],
            env={"FOO": "bar"},
        )
        self.assertEqual(rc, 0)


class PackageBuildCleanTree(unittest.TestCase):
    def _run_build(
        self,
    ) -> tuple[subprocess.CompletedProcess[str], Path, Path, Path]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        (root / "scripts" / "ci").mkdir(parents=True)
        (root / "zig-out" / "bin").mkdir(parents=True)
        existing = root / "zig-out" / "bin" / "dsh-adw"
        existing.write_text("stale")
        existing.chmod(0o755)
        (root / "dist" / "deb").mkdir(parents=True)
        stale_package = root / "dist" / "deb" / "dsh-adw_stale.deb"
        stale_package.write_text("stale")
        (root / "scripts" / "ci" / "cn-mirror.sh").symlink_to(CN_MIRROR_SCRIPT)
        build_deb = root / "scripts" / "ci" / "build-deb.sh"
        build_deb.write_text('#!/bin/sh\nmkdir -p "$2"\n: > "$2/dsh-adw_test.deb"\n')
        fake_bin = root / "fake-bin"
        fake_bin.mkdir()
        zig = fake_bin / "zig"
        zig.write_text(
            "#!/bin/sh\n"
            'printf "%s\\n" "$*" >> "$ZIG_LOG"\n'
            'if [ -e zig-out/bin/dsh-adw ]; then echo present > "$ZIG_OUT_STATE"; '
            'else echo absent > "$ZIG_OUT_STATE"; fi\n'
            "mkdir -p zig-out/bin\n"
            "echo '#!/bin/sh' > zig-out/bin/dsh-adw\n"
            "chmod +x zig-out/bin/dsh-adw\n"
        )
        zig.chmod(0o755)
        dpkg_deb = fake_bin / "dpkg-deb"
        dpkg_deb.write_text("#!/bin/sh\nexit 0\n")
        dpkg_deb.chmod(0o755)
        env = {
            key: value
            for key, value in os.environ.items()
            if key != "DSH_ADW_CN_MIRROR"
        }
        zig_log = root / "zig.log"
        state = root / "zig-out-state"
        env.update(
            PATH=f"{fake_bin}:{os.environ.get('PATH', '')}",
            ZIG_LOG=str(zig_log),
            ZIG_OUT_STATE=str(state),
        )
        result = subprocess.run(
            ["sh", str(BUILD_SCRIPT), "deb", "--runtime", "host"],
            cwd=root,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=10,
        )
        return result, zig_log, state, stale_package

    def test_build_cleans_zig_out_and_dist_and_runs_release_safe_baseline_zig_build(
        self,
    ) -> None:
        result, zig_log, state, stale_package = self._run_build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            zig_log.read_text().strip().splitlines(),
            ["build -Dcpu=baseline -Doptimize=ReleaseSafe"],
        )
        self.assertEqual(state.read_text().strip(), "absent")
        self.assertFalse(stale_package.exists())


class ShellProgressSteps(unittest.TestCase):
    def _run(self, *args: str, **kwargs: object) -> subprocess.CompletedProcess[str]:
        env = kwargs.pop("env", None)
        if env is None:
            env = {
                key: value
                for key, value in os.environ.items()
                if key != "DSH_ADW_CN_MIRROR"
            }
        return subprocess.run(
            list(args),
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            **kwargs,
        )

    def test_run_step_success_and_failure_exit_codes(self) -> None:
        started = time.monotonic()
        done = self._run(
            "sh",
            str(CN_MIRROR_SCRIPT),
            "run-step",
            "test step",
            "sh",
            "-c",
            "sleep 0.2",
            timeout=3,
        )
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("test step started", done.stdout)
        self.assertIn("test step done in", done.stdout)
        self.assertNotIn("still running", done.stderr)
        # A leaked background sleeper would hold the captured pipe for ~5s.
        self.assertLess(time.monotonic() - started, 3)

        failed = self._run(
            "sh",
            str(CN_MIRROR_SCRIPT),
            "run-step",
            "failing step",
            "sh",
            "-c",
            "exit 7",
        )
        self.assertEqual(failed.returncode, 7)
        self.assertIn("failing step started", failed.stdout)
        self.assertIn("failing step failed after", failed.stderr)

    def test_run_step_prints_heartbeat_while_command_is_busy(self) -> None:
        result = self._run(
            "sh",
            str(CN_MIRROR_SCRIPT),
            "run-step",
            "slow step",
            "sh",
            "-c",
            "sleep 5.4",
            timeout=15,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("slow step still running (", result.stderr)

    def _terminate_run_step(
        self, label: str, shell_command: str, shell: str = "sh"
    ) -> None:
        """SIGTERM a run-step wrapper and assert its recorded child is gone."""
        with tempfile.TemporaryDirectory() as tmp:
            child_pid_file = Path(tmp) / "child.pid"
            proc = subprocess.Popen(
                [
                    "sh",
                    str(CN_MIRROR_SCRIPT),
                    "run-step",
                    label,
                    shell,
                    "-c",
                    shell_command,
                    "sh",
                    str(child_pid_file),
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                deadline = time.monotonic() + 3
                child_pid = 0
                while time.monotonic() < deadline:
                    text = child_pid_file.read_text() if child_pid_file.exists() else ""
                    if text.strip():
                        child_pid = int(text.strip())
                        break
                    time.sleep(0.05)
                self.assertGreater(child_pid, 0)
                time.sleep(0.5)
                proc.terminate()
                proc.communicate(timeout=5)
                self.assertTrue(
                    proc.returncode == 143 or proc.returncode < 0,
                    f"wrapper exited with {proc.returncode}",
                )
                deadline = time.monotonic() + 5
                while time.monotonic() < deadline:
                    if _process_exited_or_zombie(child_pid):
                        break
                    time.sleep(0.05)
                else:
                    self.fail(f"child sleep {child_pid} survived SIGTERM")
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()

    def test_run_step_terminates_child_and_heartbeat_on_sigterm(self) -> None:
        self._terminate_run_step("terminated step", 'echo $$ > "$1"; exec sleep 30')

    def test_run_step_sigterm_kills_grandchild_of_composite_command(self) -> None:
        # dash refuses `kill -- -PGID`; run both shells so neither regresses.
        for shell in ("sh", "dash"):
            if shutil.which(shell) is None:
                continue
            with self.subTest(shell=shell):
                self._terminate_run_step(
                    "compound step", 'sleep 30 & echo $! > "$1"; wait', shell
                )

    def test_apply_without_mirror_announces_default_sources(self) -> None:
        result = self._run("sh", str(CN_MIRROR_SCRIPT), "apply", timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("DSH_ADW_CN_MIRROR=unset", result.stdout)
        self.assertIn("default package sources", result.stdout)
        self.assertIn("DSH_ADW_CN_MIRROR=1", result.stdout)

    def test_shell_scripts_parse(self) -> None:
        for script in (BUILD_SCRIPT, CN_MIRROR_SCRIPT, MANUAL_SESSION_SCRIPT):
            with self.subTest(script=script.name):
                result = self._run("sh", "-n", str(script), timeout=5)
                self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
