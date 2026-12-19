"""Capture native GNOME window screenshots and matted stage frames."""

from __future__ import annotations

import os
import subprocess
import tempfile
import time
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import TYPE_CHECKING

from .compose import difference_matte, png_to_lossless_webp
from .session import ensure_tests_path, spawn_managed

if TYPE_CHECKING:
    from common.desktop import Desktop

APP_BUS = "io.github.leavers.dsh-adw"
APP_OBJ = "/io/github/leavers/dsh_adw"
WIN_OBJ = "/io/github/leavers/dsh_adw/window/1"
SCREENSHOT_EP = (
    "org.gnome.Shell.Screenshot",
    "/org/gnome/Shell/Screenshot",
    "org.gnome.Shell.Screenshot",
)


@dataclass(frozen=True)
class CaptureContext:
    """Paths required for capturing screenshots inside the private session."""

    prefix: Path
    runtime: Path
    flathub_dir: Path
    scratch: Path


@dataclass(frozen=True)
class CapturedSources:
    """Raw captures produced in one headless GNOME session."""

    win_rect_px: tuple[int, int, int, int]
    light_stage: Path
    dark_menu_stage: Path


def _activate_action(
    desktop: Desktop, obj_path: str, name: str, args: list[object]
) -> None:
    """Invoke a GAction exported on the private session D-Bus."""
    ensure_tests_path()
    from common.desktop import call

    call(
        desktop.session,
        (APP_BUS, obj_path, "org.gtk.Actions"),
        "Activate",
        "sava{sv}",
        name,
        args,
        {},
    )


def _set_color_scheme(desktop: Desktop, scheme: str) -> None:
    """Switch the running app between `light` and `dark` color schemes."""
    _activate_action(desktop, APP_OBJ, "color-scheme", [("s", scheme)])


def _screenshot_window(desktop: Desktop, dest_webp: Path, scratch: Path) -> None:
    """Capture the focused window with native frame/shadow into lossless WebP."""
    ensure_tests_path()
    from common.desktop import call

    raw_png = scratch / f"{dest_webp.stem}.raw.png"
    ok, _ = call(
        desktop.session,
        SCREENSHOT_EP,
        "ScreenshotWindow",
        "bbbs",
        True,
        False,
        False,
        str(raw_png),
    )
    if not ok:
        raise RuntimeError(f"ScreenshotWindow failed for {dest_webp}")
    dest_webp.parent.mkdir(parents=True, exist_ok=True)
    png_to_lossless_webp(raw_png, dest_webp)


def _set_solid_backdrop(desktop: Desktop, r: int, g: int, b: int) -> None:
    """Paint a uniform RGB backdrop strictly below `global.window_group`."""
    desktop.eval(
        f"""(() => {{
            const St = imports.gi.St;
            Main.panel.visible = false;
            Main.layoutManager._backgroundGroup.visible = false;
            if (!global._matteBg) {{
                global._matteBg = new St.Widget({{
                    x: 0, y: 0, width: global.stage.width, height: global.stage.height
                }});
                global.window_group.get_parent().insert_child_below(
                    global._matteBg, global.window_group
                );
            }}
            global._matteBg.visible = true;
            global._matteBg.set_style('background-color: rgb({r}, {g}, {b});');
            return true;
        }})()"""
    )


def _capture_matted_stage(
    desktop: Desktop, tag: str, out_rgba: Path, scratch: Path
) -> None:
    """Recover exact window+popover RGBA pixels using black/white stage captures."""
    black_png = scratch / f"_{tag}_black.png"
    white_png = scratch / f"_{tag}_white.png"
    _set_solid_backdrop(desktop, 0, 0, 0)
    time.sleep(0.3)
    desktop.screenshot(str(black_png))
    _set_solid_backdrop(desktop, 255, 255, 255)
    time.sleep(0.3)
    desktop.screenshot(str(white_png))
    desktop.eval(
        "(() => { if (global._matteBg) global._matteBg.visible = false; return true; })()"
    )
    difference_matte(black_png, white_png, out_rgba, scratch)


def _center_window(desktop: Desktop, scale: float = 2.0) -> tuple[int, int, int, int]:
    """Center the focused window on stage and return its physical pixel rect."""
    x, y, w, h = desktop.eval(
        """(() => {
            const win = global.display.get_focus_window();
            const rect = win.get_frame_rect();
            const nx = Math.round((global.stage.width - rect.width) / 2);
            const ny = Math.round((global.stage.height - rect.height) / 2);
            win.move_frame(true, nx, ny);
            const moved = win.get_frame_rect();
            return [moved.x, moved.y, moved.width, moved.height];
        })()"""
    )
    return (round(x * scale), round(y * scale), round(w * scale), round(h * scale))


def _unfocus_webview(desktop: Desktop, root: tuple[str, str]) -> None:
    """Move focus out of the WebView composer via a quick tab-overview cycle."""
    ensure_tests_path()
    from common.desktop import wait_for

    overview = desktop.find(root, "View Open Tabs", "button")
    if overview is None:
        return
    desktop.get(overview, "Action.DoAction", "i", 0)
    wait_for(lambda: desktop.find(root, "New Tab", "button"), "tab overview open")
    time.sleep(0.3)
    desktop.key(0xFF1B)
    wait_for(lambda: not desktop.find(root, "New Tab", "button"), "tab overview closed")
    time.sleep(0.6)


def _launch_app(
    stack: ExitStack,
    desktop: Desktop,
    ctx: CaptureContext,
    home: Path,
) -> tuple[subprocess.Popen[bytes], tuple[str, str]]:
    """Start `dsh-adw` in an isolated XDG home and return `(process, atspi_root)`."""
    ensure_tests_path()
    from common.desktop import wait_for

    data = home / "data/dsh-adw"
    data.mkdir(parents=True, exist_ok=True)
    if not (data / "runtime").exists():
        (data / "runtime").symlink_to(ctx.runtime, target_is_directory=True)

    env = os.environ | {
        "HOME": str(home),
        "XDG_DATA_HOME": str(home / "data"),
        "XDG_CONFIG_HOME": str(home / "config"),
        "XDG_CACHE_HOME": str(home / "cache"),
        "GSETTINGS_SCHEMA_DIR": str(ctx.prefix / "share/glib-2.0/schemas"),
        # Keep navigator.onLine true in offline sandboxes so no Disconnected pill shows.
        "GIO_USE_NETWORK_MONITOR": "base",
        "DSH_TEST_LAN_HOST": "127.0.0.1",
    }
    proc = spawn_managed(stack, [ctx.prefix / "bin/dsh-adw"], env)
    wait_for(desktop.app_active, "dsh-adw window to become active")
    root = wait_for(desktop.application, "dsh-adw AT-SPI root")
    return proc, root


def _activate_control(desktop: Desktop, root: tuple[str, str], label: str) -> None:
    """Trigger `label` via AT-SPI `DoAction`, falling back to keyboard `press`."""
    ensure_tests_path()
    from common.desktop import press, wait_for

    node = wait_for(lambda: desktop.find(root, label), label, timeout=60)
    try:
        if desktop.get(node, "Action.DoAction", "i", 0):
            return
    except Exception:
        pass
    press(desktop, root, label)


def _close_get_started(desktop: Desktop, root: tuple[str, str]) -> None:
    """Close the `Get started` onboarding modal without closing the app window."""
    ensure_tests_path()
    from common.desktop import wait_for

    web_close = next(
        (
            node
            for _, node, role, label in desktop.tree(root)
            if label == "Close" and role != "button"
        ),
        None,
    )
    activated = False
    if web_close is not None:
        try:
            activated = bool(desktop.get(web_close, "Action.DoAction", "i", 0))
        except Exception:
            activated = False
    if not activated:
        desktop.key(0xFF1B)
    wait_for(
        lambda: not desktop.find(root, "Get started"),
        "Get started overlay closed",
    )


def _dismiss_onboarding(desktop: Desktop, root: tuple[str, str]) -> None:
    """Dismiss `Preview Notice` or `Get started` onboarding overlays if shown."""
    ensure_tests_path()
    from common.desktop import wait_for

    for _ in range(4):
        time.sleep(0.4)
        if desktop.find(root, "Continue"):
            _activate_control(desktop, root, "Continue")
            wait_for(
                lambda: not desktop.find(root, "Continue"), "Preview Notice closed"
            )
            continue
        if desktop.find(root, "Get started"):
            _close_get_started(desktop, root)
            continue
        break


def _find_picker_confirm(desktop: Desktop) -> tuple[str, tuple[str, str]] | None:
    """Locate the active workspace picker's `OK` or `Open` confirm button."""
    ensure_tests_path()
    from common.desktop import ROOT

    targets = ("org.gnome.Nautilus", "dsh-adw", "xdg-desktop-portal-gtk")
    for app in desktop.get(ROOT, "Accessible.GetChildren"):
        if desktop.name(app) not in targets:
            continue
        for label in ("OK", "Open"):
            if button := desktop.find(app, label):
                return label, button
    return None


def _open_builtin_workspace(desktop: Desktop, root: tuple[str, str]) -> None:
    """Launch the built-in `dsh` page and pick the sandbox `workspace` folder."""
    ensure_tests_path()
    from common.desktop import COMPOSER, press, wait_for

    wait_for(lambda: desktop.find(root, "Use the Built-in dsh web"), "init page")
    press(desktop, root, "Use the Built-in dsh web")
    wait_for(
        lambda: (
            desktop.find(root, "Choose workspace")
            or desktop.find(root, "Continue")
            or desktop.find(root, "Get started")
        ),
        "Choose workspace or onboarding dialog",
        timeout=90,
    )
    _dismiss_onboarding(desktop, root)
    choose = wait_for(
        lambda: desktop.find(root, "Choose workspace"), "Choose workspace", timeout=60
    )
    panel = desktop.find(root, "DeepSeek Harness", "tab panel")
    panel_extents = (
        desktop.get(panel, "Component.GetExtents", "u", 1) if panel else None
    )
    panel_y = panel_extents[1] if panel_extents and panel_extents[1] > 0 else 47
    left, top = desktop.origin()
    x, y, width, height = desktop.get(choose, "Component.GetExtents", "u", 1)
    # `NotifyPointerMotionAbsolute` uses ScreenCast stream (physical) coordinates at 2x scale.
    scale = 2
    desktop.point(
        (left + x + width // 2) * scale,
        (top + panel_y + y + height // 2) * scale,
    )
    time.sleep(0.2)
    desktop.button(True)
    desktop.button(False)
    desktop.point((left + 20) * scale, (top + 20) * scale)

    label, ok_button = wait_for(
        lambda: _find_picker_confirm(desktop),
        "workspace picker confirm button",
        timeout=30,
    )
    try:
        if not desktop.get(ok_button, "Action.DoAction", "i", 0):
            press(desktop, root, label)
    except Exception:
        press(desktop, root, label)
    wait_for(lambda: desktop.find(root, COMPOSER), "dsh composer", timeout=90)
    time.sleep(2.0)


def _capture_connect_page(desktop: Desktop, ctx: CaptureContext) -> None:
    """Capture the light-theme `init-page` with `~/.dsh` enabled."""
    ensure_tests_path()
    from common.desktop import wait_for

    with tempfile.TemporaryDirectory(dir=os.environ["HOME"]) as init_home:
        home_path = Path(init_home)
        (home_path / ".dsh").mkdir(exist_ok=True)
        with ExitStack() as app_stack:
            _, root = _launch_app(app_stack, desktop, ctx, home_path)
            _set_color_scheme(desktop, "light")
            wait_for(
                lambda: desktop.find(root, "Open the Default dsh web"),
                "init page default row",
            )
            time.sleep(0.8)
            _screenshot_window(
                desktop, ctx.flathub_dir / "02-connect-page.webp", ctx.scratch
            )


def _capture_share_dialog(
    desktop: Desktop, root: tuple[str, str], ctx: CaptureContext
) -> None:
    """Open the share dialog on loopback `127.0.0.1` and capture its active state."""
    ensure_tests_path()
    from common.desktop import press, wait_for

    desktop.key(0xFF1B)
    wait_for(lambda: not desktop.find(root, "Zoom In"), "Main Menu closed")
    _set_color_scheme(desktop, "light")
    time.sleep(1.0)
    _activate_action(desktop, WIN_OBJ, "share", [])
    wait_for(lambda: desktop.find(root, "Start Sharing"), "Share dialog")
    press(desktop, root, "Start Sharing", 0x20)
    wait_for(
        lambda: any(
            desktop.get(node, "Text.GetText", "ii", 0, -1).startswith(
                "http://127.0.0.1:"
            )
            for _, node, role, _ in desktop.tree(root)
            if role == "label"
        ),
        "loopback share URL",
    )
    time.sleep(0.8)
    _screenshot_window(desktop, ctx.flathub_dir / "03-share-qr.webp", ctx.scratch)


def capture_all(desktop: Desktop, ctx: CaptureContext) -> CapturedSources:
    """Capture all 3 Flathub screenshots and the raw light/dark banner stages."""
    ensure_tests_path()
    from common.desktop import wait_for

    _capture_connect_page(desktop, ctx)

    with tempfile.TemporaryDirectory() as outer:
        web_home = Path(outer) / "workspace"
        web_home.mkdir()
        with ExitStack() as app_stack:
            _, root = _launch_app(app_stack, desktop, ctx, web_home)
            _set_color_scheme(desktop, "light")
            _open_builtin_workspace(desktop, root)
            win_rect_px = _center_window(desktop)
            time.sleep(0.4)
            _unfocus_webview(desktop, root)

            _screenshot_window(
                desktop, ctx.flathub_dir / "01-main-window.webp", ctx.scratch
            )
            light_stage = ctx.scratch / "stage_light.png"
            _capture_matted_stage(desktop, "light", light_stage, ctx.scratch)

            _set_color_scheme(desktop, "dark")
            time.sleep(1.2)
            _unfocus_webview(desktop, root)
            menu = wait_for(
                lambda: desktop.find(root, "Main Menu", "toggle button"),
                "Main Menu toggle button",
            )
            desktop.get(menu, "Action.DoAction", "i", 0)
            wait_for(lambda: desktop.find(root, "Zoom In"), "Main Menu popover")
            time.sleep(0.6)
            dark_stage = ctx.scratch / "stage_dark.png"
            _capture_matted_stage(desktop, "dark", dark_stage, ctx.scratch)

            _capture_share_dialog(desktop, root, ctx)

    return CapturedSources(
        win_rect_px=win_rect_px, light_stage=light_stage, dark_menu_stage=dark_stage
    )
