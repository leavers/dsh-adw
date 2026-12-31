"""Bounded calls and readiness checks on private test buses."""

from __future__ import annotations

from collections.abc import Callable
from time import monotonic, sleep
from typing import Any

from jeepney import DBusAddress, new_method_call
from jeepney.io.blocking import DBusConnection
from jeepney.wrappers import DBusErrorResponse, unwrap_msg

from common.services.user_interrupt import check_active_viewer

Endpoint = tuple[str, str, str]


def call(
    bus: DBusConnection, endpoint: Endpoint, method: str, *payload: Any
) -> tuple[Any, ...]:
    """Make a bounded D-Bus call and return its reply fields."""
    destination, path, interface = endpoint
    address = DBusAddress(path, bus_name=destination, interface=interface)
    signature, *args = payload or (None,)
    message = new_method_call(address, method, signature, tuple(args))
    return unwrap_msg(bus.send_and_get_reply(message, timeout=5))


def wait_for[T](
    check: Callable[[], T | None], description: str, timeout: float = 25
) -> T:
    """Wait for a truthy result, retrying while a service or widget is starting."""
    deadline = monotonic() + timeout
    last_error: Exception | None = None
    while monotonic() < deadline:
        check_active_viewer()
        try:
            if result := check():
                return result
        except (DBusErrorResponse, TimeoutError, OSError) as error:
            last_error = error
        check_active_viewer()
        sleep(0.1)
    raise AssertionError(f"Timed out waiting for {description}") from last_error
