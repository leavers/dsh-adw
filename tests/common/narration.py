"""Narration overlay and step-mode configuration for desktop tests."""

from __future__ import annotations

import json
import math
import os
from collections.abc import Mapping
from dataclasses import dataclass

NARRATE_ENV = "DSH_E2E_NARRATE"
HOLD_ENV = "DSH_E2E_HOLD"
STEP_ENV = "DSH_E2E_STEP"
DEFAULT_HOLD = 1.5


@dataclass(frozen=True)
class NarrationConfig:
    """Effective narration and step-mode settings for one desktop session."""

    narrate: bool = False
    hold: float = DEFAULT_HOLD
    step: bool = False


@dataclass(frozen=True)
class CliOptions:
    """Narration-related command-line options before sandbox dispatch."""

    show: bool
    narrate: bool
    step: bool
    compositors: tuple[str, ...]
    is_tty: bool


@dataclass(frozen=True)
class NarrationCue:
    """Optional target, step expectation, and hold override for one cue."""

    target: tuple[str, str] | None = None
    expect: str | None = None
    hold: float | None = None


def parse_hold(raw: str | float) -> float:
    """Parse and validate a non-negative finite hold duration in seconds."""
    if isinstance(raw, bool):
        raise ValueError(f"Invalid narration hold: {raw!r}")
    try:
        value = float(raw)
    except (TypeError, ValueError) as error:
        raise ValueError(f"Invalid narration hold: {raw!r}") from error
    if not math.isfinite(value) or value < 0:
        raise ValueError(f"Invalid narration hold: {raw!r}")
    return value


def load_config(environ: Mapping[str, str] = os.environ) -> NarrationConfig:
    """Build configuration from the environment passed into the sandbox."""
    raw_hold = environ.get(HOLD_ENV)
    hold = parse_hold(raw_hold) if raw_hold is not None else DEFAULT_HOLD
    return NarrationConfig(
        narrate=environ.get(NARRATE_ENV) == "1",
        hold=hold,
        step=environ.get(STEP_ENV) == "1",
    )


def validate_cli_options(options: CliOptions) -> None:
    """Fail fast on unsupported narration and step-mode combinations."""
    if options.narrate and not options.show:
        raise ValueError("--narrate requires --show.")
    if options.narrate and any(name != "gnome-shell" for name in options.compositors):
        raise ValueError("--narrate is only supported with gnome-shell.")
    if options.step and not options.is_tty:
        raise ValueError("--step requires an interactive terminal (TTY stdin).")


def _serialize_rect(rect: tuple[int, int, int, int] | None) -> str:
    """Validate a screen rectangle and serialize it as a JSON integer list."""
    if rect is None:
        return "null"
    if len(rect) != 4:
        raise ValueError("Narration rectangle must contain four numbers.")
    values: list[int] = []
    for value in rect:
        if (
            isinstance(value, bool)
            or not isinstance(value, (int, float))
            or not math.isfinite(value)
        ):
            raise ValueError(f"Invalid narration rectangle: {rect!r}")
        values.append(int(value))
    return json.dumps(values)


def build_overlay_script(
    text: str, rect: tuple[int, int, int, int] | None = None
) -> str:
    """Return the GNOME Shell Eval script that shows or updates the overlay."""
    safe_text = json.dumps(text, ensure_ascii=False)
    safe_rect = _serialize_rect(rect)
    return f"""(() => {{
        const St = imports.gi.St;
        const old = globalThis.__dshNarrate;
        if (old) {{
            if (old.caption) old.caption.destroy();
            if (old.rect) old.rect.destroy();
            globalThis.__dshNarrate = null;
        }}
        const caption = new St.Label({{ text: {safe_text} }});
        caption.reactive = false;
        caption.can_focus = false;
        caption.set_style(
            'background-color: rgba(0, 0, 0, 0.78); color: #ffffff; ' +
            'padding: 10px 18px; border-radius: 8px; font-size: 18px; ' +
            'font-weight: bold;'
        );
        Main.uiGroup.add_child(caption);
        const width = caption.get_preferred_width(-1)[1];
        const height = caption.get_preferred_height(width)[1];
        const x = Math.max(0, Math.round((global.stage.width - width) / 2));
        const y = Math.max(0, Math.round(global.stage.height - height - 48));
        caption.set_position(x, y);
        let rect = null;
        const bounds = {safe_rect};
        if (bounds) {{
            rect = new St.Widget({{ reactive: false, can_focus: false }});
            rect.set_position(bounds[0], bounds[1]);
            rect.set_size(bounds[2], bounds[3]);
            rect.set_style(
                'border: 3px solid #ffd166; border-radius: 6px; ' +
                'background-color: rgba(255, 209, 102, 0.08);'
            );
            Main.uiGroup.add_child(rect);
        }}
        globalThis.__dshNarrate = {{ caption: caption, rect: rect }};
        return true;
    }})()"""


def clear_overlay_script() -> str:
    """Return the GNOME Shell Eval script that destroys the overlay actors."""
    return """(() => {
        const old = globalThis.__dshNarrate;
        if (old) {
            if (old.caption) old.caption.destroy();
            if (old.rect) old.rect.destroy();
            globalThis.__dshNarrate = null;
        }
        return true;
    })()"""
