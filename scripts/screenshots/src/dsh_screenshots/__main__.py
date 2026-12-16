"""CLI entrypoint for generating README banner and Flathub screenshots."""

from __future__ import annotations

import argparse
import os
from pathlib import Path
from tempfile import TemporaryDirectory

from .capture import CaptureContext, CapturedSources, capture_all
from .compose import BannerInputs, compose_banner
from .session import (
    OuterSessionConfig,
    bwrap_available,
    ensure_prefix,
    headless_desktop,
    launch_outer_session,
    repo_root,
    resolve_runtime,
)


def _run_inner() -> int:
    """Capture screenshots and compose outputs inside the isolated GNOME session."""
    prefix = Path(os.environ["DSH_SHOTS_PREFIX"])
    runtime = Path(os.environ["DSH_SHOTS_RUNTIME"])
    out_dir = Path(os.environ["DSH_SHOTS_OUT"])
    icon_svg = (
        repo_root() / "data/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg"
    )

    banner_dir = out_dir / "banner"
    flathub_dir = out_dir / "flathub"
    banner_dir.mkdir(parents=True, exist_ok=True)
    flathub_dir.mkdir(parents=True, exist_ok=True)

    with TemporaryDirectory(prefix="dsh-shots-work-") as scratch_str:
        scratch = Path(scratch_str)
        ctx = CaptureContext(
            prefix=prefix,
            runtime=runtime,
            flathub_dir=flathub_dir,
            scratch=scratch,
        )
        sources = capture_all_in_session(ctx)
        compose_banner(
            BannerInputs(
                light_stage=sources.light_stage,
                dark_stage=sources.dark_menu_stage,
                win_rect_px=sources.win_rect_px,
                icon_svg=icon_svg,
            ),
            banner_dir / "banner.webp",
            scratch,
        )
    return 0


def capture_all_in_session(ctx: CaptureContext) -> CapturedSources:
    """Boot the headless desktop and capture all required shots."""
    with headless_desktop() as desktop:
        return capture_all(desktop, ctx)


def _parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    """Parse CLI options for the outer screenshot runner."""
    parser = argparse.ArgumentParser(
        prog="uv run --locked --project scripts/screenshots -m dsh_screenshots",
        description="Generate 2x HiDPI lossless WebP README banner and Flathub screenshots.",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=repo_root() / "data/images",
        help="Destination directory for `banner/` and `flathub/` images (default: data/images).",
    )
    parser.add_argument(
        "--prefix",
        type=Path,
        default=None,
        help="Optional prebuilt dsh-adw install prefix (builds into a temp dir if omitted).",
    )
    parser.add_argument(
        "--runtime",
        type=Path,
        default=None,
        help="Optional cached built-in dsh runtime directory (defaults to host E2E cache).",
    )
    parser.add_argument(
        "--no-bwrap",
        action="store_true",
        help="Run without Bubblewrap user/network namespaces (auto-detected when omitted).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """Run inner capture inside an isolated session or launch the outer wrapper."""
    if os.environ.get("DSH_SHOTS_INNER") == "1":
        return _run_inner()

    args = _parse_args(argv)
    out_dir = args.output.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    runtime = resolve_runtime(args.runtime)
    use_bwrap = (not args.no_bwrap) and bwrap_available()

    with TemporaryDirectory(prefix="dsh-shots-build-") as build_tmp:
        prefix = ensure_prefix(args.prefix, Path(build_tmp))
        launch_outer_session(
            OuterSessionConfig(
                module="dsh_screenshots",
                prefix=prefix,
                runtime=runtime,
                out_dir=out_dir,
                use_bwrap=use_bwrap,
            )
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
