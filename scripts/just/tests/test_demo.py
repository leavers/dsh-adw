"""Unit tests for `just app::demo`."""

from __future__ import annotations

import fcntl
import io
import os
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

JUST_SRC = Path(__file__).resolve().parents[1] / "src"
REPO_ROOT = Path(__file__).resolve().parents[3]
if str(JUST_SRC) not in sys.path:
    sys.path.insert(0, str(JUST_SRC))

from just import demo, demo_build  # noqa: E402


def _make_fake_repo(root: Path) -> Path:
    root.mkdir(parents=True, exist_ok=True)
    (root / "build.zig").write_text("// build.zig\n", encoding="utf-8")
    (root / "build.zig.zon").write_text("// build.zig.zon\n", encoding="utf-8")
    (root / "src").mkdir(parents=True, exist_ok=True)
    (root / "src/main.zig").write_text("pub fn main() void {}\n", encoding="utf-8")
    (root / "src/connect").mkdir(parents=True, exist_ok=True)
    (root / "src/connect/builtin_dsh.zig").write_text(
        'const node_version = "v26.13.1";\nconst dsh_version = "0.4.0-rc.1";\n',
        encoding="utf-8",
    )
    (root / "po").mkdir(parents=True, exist_ok=True)
    (root / "data").mkdir(parents=True, exist_ok=True)
    return root


def _make_fake_binary(
    root: Path, content: bytes = b"#!/bin/sh\nexit 0\n", *, with_schemas: bool = True
) -> Path:
    binary = root / "zig-out/bin/dsh-adw"
    binary.parent.mkdir(parents=True, exist_ok=True)
    binary.write_bytes(content)
    binary.chmod(0o755)
    if with_schemas:
        schemas = root / demo_build.SCHEMAS_REL
        schemas.parent.mkdir(parents=True, exist_ok=True)
        schemas.write_bytes(b"schema")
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


def _process_exited_or_zombie(pid: int) -> bool:
    try:
        stat_text = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
    except OSError:
        return True
    return stat_text.rsplit(")", 1)[1].split()[0] == "Z"


def _run_while_lock_held(lock_path: Path, prepare_fn, action_fn):
    """Run `action_fn` in a worker thread while holding `lock_path` until ready."""
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    fcntl.flock(lock_fd, fcntl.LOCK_EX)
    result: list[object] = []
    err: list[BaseException] = []

    def worker() -> None:
        try:
            result.append(action_fn())
        except BaseException as exc:
            err.append(exc)

    thread = threading.Thread(target=worker)
    thread.start()
    time.sleep(0.1)
    prepare_fn()
    fcntl.flock(lock_fd, fcntl.LOCK_UN)
    os.close(lock_fd)
    thread.join(timeout=5)
    return result, err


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
        for args in (
            ["default", "--no-build", "--rebuild"],
            ["--list", "--no-build"],
            ["--list", "--rebuild"],
        ):
            with self.subTest(args=args):
                err = io.StringIO()
                with redirect_stderr(err), self.assertRaises(SystemExit) as ctx:
                    demo.handler(args)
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

    def test_resolve_and_link_wayland_socket(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            host_run = Path(tmp) / "host-run"
            host_run.mkdir()
            sock_path = host_run / "wayland-9"
            with socket.socket(socket.AF_UNIX) as sock:
                sock.bind(str(sock_path))
                found = demo.resolve_host_wayland_socket(
                    {"WAYLAND_DISPLAY": "wayland-9", "XDG_RUNTIME_DIR": str(host_run)}
                )
                self.assertEqual(found, sock_path)
                found_abs = demo.resolve_host_wayland_socket(
                    {"WAYLAND_DISPLAY": str(sock_path)}
                )
                self.assertEqual(found_abs, sock_path)
                run_dir = Path(tmp) / "demo-run"
                run_dir.mkdir()
                name = demo.link_wayland_socket(run_dir, found)
                self.assertEqual(name, "wayland-9")
                link = run_dir / "run/wayland-9"
                self.assertTrue(link.is_symlink())
                self.assertEqual(link.resolve(), sock_path.resolve())

            with self.assertRaises(RuntimeError):
                demo.resolve_host_wayland_socket({})
            with self.assertRaises(RuntimeError):
                demo.resolve_host_wayland_socket(
                    {"WAYLAND_DISPLAY": "missing", "XDG_RUNTIME_DIR": str(host_run)}
                )


class DemoRuntimeContractTests(unittest.TestCase):
    def test_runtime_versions_match_tests_common(self) -> None:
        from common import dsh_runtime

        self.assertEqual(
            demo_build.runtime_versions(REPO_ROOT),
            dsh_runtime.runtime_versions(),
        )

    def test_runtime_ready_checks_marker_files_and_corrupt_marker(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rt = _make_fake_runtime(Path(tmp) / "rt", "0.4.0-rc.1")
            self.assertTrue(demo_build.runtime_ready(rt, "0.4.0-rc.1"))
            self.assertFalse(demo_build.runtime_ready(rt, "0.3.0"))
            (rt / ".complete").write_bytes(b"\xff\xfe")
            self.assertFalse(demo_build.runtime_ready(rt, "0.4.0-rc.1"))
            (rt / ".complete").unlink()
            self.assertFalse(demo_build.runtime_ready(rt, "0.4.0-rc.1"))

    def test_cache_root_override_and_symlink_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            override = Path(tmp) / "custom-cache"
            self.assertEqual(
                demo_build.cache_root({"DSH_ADW_E2E_CACHE": str(override)}),
                override.resolve(),
            )
            self.assertTrue(override.is_dir())

            rel_cache = Path("relative-demo-cache")
            old_cwd = os.getcwd()
            try:
                os.chdir(tmp)
                resolved = demo_build.cache_root({"DSH_ADW_E2E_CACHE": str(rel_cache)})
            finally:
                os.chdir(old_cwd)
            self.assertTrue(resolved.is_absolute())
            self.assertEqual(resolved, (Path(tmp) / rel_cache).resolve())

            victim = Path(tmp) / "victim"
            victim.mkdir(mode=0o755)
            fake_tmp = Path(tmp) / "tmp"
            fake_tmp.mkdir()
            (fake_tmp / f"dsh-adw-e2e-{os.getuid()}").symlink_to(victim)
            with (
                mock.patch.object(
                    demo_build.tempfile, "gettempdir", return_value=str(fake_tmp)
                ),
                self.assertRaises(PermissionError),
            ):
                demo_build.cache_root({})
            self.assertEqual(stat.S_IMODE(victim.stat().st_mode), 0o755)


class DemoRuntimePrepareTests(unittest.TestCase):
    def test_ensure_runtime_prepares_once_and_announces_sources(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            cache = Path(tmp) / "cache"
            calls: list[list[str]] = []
            announced: list[bool] = []

            def fake_announce(*, show_hint: bool = True) -> None:
                announced.append(show_hint)

            def fake_runner(cmd, *, cwd=None, env=None):
                calls.append([str(c) for c in cmd])
                assert env is not None
                _make_fake_runtime(
                    Path(env["XDG_DATA_HOME"]) / "dsh-adw/runtime", "0.4.0-rc.1"
                )
                return 0

            with mock.patch("shutil.which", return_value="/usr/bin/zig"):
                rt = demo_build.ensure_runtime(
                    root,
                    cache=cache,
                    announce_fn=fake_announce,
                    run_cmd_fn=fake_runner,
                )
                self.assertTrue(demo_build.runtime_ready(rt, "0.4.0-rc.1"))
                self.assertEqual(announced, [True])
                self.assertEqual(calls, [["zig", "build", "e2e-runtime"]])
                # Second call reuses cache without invoking zig.
                rt2 = demo_build.ensure_runtime(
                    root,
                    cache=cache,
                    announce_fn=fake_announce,
                    run_cmd_fn=fake_runner,
                )
                self.assertEqual(rt2, rt)
                self.assertEqual(len(calls), 1)
                self.assertEqual(list(rt.parent.glob(".staging-*")), [])

    def test_ensure_runtime_cleans_staging_on_incomplete_or_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            cache = Path(tmp) / "cache"

            def incomplete_runner(cmd, *, cwd=None, env=None):
                assert env is not None
                target = Path(env["XDG_DATA_HOME"]) / "dsh-adw/runtime"
                target.mkdir(parents=True, exist_ok=True)
                return 0

            with (
                mock.patch("shutil.which", return_value="/usr/bin/zig"),
                self.assertRaises(RuntimeError),
            ):
                demo_build.ensure_runtime(
                    root, cache=cache, run_cmd_fn=incomplete_runner
                )
            self.assertEqual(list((cache / "runtime").glob(".staging-*")), [])

            def failing_runner(cmd, *, cwd=None, env=None):
                return 1

            with (
                mock.patch("shutil.which", return_value="/usr/bin/zig"),
                self.assertRaises(RuntimeError),
            ):
                demo_build.ensure_runtime(root, cache=cache, run_cmd_fn=failing_runner)
            self.assertEqual(list((cache / "runtime").glob(".staging-*")), [])

    def test_ensure_runtime_rechecks_after_lock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            cache = Path(tmp) / "cache"
            runtime_dir = cache / "runtime"
            calls: list[list[str]] = []
            result, err = _run_while_lock_held(
                runtime_dir / ".lock",
                lambda: _make_fake_runtime(
                    runtime_dir / "v26.13.1-0.4.0-rc.1", "0.4.0-rc.1"
                ),
                lambda: demo_build.ensure_runtime(
                    root,
                    cache=cache,
                    run_cmd_fn=lambda cmd, **_kw: calls.append(list(cmd)) or 0,
                ),
            )
            self.assertEqual(err, [])
            self.assertEqual(len(result), 1)
            self.assertEqual(calls, [])


class DemoBuildStampTests(unittest.TestCase):
    def test_stamp_invalidates_on_inputs_binary_schema_and_corrupt_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            calls: list[list[str]] = []

            def fake_runner(cmd, *, cwd=None, env=None):
                calls.append([str(c) for c in cmd])
                _make_fake_binary(root)
                return 0

            with (
                mock.patch("shutil.which", return_value="/usr/bin/zig"),
                mock.patch.object(demo_build, "host_zig_env", return_value={}),
            ):
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 1)
                self.assertTrue((root / demo_build.STAMP_REL).is_file())

                # Second call hits stamp.
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 1)

                # Source change invalidates stamp.
                (root / "src/main.zig").write_text(
                    "pub fn main() void { _ = 1; }\n", encoding="utf-8"
                )
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 2)

                # Binary content change invalidates stamp.
                (root / "zig-out/bin/dsh-adw").write_bytes(b"#!/bin/sh\necho changed\n")
                (root / "zig-out/bin/dsh-adw").chmod(0o755)
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 3)

                # Compiled schema content change invalidates stamp.
                (root / demo_build.SCHEMAS_REL).write_bytes(b"tamper")
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 4)

                # Missing compiled schema invalidates stamp hit.
                (root / demo_build.SCHEMAS_REL).unlink()
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 5)

                # Corrupt stamp JSON triggers rebuild.
                (root / demo_build.STAMP_REL).write_text("{bad json", encoding="utf-8")
                demo_build.ensure_binary(root, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 6)

                # --rebuild ignores stamp.
                demo_build.ensure_binary(root, rebuild=True, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 7)

                # --no-build skips runner.
                demo_build.ensure_binary(root, no_build=True, run_cmd_fn=fake_runner)
                self.assertEqual(len(calls), 7)

    def test_ensure_binary_rechecks_stamp_after_lock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            calls: list[list[str]] = []

            def prepare() -> None:
                binary = _make_fake_binary(root)
                schemas = root / demo_build.SCHEMAS_REL
                demo_build.write_stamp(
                    root,
                    demo_build.compute_build_inputs_digest(root),
                    demo_build.hash_file(binary),
                    demo_build.hash_file(schemas),
                )

            _result, err = _run_while_lock_held(
                root / demo_build.BUILD_LOCK_REL,
                prepare,
                lambda: demo_build.ensure_binary(
                    root,
                    run_cmd_fn=lambda cmd, **_kw: calls.append(list(cmd)) or 0,
                ),
            )
            self.assertEqual(err, [])
            self.assertEqual(calls, [])

    def test_no_build_errors_when_binary_or_schema_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = _make_fake_repo(Path(tmp) / "repo")
            with self.assertRaises(FileNotFoundError):
                demo_build.ensure_binary(root, no_build=True)
            _make_fake_binary(root, with_schemas=False)
            with self.assertRaises(FileNotFoundError):
                demo_build.ensure_binary(root, no_build=True)


class DemoRunDirAndLockTests(unittest.TestCase):
    def test_demo_base_dir_rejects_symlink_without_chmod(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            victim = Path(tmp) / "victim"
            victim.mkdir(mode=0o755)
            tmp_root = Path(tmp) / "tmp"
            tmp_root.mkdir()
            (tmp_root / f"dsh-adw-demo-{os.getuid()}").symlink_to(victim)
            with self.assertRaises(PermissionError):
                demo.demo_base_dir(tmp_root)
            self.assertEqual(stat.S_IMODE(victim.stat().st_mode), 0o755)

    def test_reclaims_stale_keeps_locked_and_cleans_on_exception(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_root = Path(tmp) / "tmp"
            tmp_root.mkdir()
            base = demo.demo_base_dir(tmp_root)
            self.assertEqual(stat.S_IMODE(base.stat().st_mode), 0o700)

            stale = base / "run-999999-deadbeef"
            stale.mkdir(mode=0o700)
            (stale / demo.DEMO_MARKER).write_text("{}", encoding="utf-8")

            markerless = base / "run-777777-nomarker"
            markerless.mkdir(mode=0o700)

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

            captured_run: Path | None = None
            try:
                with (
                    self.assertRaisesRegex(RuntimeError, "boom"),
                    demo.DemoRunDir("builtin", tmp_root=tmp_root) as run_dir,
                ):
                    captured_run = run_dir
                    self.assertFalse(stale.exists())
                    self.assertFalse(markerless.exists())
                    self.assertTrue(active.exists())
                    self.assertTrue(run_dir.is_dir())
                    demo.link_runtime(run_dir, shared_cache)
                    self.assertTrue((run_dir / "data/dsh-adw/runtime").is_symlink())
                    raise RuntimeError("boom")
                assert captured_run is not None
                self.assertFalse(captured_run.exists())
                self.assertTrue(sentinel.is_file())
            finally:
                os.close(active_fd)


class DemoProcProbeTests(unittest.TestCase):
    def test_find_builtin_dsh_pids_checks_exe_home_and_returns_all(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            run_dir = Path(tmp) / "run"
            real_rt = Path(tmp) / "real-rt"
            real_node = real_rt / "node/bin/node"
            real_node.parent.mkdir(parents=True)
            real_node.write_text("", encoding="utf-8")
            demo.link_runtime(run_dir, real_rt)
            expected_home = f"DSH_HOME={run_dir / 'data/dsh-adw/dsh-home'}".encode()

            proc_root = Path(tmp) / "proc"

            def add_fake(pid: int, exe: Path, cmd: bytes, env: bytes) -> None:
                p = proc_root / str(pid)
                p.mkdir(parents=True)
                (p / "exe").symlink_to(exe)
                (p / "cmdline").write_bytes(cmd)
                (p / "environ").write_bytes(env)

            other_bin = Path(tmp) / "other-node"
            other_bin.write_text("", encoding="utf-8")
            add_fake(101, real_node, b"node\0dsh\0web\0", expected_home + b"\0")
            add_fake(102, real_node, b"node\0dsh\0worker\0", expected_home + b"\0")
            add_fake(103, other_bin, b"node\0dsh\0web\0", expected_home + b"\0")
            add_fake(104, real_node, b"node\0dsh\0web\0", b"DSH_HOME=/other\0")
            add_fake(105, real_node, b"node\0plain\0", expected_home + b"\0")

            self.assertEqual(
                sorted(demo._find_builtin_dsh_pids(run_dir, proc_root=proc_root)),
                [101, 102],
            )

    def test_has_listen_inode_checks_state_0a(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            table = Path(tmp) / "tcp"
            table.write_text(
                "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
                "   0: 0100007F:3318 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 4242\n"
                "   1: 0100007F:3319 0100007F:9999 01 00000000:00000000 00:00000000 00000000  1000        0 4243\n",
                encoding="utf-8",
            )
            self.assertTrue(demo._has_listen_inode(str(table), {"4242"}))
            self.assertFalse(demo._has_listen_inode(str(table), {"4243"}))
            self.assertFalse(demo._has_listen_inode(str(table), {"9999"}))


class DemoShareActionTests(unittest.TestCase):
    def test_gdbus_command_shapes(self) -> None:
        desc = demo.gdbus_describe_share_cmd()
        self.assertIn("org.gtk.Actions.Describe", desc)
        self.assertEqual(desc[-1], "share")

        act = demo.gdbus_activate_share_cmd()
        self.assertIn("org.gtk.Actions.Activate", act)
        self.assertEqual(act[-3:], ["share", "[]", "{}"])

    def test_wait_and_activate_share_checks_all_pids(self) -> None:
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = None
        calls: list[list[str]] = []

        def fake_subproc_run(cmd, **_kwargs):
            calls.append(list(cmd))
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        with (
            mock.patch.object(demo, "_find_builtin_dsh_pids", return_value=[111, 222]),
            mock.patch.object(
                demo,
                "_pid_has_listening_tcp",
                side_effect=lambda pid: pid == 222,
            ),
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

    def test_wait_and_activate_share_handles_timeout_and_early_exit(self) -> None:
        fake_proc = mock.MagicMock()
        fake_proc.poll.return_value = 0
        self.assertFalse(
            demo._wait_and_activate_share(
                fake_proc, Path("/tmp/fake-run"), timeout=0.5, settle_seconds=0.0
            )
        )

        alive_proc = mock.MagicMock()
        alive_proc.poll.return_value = None
        err = io.StringIO()
        with (
            redirect_stderr(err),
            mock.patch.object(demo, "_find_builtin_dsh_pids", return_value=[]),
            mock.patch.object(
                demo.subprocess,
                "run",
                return_value=subprocess.CompletedProcess([], 0, "", ""),
            ),
        ):
            ok = demo._wait_and_activate_share(
                alive_proc, Path("/tmp/fake-run"), timeout=0.1, settle_seconds=0.0
            )
        self.assertFalse(ok)
        self.assertIn("timed out", err.getvalue())


class DemoProcessGroupCleanupTests(unittest.TestCase):
    def test_terminate_process_group_signals_survivors_after_leader_exits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            child_pid_file = Path(tmp) / "child.pid"
            script = (
                "import pathlib, subprocess, sys, time; "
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
                time.sleep(0.02)
                deadline -= 1
            self.assertTrue(child_pid_file.is_file())
            child_pid = int(child_pid_file.read_text(encoding="utf-8"))
            # Pin leader as zombie via waitid(WNOWAIT), matching _wait_leader_exited().
            os.waitid(os.P_PID, leader.pid, os.WEXITED | os.WNOWAIT)

            demo._terminate_process_group(leader, term_timeout=0.2, kill_timeout=2.0)

            self.assertIsNotNone(leader.poll())
            self.assertTrue(_process_exited_or_zombie(child_pid))

    def test_wait_leader_exited_returns_143_and_escalates_on_ignored_sigterm(
        self,
    ) -> None:
        leader = subprocess.Popen(
            [
                sys.executable,
                "-c",
                "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)",
            ],
            start_new_session=True,
        )
        received = [signal.SIGTERM]
        rc = demo._wait_leader_exited(leader, received, term_timeout=0.2)
        self.assertEqual(rc, 143)
        self.assertTrue(_process_exited_or_zombie(leader.pid))

    def test_wait_leader_exited_sends_sigkill_once_and_bounds_wait(self) -> None:
        fake_proc = mock.MagicMock()
        fake_proc.pid = 424242
        fake_proc.wait.side_effect = subprocess.TimeoutExpired(["fake"], 1.0)
        with (
            mock.patch.object(demo.os, "waitid", return_value=None),
            mock.patch.object(demo.os, "killpg") as killpg_mock,
            mock.patch.object(demo, "_terminate_process_group") as term_mock,
            mock.patch.object(demo.time, "sleep"),
            mock.patch.object(
                demo.time,
                "monotonic",
                side_effect=[0.0, 0.0, 0.1, 0.15, 0.25],
            ),
        ):
            rc = demo._wait_leader_exited(
                fake_proc,
                [signal.SIGTERM],
                term_timeout=0.05,
                kill_timeout=0.05,
            )
        self.assertEqual(rc, 143)
        killpg_mock.assert_called_once_with(424242, signal.SIGKILL)
        term_mock.assert_called_once()

    def test_launch_demo_blocks_signals_around_popen_and_skips_reaped_leader(
        self,
    ) -> None:
        fake_proc = mock.MagicMock()
        fake_proc.pid = 424242
        fake_proc.returncode = 0
        with (
            mock.patch.object(demo.signal, "pthread_sigmask") as sigmask_mock,
            mock.patch.object(
                demo.subprocess, "Popen", return_value=fake_proc
            ) as popen_mock,
            mock.patch.object(demo, "_wait_leader_exited", return_value=0) as wait_mock,
            mock.patch.object(demo, "_terminate_process_group") as term_mock,
        ):
            rc = demo._launch_demo(
                Path("/bin/true"),
                Path("/tmp/fake-run"),
                demo.SCENARIOS["default"],
                {},
            )
        self.assertEqual(rc, 0)
        self.assertEqual(sigmask_mock.call_args_list[0].args[0], signal.SIG_BLOCK)
        self.assertEqual(sigmask_mock.call_args_list[-1].args[0], signal.SIG_SETMASK)
        self.assertIsNotNone(popen_mock.call_args.kwargs.get("preexec_fn"))
        wait_mock.assert_called_once()
        term_mock.assert_not_called()

    def test_launch_demo_child_unblocks_sigterm_for_prompt_exit(self) -> None:
        script = (
            "import os, signal, time; "
            "blocked = signal.pthread_sigmask(signal.SIG_BLOCK, set()); "
            "assert signal.SIGTERM not in blocked, f'blocked={blocked}'; "
            "assert signal.SIGINT not in blocked, f'blocked={blocked}'; "
            "os.kill(os.getppid(), signal.SIGTERM); "
            "time.sleep(30)"
        )
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = Path(tmp) / "wrapper.py"
            wrapper.write_text(script, encoding="utf-8")
            orig_popen = subprocess.Popen
            launched: list[subprocess.Popen[bytes]] = []

            def fake_popen(_cmd, **kwargs):
                proc = orig_popen([sys.executable, str(wrapper)], **kwargs)
                launched.append(proc)
                return proc

            started = time.monotonic()
            with mock.patch.object(demo.subprocess, "Popen", side_effect=fake_popen):
                rc = demo._launch_demo(
                    Path("/bin/true"),
                    Path(tmp),
                    demo.SCENARIOS["default"],
                    {},
                )
            elapsed = time.monotonic() - started
        self.assertEqual(rc, 143)
        self.assertEqual(len(launched), 1)
        self.assertEqual(launched[0].returncode, -signal.SIGTERM)
        self.assertLess(elapsed, 2.0)

    def test_setup_signal_exit_codes_distinguish_sigint_and_sigterm(self) -> None:
        with (
            mock.patch.object(
                demo, "resolve_host_wayland_socket", side_effect=KeyboardInterrupt
            ),
        ):
            self.assertEqual(demo.handler(["default"]), 130)
        with (
            mock.patch.object(
                demo, "resolve_host_wayland_socket", side_effect=demo._Terminated
            ),
        ):
            self.assertEqual(demo.handler(["default"]), 143)


if __name__ == "__main__":
    unittest.main()
