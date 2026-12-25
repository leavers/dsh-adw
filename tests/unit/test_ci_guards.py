"""Unit tests for the shared CI skip and duration guard infrastructure."""

from __future__ import annotations

import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest
from common import ci_guards
from common.ci_guards import (
    DEFAULT_DURATION_LIMIT,
    ci_config,
    current_ci_job,
    duration_limit,
    interactive_demo_enabled,
    is_github_ci,
    resolve_duration_limit,
    resolve_skip_reason,
    should_enforce_duration,
)
from common.marks import ci_config as marks_ci_config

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
    # code-health-duplication-start: shared pytest invocation shape
    return subprocess.run(
        [
            sys.executable,
            "-m",
            "pytest",
            str(test_file),
            "-c",
            "/dev/null",
            "--noconftest",
            "-p",
            "common.ci_guards.plugin",
            "-p",
            "no:cacheprovider",
            "-q",
            *(extra_args or []),
        ],
        cwd=root,
        env=_clean_env(**env),
        capture_output=True,
        text=True,
        check=False,
    )
    # code-health-duplication-end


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
            "common.ci_guards.unittest_runner",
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


def test_environment_helpers_and_skip_matching() -> None:
    assert not is_github_ci({})
    assert is_github_ci({"GITHUB_ACTIONS": "true"})
    assert current_ci_job({}) is None
    assert current_ci_job({"GITHUB_JOB": "  e2e  "}) == "e2e"
    assert current_ci_job({"GITHUB_JOB": "   "}) is None
    gha = {"GITHUB_ACTIONS": "true", "GITHUB_JOB": "matrix"}
    assert resolve_skip_reason(None, environ={}) is None
    assert resolve_skip_reason(None, environ={"GITHUB_ACTIONS": "true"}) is None
    for env in (
        {"GITHUB_ACTIONS": "true"},
        {"GITHUB_ACTIONS": "true", "GITHUB_JOB": " "},
        {"GITHUB_ACTIONS": "true", "GITHUB_JOB": "unit"},
    ):
        dec = ci_config(includes=["matrix"])
        fn = dec(lambda: None)
        if env.get("GITHUB_JOB", "").strip() == "matrix":
            assert resolve_skip_reason(fn, environ=env) is None
        else:
            assert resolve_skip_reason(fn, environ=env) is not None
    assert (
        resolve_skip_reason(ci_config(excludes=["matrix"])(lambda: None), environ=gha)
        is not None
    )
    assert (
        resolve_skip_reason(
            ci_config(excludes=["matrix"])(lambda: None),
            environ={**gha, "GITHUB_JOB": "ui"},
        )
        is None
    )
    assert gha  # GHA mapping inspected above


def test_duration_enforcement_decisions() -> None:
    assert DEFAULT_DURATION_LIMIT == 60.0
    assert not should_enforce_duration({})
    assert should_enforce_duration({"GITHUB_ACTIONS": "true"})
    assert should_enforce_duration({}, cli_enforce=True)
    assert should_enforce_duration({"DSH_E2E_ENFORCE_DURATION": "1"})
    assert not should_enforce_duration(
        {"GITHUB_ACTIONS": "true", "DSH_E2E_NARRATE": "1"}
    )
    assert not should_enforce_duration({"GITHUB_ACTIONS": "true", "DSH_E2E_STEP": "1"})
    assert not should_enforce_duration(
        {"GITHUB_ACTIONS": "true"}, interactive_demo=True
    )
    assert interactive_demo_enabled({"DSH_E2E_NARRATE": "1"})
    assert interactive_demo_enabled({"DSH_E2E_STEP": "1"})
    assert not interactive_demo_enabled({})


def test_decorators_validate_arguments_and_stack() -> None:
    for bad in ([], (), "matrix", [""], [123]):
        with pytest.raises(ValueError):
            ci_config(includes=bad)  # type: ignore[arg-type]
        with pytest.raises(ValueError):
            ci_config(excludes=bad)  # type: ignore[arg-type]
    with pytest.raises(ValueError):
        ci_config(reason=1)  # type: ignore[arg-type]
    for bad in (0, -1, float("nan"), float("inf"), True, "5"):
        with pytest.raises(ValueError):
            duration_limit(bad)  # type: ignore[arg-type]

    @ci_config(excludes=["e2e"], reason="e2e excluded")
    @ci_config(includes=["ui"])
    def stacked() -> None:
        pass

    assert marks_ci_config is ci_guards.ci_config
    assert (
        resolve_skip_reason(
            stacked, environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "e2e"}
        )
        == "e2e excluded"
    )
    assert (
        resolve_skip_reason(
            stacked, environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "other"}
        )
        is not None
    )
    assert (
        resolve_skip_reason(
            stacked, environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "ui"}
        )
        is None
    )
    assert (
        resolve_skip_reason(
            ci_config()(lambda: None),
            environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "ui"},
        )
        is None
    )
    assert (
        resolve_skip_reason(
            ci_config(includes=["matrix"])(lambda: None),
            environ={"GITHUB_ACTIONS": "true"},
        )
        is not None
    )
    assert (
        resolve_skip_reason(ci_config(includes=["matrix"])(lambda: None), environ={})
        is None
    )

    @ci_config(excludes=["e2e"], reason="only e2e")
    class Case:
        @duration_limit(3)
        def method(self) -> None:
            pass

    assert (
        resolve_skip_reason(
            Case.method, Case, environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "ui"}
        )
        is None
    )
    assert (
        resolve_skip_reason(
            Case.method, Case, environ={"GITHUB_ACTIONS": "true", "GITHUB_JOB": "e2e"}
        )
        == "only e2e"
    )
    assert resolve_duration_limit(Case.method, Case) == 3.0


def test_pytest_skips_whole_suite_or_matching_job(tmp_path: Path) -> None:
    source = """
        import pytest
        from common.marks import ci_config

        @ci_config(includes=["__none__"])
        def test_all_ci():
            assert False

        @ci_config(includes=["ui"], reason="ui only")
        def test_ui_only():
            assert False
    """
    local = _run_pytest(tmp_path, source)
    assert local.returncode == 1
    assert "2 failed" in local.stdout

    ci_e2e = _run_pytest(tmp_path, source, GITHUB_ACTIONS="true", GITHUB_JOB="e2e")
    assert ci_e2e.returncode == 0, ci_e2e.stdout
    assert "2 skipped" in ci_e2e.stdout

    ci_ui = _run_pytest(tmp_path, source, GITHUB_ACTIONS="true", GITHUB_JOB="ui")
    assert ci_ui.returncode == 1
    assert "1 failed, 1 skipped" in ci_ui.stdout


def test_pytest_duration_guard_fails_slow_call_only(tmp_path: Path) -> None:
    source = """
        import time
        import pytest
        from common.ci_guards import duration_limit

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
    ci = _run_pytest(tmp_path, source, GITHUB_ACTIONS="true", GITHUB_JOB="unit")
    assert ci.returncode == 1
    assert "1 failed, 1 passed" in ci.stdout
    assert "Please optimize this test to reduce its runtime." in ci.stdout
    assert "duration_limit" not in ci.stdout
    assert "放宽" not in ci.stdout

    local = _run_pytest(tmp_path, source)
    assert local.returncode == 0, local.stdout
    assert "WARNING" in local.stdout or "optimize this test" in local.stdout

    forced = _run_pytest(tmp_path, source, extra_args=["--enforce-duration"])
    assert forced.returncode == 1
    assert "duration_limit" not in forced.stdout

    narrated = _run_pytest(
        tmp_path,
        source,
        GITHUB_ACTIONS="true",
        DSH_E2E_NARRATE="1",
    )
    assert narrated.returncode == 0, narrated.stdout


def test_unittest_runner_skips_and_checks_duration(tmp_path: Path) -> None:
    slow = """
        import time
        import unittest
        from common.ci_guards import duration_limit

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
    local = _run_unittest(tmp_path, slow)
    assert local.returncode == 0, local.stderr
    assert "WARNING" in local.stderr
    assert "Please optimize this test to reduce its runtime." in local.stderr
    assert "duration_limit" not in local.stderr

    ci = _run_unittest(tmp_path, slow, GITHUB_ACTIONS="true", GITHUB_JOB="unit")
    assert ci.returncode == 1
    assert "Please optimize this test to reduce its runtime." in ci.stderr
    assert "duration_limit" not in ci.stderr
    assert "放宽" not in ci.stderr

    forced = _run_unittest(tmp_path, slow, extra_args=["--enforce-duration"])
    assert forced.returncode == 1
    assert "duration_limit" not in forced.stderr

    narrated = _run_unittest(tmp_path, slow, GITHUB_ACTIONS="true", DSH_E2E_NARRATE="1")
    assert narrated.returncode == 0, narrated.stderr

    skipped = """
        import time
        import unittest
        from common.ci_guards import duration_limit, ci_config

        class Guarded(unittest.TestCase):
            @ci_config(includes=["__none__"])
            def test_always(self):
                self.fail("must be skipped in CI")

            @ci_config(includes=["ui"], reason="ui only")
            def test_ui_only(self):
                self.fail("must be skipped in e2e")

        @ci_config(includes=["ui"], reason="ui class")
        class Suite(unittest.TestCase):
            @duration_limit(0.01)
            def test_slow(self):
                time.sleep(0.05)
    """
    ci_other = _run_unittest(tmp_path, skipped, GITHUB_ACTIONS="true", GITHUB_JOB="ui")
    assert ci_other.returncode == 1
    assert "skipped=1" in ci_other.stderr

    ci_e2e = _run_unittest(tmp_path, skipped, GITHUB_ACTIONS="true", GITHUB_JOB="e2e")
    assert ci_e2e.returncode == 0, ci_e2e.stderr
    assert "skipped=3" in ci_e2e.stderr

    local_all = _run_unittest(tmp_path, skipped)
    assert local_all.returncode == 1

    expected_failure = """
        import time
        import unittest
        from common.ci_guards import duration_limit

        class Expected(unittest.TestCase):
            @unittest.expectedFailure
            @duration_limit(0.01)
            def test_slow_expected_failure(self):
                time.sleep(0.05)
                self.fail("expected failure")
    """
    expected = _run_unittest(
        tmp_path, expected_failure, GITHUB_ACTIONS="true", GITHUB_JOB="unit"
    )
    assert expected.returncode == 0, expected.stderr
    assert "expected failures=1" in expected.stderr
    assert "duration_limit" not in expected.stderr
