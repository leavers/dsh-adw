"""Unit tests for the shared call-phase duration guard infrastructure."""

from __future__ import annotations

import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
from common import duration_guard
from common.duration_guard import (
    DEFAULT_DURATION_LIMIT,
    duration_limit,
    interactive_demo_enabled,
    resolve_duration_limit,
    should_enforce_duration,
)
from common.marks import duration_limit as marks_duration_limit

pytestmark = [
    pytest.mark.domain_infra,
    pytest.mark.tier_core,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]

TESTS_ROOT = Path(__file__).resolve().parents[1]


def _clean_env(**overrides: str) -> dict[str, str]:
    env = {
        key: value
        for key, value in os.environ.items()
        if key
        not in {
            "GITHUB_ACTIONS",
            "GITHUB_JOB",
            "DSH_E2E_ENFORCE_DURATION",
            "DSH_E2E_NARRATE",
            "DSH_E2E_STEP",
        }
    }
    env["PYTHONPATH"] = str(TESTS_ROOT)
    env.update(overrides)
    return env


def _run_pytest(
    root: Path,
    source: str,
    extra_args: list[str] | None = None,
    **env: str,
) -> subprocess.CompletedProcess[str]:
    test_file = root / "test_generated.py"
    test_file.write_text(textwrap.dedent(source))
    cmd = [sys.executable, "-m", "pytest", str(test_file), "-c", "/dev/null"]
    cmd.extend(["--noconftest", "-p", "common.duration_guard.plugin"])
    cmd.extend(["-p", "no:cacheprovider", "-q", *(extra_args or [])])
    return subprocess.run(
        cmd,
        cwd=root,
        env=_clean_env(**env),
        capture_output=True,
        text=True,
        check=False,
    )


def _run_unittest(
    root: Path,
    source: str,
    extra_args: list[str] | None = None,
    **env: str,
) -> subprocess.CompletedProcess[str]:
    (root / "test_generated.py").write_text(textwrap.dedent(source))
    return subprocess.run(
        [
            sys.executable,
            "-m",
            "common.duration_guard.unittest_runner",
            "discover",
            "-s",
            str(root),
            "-v",
            *(extra_args or []),
        ],
        cwd=root,
        env=_clean_env(**env),
        capture_output=True,
        text=True,
        check=False,
    )


def test_duration_enforcement_is_cli_only() -> None:
    assert DEFAULT_DURATION_LIMIT == 60.0
    assert not should_enforce_duration({})
    assert not should_enforce_duration({"GITHUB_ACTIONS": "true"})
    assert not should_enforce_duration({"DSH_E2E_ENFORCE_DURATION": "1"})
    assert should_enforce_duration({}, cli_enforce=True)
    assert should_enforce_duration({"GITHUB_ACTIONS": "true"}, cli_enforce=True)
    assert not should_enforce_duration({"DSH_E2E_NARRATE": "1"}, cli_enforce=True)
    assert not should_enforce_duration({"DSH_E2E_STEP": "1"}, cli_enforce=True)
    assert not should_enforce_duration({}, cli_enforce=True, interactive_demo=True)
    assert interactive_demo_enabled({"DSH_E2E_NARRATE": "1"})
    assert interactive_demo_enabled({"DSH_E2E_STEP": "1"})
    assert not interactive_demo_enabled({})


def test_duration_limit_validates_and_resolves() -> None:
    for bad in (0, -1, float("nan"), float("inf"), True, "5"):
        with pytest.raises(ValueError):
            duration_limit(bad)  # type: ignore[arg-type]

    assert marks_duration_limit is duration_guard.duration_limit

    @duration_limit(10)
    class Case:
        @duration_limit(3)
        def method(self) -> None:
            pass

        def inherited(self) -> None:
            pass

    assert resolve_duration_limit(Case.method, Case) == 3.0
    assert resolve_duration_limit(Case.inherited, Case) == 10.0
    assert resolve_duration_limit(None, None) is None


def test_pytest_duration_guard_fails_slow_call_only_with_cli_flag(
    tmp_path: Path,
) -> None:
    source = """
        import time
        import pytest
        from common.duration_guard import duration_limit

        @pytest.fixture(scope="module")
        def slow_fixture():
            time.sleep(0.15)
            return 1

        @duration_limit(0.05)
        def test_slow_fixture_is_not_call_time(slow_fixture):
            assert slow_fixture == 1

        @duration_limit(0.05)
        def test_too_slow():
            time.sleep(0.12)
    """
    env_only = _run_pytest(
        tmp_path,
        source,
        GITHUB_ACTIONS="true",
        GITHUB_JOB="unit",
        DSH_E2E_ENFORCE_DURATION="1",
    )
    assert env_only.returncode == 0, env_only.stdout
    assert "WARNING" in env_only.stdout or "optimize this test" in env_only.stdout

    forced = _run_pytest(tmp_path, source, extra_args=["--enforce-duration"])
    assert forced.returncode == 1
    assert "1 failed, 1 passed" in forced.stdout
    assert "Please optimize this test to reduce its runtime." in forced.stdout
    assert "duration_limit" not in forced.stdout

    narrated = _run_pytest(
        tmp_path,
        source,
        extra_args=["--enforce-duration"],
        DSH_E2E_NARRATE="1",
    )
    assert narrated.returncode == 0, narrated.stdout


def test_unittest_runner_checks_duration_only_with_cli_flag(tmp_path: Path) -> None:
    slow = """
        import time
        import unittest
        from common.duration_guard import duration_limit

        class Guarded(unittest.TestCase):
            @classmethod
            def setUpClass(cls):
                time.sleep(0.15)

            @duration_limit(0.05)
            def test_ok(self):
                self.assertTrue(True)

            @duration_limit(0.05)
            def test_too_slow(self):
                time.sleep(0.12)
    """
    env_only = _run_unittest(
        tmp_path,
        slow,
        GITHUB_ACTIONS="true",
        GITHUB_JOB="unit",
        DSH_E2E_ENFORCE_DURATION="1",
    )
    assert env_only.returncode == 0, env_only.stderr
    assert "WARNING" in env_only.stderr
    assert "Please optimize this test to reduce its runtime." in env_only.stderr
    assert "duration_limit" not in env_only.stderr

    forced = _run_unittest(tmp_path, slow, extra_args=["--enforce-duration"])
    assert forced.returncode == 1
    assert "Please optimize this test to reduce its runtime." in forced.stderr
    assert "duration_limit" not in forced.stderr

    narrated = _run_unittest(
        tmp_path,
        slow,
        extra_args=["--enforce-duration"],
        DSH_E2E_NARRATE="1",
    )
    assert narrated.returncode == 0, narrated.stderr

    expected_failure = """
        import time
        import unittest
        from common.duration_guard import duration_limit

        class Expected(unittest.TestCase):
            @unittest.expectedFailure
            @duration_limit(0.01)
            def test_slow_expected_failure(self):
                time.sleep(0.05)
                self.fail("expected failure")
    """
    expected = _run_unittest(
        tmp_path, expected_failure, extra_args=["--enforce-duration"]
    )
    assert expected.returncode == 0, expected.stderr
    assert "expected failures=1" in expected.stderr
    assert "duration_limit" not in expected.stderr
