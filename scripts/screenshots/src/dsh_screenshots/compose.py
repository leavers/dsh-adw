"""ImageMagick and librsvg helpers for matting and README banner composition."""

from __future__ import annotations

import subprocess
from dataclasses import dataclass
from pathlib import Path

GNOME_BLUE = "#3584e4"
ADWAITA_LIGHT_BG = "#fafafb"
TITLE_COLOR = "#1e1e22"
DESC_COLOR = "#5e5c64"


@dataclass(frozen=True)
class BannerInputs:
    """Inputs required to compose the diagonal split README banner."""

    light_stage: Path
    dark_stage: Path
    win_rect_px: tuple[int, int, int, int]
    icon_svg: Path


@dataclass(frozen=True)
class BannerGeometry:
    """Computed canvas dimensions, crop offsets, and diagonal cut coordinates."""

    canvas_w: int
    canvas_h: int
    pad_top: int
    pad_bottom: int
    win_h: int
    trim_x: int
    trim_y: int
    trim_w: int
    trim_h: int
    rel_x: int
    rel_y: int
    x_top: int
    x_bot: int


def png_to_lossless_webp(src_png: Path, dest_webp: Path) -> None:
    """Convert `src_png` to a lossless RGBA WebP file at `dest_webp`."""
    dest_webp.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["magick", str(src_png), "-define", "webp:lossless=true", str(dest_webp)],
        check=True,
    )


def difference_matte(
    black_png: Path, white_png: Path, out_rgba: Path, scratch: Path
) -> None:
    """Recover exact foreground RGB and alpha from black and white backdrop shots."""
    alpha_png = scratch / f"{out_rgba.stem}_alpha.png"
    subprocess.run(
        [
            "magick",
            str(white_png),
            str(black_png),
            "-alpha",
            "off",
            "-compose",
            "Difference",
            "-composite",
            "-colorspace",
            "Gray",
            "-negate",
            str(alpha_png),
        ],
        check=True,
    )
    subprocess.run(
        [
            "magick",
            str(black_png),
            "-alpha",
            "off",
            str(alpha_png),
            "-fx",
            "v.r>0.002 ? min(1,u/v.r) : 0",
            "-delete",
            "1",
            str(alpha_png),
            "-compose",
            "CopyOpacity",
            "-composite",
            str(out_rgba),
        ],
        check=True,
    )


def _trim_bbox(image_path: Path) -> tuple[int, int, int, int]:
    """Return `(x, y, width, height)` of the non-transparent pixels in `image_path`."""
    raw = subprocess.check_output(
        ["magick", str(image_path), "-format", "%@", "info:"], text=True
    ).strip()
    size_part, ox_s, oy_s = raw.replace("+", " ").split()
    width, height = map(int, size_part.split("x"))
    return int(ox_s), int(oy_s), width, height


def _compute_geometry(inputs: BannerInputs) -> BannerGeometry:
    """Compute canvas, crop, and diagonal line geometry centered on the window."""
    wx, wy, ww, wh = inputs.win_rect_px
    tx, ty, tw, th = _trim_bbox(inputs.dark_stage)
    pad_x, pad_top, pad_bottom = 300, 150, 390
    cw = ww + pad_x * 2
    ch = wh + pad_top + pad_bottom
    return BannerGeometry(
        canvas_w=cw,
        canvas_h=ch,
        pad_top=pad_top,
        pad_bottom=pad_bottom,
        win_h=wh,
        trim_x=tx,
        trim_y=ty,
        trim_w=tw,
        trim_h=th,
        rel_x=tx - (wx - pad_x),
        rel_y=ty - (wy - pad_top),
        x_top=round(0.60 * cw),
        x_bot=round(0.32 * cw),
    )


def _split_foreground(
    inputs: BannerInputs, geom: BannerGeometry, scratch: Path
) -> tuple[Path, str]:
    """Produce the diagonally split foreground window PNG and polygon string."""
    poly = f"polygon 0,0 {geom.x_top},0 {geom.x_bot},{geom.canvas_h} 0,{geom.canvas_h}"
    mask_canvas = scratch / "banner_mask_canvas.png"
    mask_fg = scratch / "banner_mask_fg.png"
    light_fg = scratch / "banner_light_fg.png"
    dark_fg = scratch / "banner_dark_fg.png"
    split_fg = scratch / "banner_split_fg.png"
    crop_box = f"{geom.trim_w}x{geom.trim_h}+{geom.trim_x}+{geom.trim_y}"

    subprocess.run(
        [
            "magick",
            "-size",
            f"{geom.canvas_w}x{geom.canvas_h}",
            "xc:black",
            "-fill",
            "white",
            "-draw",
            poly,
            str(mask_canvas),
        ],
        check=True,
    )
    subprocess.run(
        [
            "magick",
            str(mask_canvas),
            "-crop",
            f"{geom.trim_w}x{geom.trim_h}+{geom.rel_x}+{geom.rel_y}",
            "+repage",
            str(mask_fg),
        ],
        check=True,
    )
    for src, dst in ((inputs.light_stage, light_fg), (inputs.dark_stage, dark_fg)):
        subprocess.run(
            ["magick", str(src), "-crop", crop_box, "+repage", str(dst)], check=True
        )
    subprocess.run(
        [
            "magick",
            str(light_fg),
            str(dark_fg),
            str(mask_fg),
            "-channel",
            "RGBA",
            "-fx",
            "u*u[2].r + v*(1-u[2].r)",
            "-delete",
            "1,2",
            str(split_fg),
        ],
        check=True,
    )
    return split_fg, poly


def _render_footer_assets(
    icon_svg: Path, scratch: Path
) -> tuple[Path, Path, int, int, int]:
    """Render the app logo and title/description block for the banner footer."""
    logo_size = 136
    logo_png = scratch / "banner_logo.png"
    subprocess.run(
        [
            "rsvg-convert",
            "-w",
            str(logo_size),
            "-h",
            str(logo_size),
            str(icon_svg),
            "-o",
            str(logo_png),
        ],
        check=True,
    )
    text_png = scratch / "banner_text.png"
    subprocess.run(
        [
            "magick",
            "-background",
            "none",
            "(",
            "-font",
            "Adwaita-Sans-Bold",
            "-pointsize",
            "52",
            "-fill",
            TITLE_COLOR,
            "label:dsh-adw",
            ")",
            "(",
            "-font",
            "Adwaita-Sans",
            "-pointsize",
            "32",
            "-fill",
            DESC_COLOR,
            "label:DeepSeek Harness wrapped with libadwaita",
            ")",
            "-gravity",
            "West",
            "-smush",
            "12",
            str(text_png),
        ],
        check=True,
    )
    dims = subprocess.check_output(
        ["magick", "identify", "-format", "%w %h", str(text_png)], text=True
    ).split()
    return logo_png, text_png, logo_size, int(dims[0]), int(dims[1])


def compose_banner(inputs: BannerInputs, out_banner: Path, scratch: Path) -> None:
    """Compose the diagonal split README banner with GNOME Blue, Adwaita Light, and footer."""
    geom = _compute_geometry(inputs)
    split_fg, poly = _split_foreground(inputs, geom, scratch)

    bg_png = scratch / "banner_bg.png"
    subprocess.run(
        [
            "magick",
            "-size",
            f"{geom.canvas_w}x{geom.canvas_h}",
            f"xc:{ADWAITA_LIGHT_BG}",
            "-fill",
            GNOME_BLUE,
            "-draw",
            poly,
            str(bg_png),
        ],
        check=True,
    )

    logo_png, text_png, logo_size, _, text_h = _render_footer_assets(
        inputs.icon_svg, scratch
    )
    footer_cy = geom.pad_top + geom.win_h + geom.pad_bottom // 2
    line_x_at_footer = geom.x_top + (geom.x_bot - geom.x_top) * (
        footer_cy / geom.canvas_h
    )
    logo_x = round(line_x_at_footer + 95)
    logo_y = round(footer_cy - logo_size / 2)
    text_x = logo_x + logo_size + 34
    text_y = round(footer_cy - text_h / 2)

    banner_png = scratch / "banner_final.png"
    subprocess.run(
        [
            "magick",
            str(bg_png),
            str(split_fg),
            "-geometry",
            f"+{geom.rel_x}+{geom.rel_y}",
            "-compose",
            "Over",
            "-composite",
            str(logo_png),
            "-geometry",
            f"+{logo_x}+{logo_y}",
            "-compose",
            "Over",
            "-composite",
            str(text_png),
            "-geometry",
            f"+{text_x}+{text_y}",
            "-compose",
            "Over",
            "-composite",
            str(banner_png),
        ],
        check=True,
    )
    png_to_lossless_webp(banner_png, out_banner)
