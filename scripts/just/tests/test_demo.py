"""Unit tests for `just app::demo`."""

from __future__ import annotations

import fcntl
import io
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

JUST_SRC = Path(__file__).resolve().parents[1] / "src"
REPO_ROOT = Path(__file__).resolve().parents[3]
if str(JUST_SRC) not in sys.path:
    sys.path.insert(0, str(JUST_SRC))

from just import demo  # noqa: E402


def _make_fake_repo(root: Path) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "build.zig").write_text("// build.zig\n", encoding="utf-8")
    (root / "build.zig.zon").write_text("// build.zig.zon\n", encoding="utf-8")
    (root / "src").mkdir(parents=True, exist_ok=True)
    (root / "src/main.zig").write_text("pub fn main() void {}\n", encoding="utf-8")
    (root / "po").mkdir(parents=True, exist_ok=True)
    (root / "data").mkdir(parents=True, exist_ok=True)
    return root


def _make_fake_binary(root: Path, content: bytes = b"#!/bin/sh\nexit 0\n") -> Path:
    binary = root / "zig-out/bin/dsh-adw"
    binary.parent.mkdir(parents=True, exist_ok=True)
    binary.write_bytes(content)
    binary.chmod(0o755)
    return binary


def _make_fake_runtime(base: Path, dsh_version: str) -> Path:
    node = base / "node/bin/node"
    node.parent.mkdir(parents=True, exist_ok=True)
    node.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    node.chmod(0o755)
    bin_js = base / "dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
    bin_js.parent.mkdir(parents=True, exist_ok=True)
    bin_js.write_text("// bin\n", encoding="utf-8")
    (base / ".complete").write_text(dsh_version, encoding="utf-8")
    return base


class DemoScenarioTests(unittest.TestCase):
    def test_scenarios_match_spec(self) -> None:
        self.assertEqual(
            list(demo.SCENARIOS),
            ["default", "builtin", "builtin::share-qr"],
        )
        self.assertEqual(demo.SCENARIOS["default"].default_mode, "none")
        self.assertFalse(demo.SCENARIOS["default"].needs_runtime)
        self.assertIsNone(demo.SCENARIOS["default"].post_action)

        self.assertEqual(demo.SCENARIOS["builtin"].default_mode, "builtin-dsh")
        self.assertTrue(demo.SCENARIOS["builtin"].needs_runtime)
        self.assertIsNone(demo.SCENARIOS["builtin"].post_action)

        share = demo.SCENARIOS["builtin::share-qr"]
        self.assertEqual(share.default_mode, "builtin-dsh")
        self.assertTrue(share.needs_runtime)
        self.assertEqual(share.post_action, "win.share")

    def test_list_flag_exits_without_build_or_display(self) -> None:
        out = io.StringIO()
        with redirect_stdout(out):
            rc = demo.handler(["--list"])
        self.assertEqual(rc, 0)
        text = out.getvalue()
        self.assertIn("default", text)
        self.assertIn("builtin", text)
        self.assertIn("builtin::share-qr", text)

    def test_unknown_scenario_returns_nonzero_with_hint(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err):
            rc = demo.handler(["does-not-exist"])
        self.assertEqual(rc, 2)
        self.assertIn("--list", err.getvalue())

    def test_no_build_and_rebuild_are_mutually_exclusive(self) -> None:
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
            demo.handler(["default", "--no-build", "--rebuild"])
        self.assertEqual(ctx.exception.code, 2)


class DemoEnvironmentTests(unittest.TestCase):
    def test_isolated_env_filters_host_state(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            schemas = root / "zig-out/share/glib-2.0/schemas"
            schemas.mkdir(parents=True)
            run_dir = Path(tmp) / "run"
            host_env = {
                "PATH": "/usr/bin:/bin",
                "LANG": "zh_CN.UTF-8",
                "LC_ALL": "zh_CN.UTF-8",
                "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
                "DSH_HOME": "/home/user/.dsh",
                "VIRTUAL_ENV": "/tmp/venv",
                "XDG_RUNTIME_DIR": "/run/user/1000",
                "WAYLAND_DISPLAY": "wayland-0",
                "UNRELATED_SECRET": "should-not-leak",
            }
            env = demo.build_isolated_env(root, run_dir, "wayland-0", host_env)
            self.assertNotIn("DBUS_SESSION_BUS_ADDRESS", env)
            self.assertNotIn("DSH_HOME", env)
            self.assertNotIn("VIRTUAL_ENV", env)
            self.assertNotIn("UNRELATED_SECRET", env)
            self.assertEqual(env["HOME"], str(run_dir / "home"))
            self.assertEqual(env["XDG_CONFIG_HOME"], str(run_dir / "config"))
            self.assertEqual(env["XDG_DATA_HOME"], str(run_dir / "data"))
            self.assertEqual(env["XDG_CACHE_HOME"], str(run_dir / "cache"))
            self.assertEqual(env["XDG_STATE_HOME"], str(run_dir / "state"))
            self.assertEqual(env["TMPDIR"], str(run_dir / "tmp"))
            self.assertEqual(env["XDG_RUNTIME_DIR"], str(run_dir / "run"))
            self.assertEqual(env["WAYLAND_DISPLAY"], "wayland-0")
            self.assertEqual(env["GSETTINGS_BACKEND"], "keyfile")
            self.assertEqual(env["GSETTINGS_SCHEMA_DIR"], str(schemas))
            self.assertEqual(env["LANG"], "zh_CN.UTF-8")
            self.assertEqual(env["LC_ALL"], "zh_CN.UTF-8")

    def test_write_keyfile_disables_auto_update(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            keyfile = demo.write_keyfile(Path(tmp), "builtin-dsh")
            self.assertEqual(
                keyfile.read_text(encoding="utf-8"),
                "[io/github/leavers/dsh-adw]\n"
                "default-mode='builtin-dsh'\n"
                "builtin-auto-update=false\n",
            )


class DemoRuntimeContractTests(unittest.TestCase):
    def test_runtime_versions_match_tests_common(self) -> None:
        from common import dsh_runtime

        self.assertEqual(
            demo.runtime_versions(REPO_ROOT),
            dsh_runtime.runtime_versions(),
        )

    def test_runtime_ready_checks_marker_and_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rt = _make_fake_runtime(Path(tmp) / "rt", "0.4.0-rc.1")
            self.assertTrue(demo.runtime_ready(rt, "0.4.0-rc.1"))
            self.assertFalse(demo.runtime_ready(rt, "0.3.0"))
            (rt / ".complete").unlink()
            self.assertFalse(demo.runtime_ready(rt, "0.4.0-rc.1"))


class DemoBuildStampTests(unittest.TestCase):
    def test_stamp_skips_rebuild_until_inputs_or_binary_change(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            calls: list[list[str]] = []

            def fake_runner(cmd, *, cwd=None, env=None):
                calls.append([str(c) for c in cmd])
                _make_fake_binary(root)
                return 0

            with (
                mock.patch("shutil.which", return_value="/usr/bin/zig"),
                mock.patch.object(demo, "host_zig_env", return_value={}),
            ):
                demo.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 1)
                self.assertTrue((root / demo.STAMP_REL).is_file())

                # Second call hits stamp.
                demo.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 1)

                # Source change invalidates stamp.
                (root / "src/main.zig").write_text(
                    "pub fn main() void { _ = 1; }\n", encoding="utf-8"
                )
                demo.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 2)

                # --rebuild ignores stamp.
                demo.ensure_binary(root, rebuild=True, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 3)

                # --no-build skips runner.
                demo.ensure_binary(root, no_build=True, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 3)

    def test_no_build_errors_when_binary_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            with self.assertRaises(FileNotFoundError):
                demo.ensure_binary(root, no_build=True)


class DemoRunDirAndLockTests(unittest.TestCase):
    def test_reclaims_stale_but_keeps_locked_and_symlink_target(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp) / "tmp"
            tmp_root.mkdir()
            base = demo.demo_base_dir(tmp_root)
            self.assertEqual(stat.S_IMODE(base.stat().st_mode), 0o700)

            stale = base / "run-999999-deadbeef"
            stale.mkdir(mode=0o700)
            (stale / demo.DEMO_MARKER).write_text("{}", encoding="utf-8")

            active = base / "run-888888-cafebabe"
            active.mkdir(mode=0o700)
            active_marker = active / demo.DEMO_MARKER
            active_marker.write_text("{}", encoding="utf-8")
            active_fd = os.open(active_marker, os.O_RDWR)
            fcntl.flock(active_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

            shared_cache = Path(tmp) / "shared-runtime"
            shared_cache.mkdir()
            sentinel = shared_cache / "keep-me"
            sentinel.write_text("ok", encoding="utf-8")

            try:
                with demo.DemoRunDir("builtin", tmp_root=tmp_root) as run_dir:
                    self.assertFalse(stale.exists())
                    self.assertTrue(active.exists())
                    self.assertTrue(run_dir.is_dir())
                    demo.link_runtime(run_dir, shared_cache)
                    self.assertTrue((run_dir / "data/dsh-adw/runtime").is_symlink())
                self.assertFalse(run_dir.exists())
                self.assertTrue(sentinel.is_file())
            finally:
                os.close(active_fd)


class DemoShareActionTests(unittest.TestCase):
    def test_gdbus_command_shapes(self) -> None:
        desc = demo.gdbus_describe_share_cmd()
        self.assertIn("org.gtk.Actions.Describe", desc)
        self.assertEqual(desc[-1], "share")

        act = demo.gdbus_activate_share_cmd()
        self.assertIn("org.gtk.Actions.Activate", act)
        self.assertEqual(act[-3:], ["share", "[]", "{}"])

    def test_wait_and_activate_share_waits_for_probe_and_listener(self) -> None:
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = None
        calls: list[list[str]] = []

        def fake_subproc_run(cmd, **_kwargs):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with (
            mock.patch.object(demo, "_find_builtin_dsh_pid", return_value=12345),
            mock.patch.object(demo, "_pid_has_listening_tcp", return_value=True),
            mock.patch.object(demo.subprocess, "run", side_effect=fake_subproc_run),
            mock.patch.object(demo.time, "sleep"),
        ):
            ok = demo._wait_and_activate_share(
                fake_proc, Path("/tmp/fake-run"), timeout=5.0, settle_seconds=0.0
            )
        self.assertTrue(ok)
        self.assertEqual(len(calls), 2)
        self.assertIn("org.gtk.Actions.Describe", calls[0])
        self.assertIn("org.gtk.Actions.Activate", calls[1])


class DemoProcessGroupCleanupTests(unittest.TestCase):
    def test_terminate_process_group_signals_survivors_after_leader_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            child_pid_file = Path(tmp) / "child.pid"
            # Leader spawns a grandchild in the same process group and exits quickly.
            script = (
                "import os, pathlib, subprocess, sys, time; "
                "p = subprocess.Popen([sys.executable, '-c', 'import signal, time; "
                "signal.signal(signal.SIGTERM, lambda *_: None); time.sleep(60)']); "
                f"pathlib.Path({str(child_pid_file)!r}).write_text(str(p.pid)); "
                "time.sleep(0.05)"
            )
            leader = subprocess.Popen(
                [sys.executable, "-c", script],
                start_new_session=True,
            )
            deadline = 50
            while not child_pid_file.is_file() and deadline > 0:
                import time

                time.sleep(0.02)
                deadline -= 1
            self.assertTrue(child_pid_file.is_file())
            child_pid = int(child_pid_file.read_text(encoding="utf-8"))
            leader.wait(timeout=5)
            self.assertIsNotNone(leader.poll())

            demo._terminate_process_group(leader, term_timeout=0.2, kill_timeout=2.0)

            try:
                stat_text = Path(f"/proc/{child_pid}/stat").read_text(encoding="utf-8")
            except OSError:
                return
            state = stat_text.rsplit(")", 1)[1].split()[0]
            self.assertEqual(state, "Z")


if __name__ == "__main__":
    unittest.main()
