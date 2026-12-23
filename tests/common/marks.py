"""Pytest decorators and priority resolution for compositors and sandboxes."""

from __future__ import annotations

import pytest

from common.ci_guards import (
    duration_limit as duration_limit,
)
from common.ci_guards import (
    skip_in_ci as skip_in_ci,
)

DEFAULT_SANDBOX = "podman"
DEFAULT_COMPOSITOR = "gnome-shell"


def compositor(*names: str) -> pytest.MarkDecorator:
    """Select one or more target Wayland compositors for a test or module."""
    if not names:
        raise ValueError("@compositor requires at least one compositor name.")
    return pytest.mark.compositor(*names)


def sandbox(name: str) -> pytest.MarkDecorator:
    """Select the outer isolation sandbox (`podman`, `bwrap`, or `direct`)."""
    return pytest.mark.sandbox(name)


def requires(*capabilities: str) -> pytest.MarkDecorator:
    """Declare compositor capabilities required by a test or module."""
    if not capabilities:
        raise ValueError("@requires requires at least one capability name.")
    return pytest.mark.requires(*capabilities)


def resolve_sandbox(item: pytest.Item, cli_sandbox: str | None) -> str:
    """Return the effective sandbox: CLI override > marker > default (`podman`)."""
    if cli_sandbox is not None:
        return cli_sandbox
    marker = item.get_closest_marker("sandbox")
    if marker and marker.args:
        return str(marker.args[0])
    return DEFAULT_SANDBOX


def resolve_compositors(
    item: pytest.Item, cli_compositor: str | None
) -> tuple[str, ...]:
    """Return target compositors: CLI override > marker > default (`gnome-shell`)."""
    if cli_compositor is not None:
        return (cli_compositor,)
    marker = item.get_closest_marker("compositor")
    if marker and marker.args:
        return tuple(str(arg) for arg in marker.args)
    return (DEFAULT_COMPOSITOR,)


def required_capabilities(item: pytest.Item) -> set[str]:
    """Collect all compositor capability names requested on `item`."""
    caps: set[str] = set()
    for marker in item.iter_markers("requires"):
        caps.update(str(arg) for arg in marker.args)
    return caps
