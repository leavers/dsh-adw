"""Podman image preparation without a container engine."""

from pathlib import Path
from unittest.mock import Mock

import common.sandbox.podman as podman
import pytest

pytestmark = [
    pytest.mark.domain_infra,
    pytest.mark.tier_standard,
    pytest.mark.focus_correctness,
    pytest.mark.suite_unit,
]


def test_prepare_builds_with_staged_dockerfile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("DSH_ADW_E2E_CACHE", str(tmp_path / "cache"))
    monkeypatch.setattr(podman, "rootless", lambda: None)
    build = Mock()
    monkeypatch.setattr(podman, "podman", build)
    sandbox = podman.PodmanSandbox()
    monkeypatch.setattr(sandbox, "image_exists", lambda: False)
    monkeypatch.setattr(sandbox, "container", lambda *args: 0)
    monkeypatch.setattr(podman.dsh_runtime, "runtime_ready", lambda *args: True)

    assert sandbox.prepare(tmp_path) == 0
    args = build.call_args.args
    assert args[0] == "build"
    context = Path(args[-1])
    dockerfile = Path(args[args.index("-f") + 1])
    assert dockerfile == context / podman.DOCKERFILE
    assert all((context / path).is_file() for path in podman.IMAGE_INPUTS)
