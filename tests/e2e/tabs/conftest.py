"""Provide a connected browser window fixture for tab E2E scenarios."""

from __future__ import annotations

from collections.abc import Iterator
from subprocess import Popen

import pytest
from common.desktop import Desktop, Node
from e2e.tab_helpers import connected


@pytest.fixture
def browser(desktop: Desktop, app: Popen[bytes]) -> Iterator[Node]:
    """Yield the application node of a window that shows the browser."""
    assert app.poll() is None
    yield connected(desktop)
