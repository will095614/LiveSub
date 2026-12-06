#!/usr/bin/env python3
"""Programmatically generate the LiveSub iOS AppIcon asset set.

Design motif (no text):
- Rich cobalt-to-ocean-teal gradient backdrop with soft ambient bloom.
- Upper-left luminous cyan-blue card with three bold rounded audio-wave bars
  representing live broadcast audio capture.
- Overlapping lower-right crisp white floating PiP subtitle card with bold
  two-line abstract caption bars (muted upper source bar + vivid translated
  primary bar with a cyan live-streaming accent pill).

Outputs opaque 8-bit RGB PNGs (required by Apple actool / App Store / SideStore)
for all required iPhone, iPad, and ios-marketing slots plus Contents.json.
Uses Python standard library only (zero third-party dependencies).
"""

from __future__ import annotations

import json
import math
import os
import struct
import zlib
from pathlib import Path
from typing import Iterable, Tuple

# Full iPhone + iPad + marketing icon manifest (TARGETED_DEVICE_FAMILY = "1,2")
ICON_SLOTS = [
    # iPhone
    {"idiom": "iphone", "size": "20x20", "scale": "2x", "pixels": 40, "filename": "AppIcon-iphone-20@2x.png"},
    {"idiom": "iphone", "size": "20x20", "scale": "3x", "pixels": 60, "filename": "AppIcon-iphone-20@3x.png"},
    {"idiom": "iphone", "size": "29x29", "scale": "2x", "pixels": 58, "filename": "AppIcon-iphone-29@2x.png"},
    {"idiom": "iphone", "size": "29x29", "scale": "3x", "pixels": 87, "filename": "AppIcon-iphone-29@3x.png"},
    {"idiom": "iphone", "size": "40x40", "scale": "2x", "pixels": 80, "filename": "AppIcon-iphone-40@2x.png"},
    {"idiom": "iphone", "size": "40x40", "scale": "3x", "pixels": 120, "filename": "AppIcon-iphone-40@3x.png"},
    {"idiom": "iphone", "size": "60x60", "scale": "2x", "pixels": 120, "filename": "AppIcon-iphone-60@2x.png"},
    {"idiom": "iphone", "size": "60x60", "scale": "3x", "pixels": 180, "filename": "AppIcon-iphone-60@3x.png"},
    # iPad
    {"idiom": "ipad", "size": "20x20", "scale": "1x", "pixels": 20, "filename": "AppIcon-ipad-20@1x.png"},
    {"idiom": "ipad", "size": "20x20", "scale": "2x", "pixels": 40, "filename": "AppIcon-ipad-20@2x.png"},
    {"idiom": "ipad", "size": "29x29", "scale": "1x", "pixels": 29, "filename": "AppIcon-ipad-29@1x.png"},
    {"idiom": "ipad", "size": "29x29", "scale": "2x", "pixels": 58, "filename": "AppIcon-ipad-29@2x.png"},
    {"idiom": "ipad", "size": "40x40", "scale": "1x", "pixels": 40, "filename": "AppIcon-ipad-40@1x.png"},
    {"idiom": "ipad", "size": "40x40", "scale": "2x", "pixels": 80, "filename": "AppIcon-ipad-40@2x.png"},
    {"idiom": "ipad", "size": "76x76", "scale": "1x", "pixels": 76, "filename": "AppIcon-ipad-76@1x.png"},
    {"idiom": "ipad", "size": "76x76", "scale": "2x", "pixels": 152, "filename": "AppIcon-ipad-76@2x.png"},
    {"idiom": "ipad", "size": "83.5x83.5", "scale": "2x", "pixels": 167, "filename": "AppIcon-ipad-83.5@2x.png"},
    # App Store / Master
    {"idiom": "ios-marketing", "size": "1024x1024", "scale": "1x", "pixels": 1024, "filename": "AppIcon-1024.png"},
]


def _clamp01(v: float) -> float:
    if v <= 0.0:
        return 0.0
    if v >= 1.0:
        return 1.0
    return v


def _smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = _clamp01((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def _sd_round_box(px: float, py: float, cx: float, cy: float, hw: float, hh: float, r: float) -> float:
    """Signed distance to an axis-aligned rounded rectangle."""
    qx = abs(px - cx) - (hw - r)
    qy = abs(py - cy) - (hh - r)
    ox = qx if qx > 0.0 else 0.0
    oy = qy if qy > 0.0 else 0.0
    outside = math.hypot(ox, oy)
    inside = min(max(qx, qy), 0.0)
    return outside + inside - r


def _blend(
    br: float, bg: float, bb: float,
    fr: float, fg: float, fb: float,
    alpha: float,
) -> Tuple[float, float, float]:
    inv = 1.0 - alpha
    return (br * inv + fr * alpha, bg * inv + fg * alpha, bb * inv + fb * alpha)


def render_icon(size: int) -> bytearray:
    """Render an opaque RGB buffer (3 * size * size bytes) using analytic SDF anti-aliasing."""
    buf = bytearray(size * size * 3)
    inv_size = 1.0 / size
    aa = max(1.15 * inv_size, 0.0012)
    half_aa = 0.5 * aa

    # Card 1 (back-left): live audio card
    c1_cx, c1_cy = 0.382, 0.352
    c1_hw, c1_hh, c1_r = 0.242, 0.192, 0.090

    # Audio wave pills inside Card 1 (centered nicely above Card 2's top edge)
    waves = (
        (0.280, 0.314, 0.029, 0.056, 0.029),  # left bar
        (0.376, 0.314, 0.029, 0.092, 0.029),  # center tallest bar
        (0.472, 0.314, 0.029, 0.070, 0.029),  # right bar
    )

    # Card 2 (front-right): floating PiP translated subtitle card
    c2_cx, c2_cy = 0.592, 0.644
    c2_hw, c2_hh, c2_r = 0.272, 0.184, 0.090

    # Subtitle caption pills inside Card 2 (Row 1 = source/original, Row 2 = primary translation)
    # Row 1 (upper, soft cool slate-blue)
    r1_a = (0.512, 0.584, 0.124, 0.031, 0.031)  # x: 0.388 .. 0.636
    r1_b = (0.730, 0.584, 0.062, 0.031, 0.031)  # x: 0.668 .. 0.792

    # Row 2 (lower, bold deep royal blue + vibrant cyan live accent pill)
    r2_a = (0.536, 0.700, 0.148, 0.033, 0.033)  # x: 0.388 .. 0.684
    r2_b = (0.754, 0.700, 0.038, 0.033, 0.033)  # x: 0.716 .. 0.792

    # Subtle PiP corner live indicator badge on top-right of Card 1 (small luminous ring/dot)
    # Kept clean & minimal: omit tiny dots that muddy at 20px; rely on strong silhouettes!

    # Precompute constants for tight inner loop
    hypot = math.hypot
    exp = math.exp
    clamp01 = _clamp01
    smoothstep = _smoothstep
    sd_box = _sd_round_box

    idx = 0
    for y in range(size):
        py = (y + 0.5) * inv_size
        # Vertical background term
        for x in range(size):
            px = (x + 0.5) * inv_size

            # 1. Background: diagonal deep cobalt -> rich midnight indigo -> ocean teal
            t_diag = clamp01(0.55 * px + 0.45 * py)
            # Interpolate (26, 56, 152) -> (15, 34, 98) -> (12, 78, 114)
            if t_diag < 0.5:
                u = t_diag * 2.0
                r = 26.0 + (15.0 - 26.0) * u
                g = 56.0 + (34.0 - 56.0) * u
                b = 152.0 + (98.0 - 152.0) * u
            else:
                u = (t_diag - 0.5) * 2.0
                r = 15.0 + (12.0 - 15.0) * u
                g = 34.0 + (78.0 - 34.0) * u
                b = 98.0 + (114.0 - 98.0) * u

            # Soft ambient radial blooms for studio depth
            d_glow1 = hypot(px - 0.34, py - 0.30)
            if d_glow1 < 0.72:
                gw = (1.0 - d_glow1 / 0.72)
                gw = gw * gw * 0.34
                r, g, b = _blend(r, g, b, 56.0, 178.0, 255.0, gw)

            d_glow2 = hypot(px - 0.74, py - 0.74)
            if d_glow2 < 0.65:
                gw = (1.0 - d_glow2 / 0.65)
                gw = gw * gw * 0.24
                r, g, b = _blend(r, g, b, 20.0, 184.0, 212.0, gw)

            # Subtle vignette toward outer corners
            d_center = hypot(px - 0.5, py - 0.5)
            vig = smoothstep(0.38, 0.80, d_center) * 0.20
            if vig > 0.0:
                r, g, b = _blend(r, g, b, 6.0, 14.0, 42.0, vig)

            # 2. Card 1 shadow (smooth Gaussian falloff, zero cutoff halo)
            d1_sh = sd_box(px, py, c1_cx, c1_cy + 0.026, c1_hw, c1_hh, c1_r)
            if d1_sh < 0.16:
                if d1_sh <= 0.0:
                    sh_a = 0.38
                else:
                    t_sh = d1_sh / 0.040
                    fade = smoothstep(0.16, 0.06, d1_sh)
                    sh_a = 0.38 * exp(-0.5 * t_sh * t_sh) * fade
                if sh_a > 0.001:
                    r, g, b = _blend(r, g, b, 4.0, 10.0, 32.0, sh_a)

            # 3. Card 1 body (luminous cyan -> electric blue gradient)
            d1 = sd_box(px, py, c1_cx, c1_cy, c1_hw, c1_hh, c1_r)
            if d1 < half_aa:
                cov1 = smoothstep(half_aa, -half_aa, d1)
                # Local gradient inside Card 1
                u1 = clamp01((px - (c1_cx - c1_hw)) / (2.0 * c1_hw))
                v1 = clamp01((py - (c1_cy - c1_hh)) / (2.0 * c1_hh))
                t1 = clamp01(0.45 * u1 + 0.55 * v1)
                # Top-left bright aqua-cyan (56, 224, 248) -> bottom-right vivid royal blue (40, 114, 248)
                c1_r_col = 56.0 + (40.0 - 56.0) * t1
                c1_g_col = 224.0 + (114.0 - 224.0) * t1
                c1_b_col = 248.0 + (248.0 - 248.0) * t1

                # Subtle inner top glass highlight along upper rim
                if d1 > -0.016:
                    rim = (1.0 - smoothstep(-0.016, -0.002, d1))
                    # Stronger near top edge
                    top_bias = clamp01(1.1 - v1 * 1.4)
                    rim_a = (1.0 - rim) * 0.28 * top_bias
                    c1_r_col, c1_g_col, c1_b_col = _blend(c1_r_col, c1_g_col, c1_b_col, 255.0, 255.0, 255.0, rim_a)

                # Three white audio-wave pills inside Card 1
                for wcx, wcy, whw, whh, wr in waves:
                    dw = sd_box(px, py, wcx, wcy, whw, whh, wr)
                    if dw < half_aa:
                        wcov = smoothstep(half_aa, -half_aa, dw) * 0.96
                        c1_r_col, c1_g_col, c1_b_col = _blend(
                            c1_r_col, c1_g_col, c1_b_col, 255.0, 255.0, 255.0, wcov
                        )

                r, g, b = _blend(r, g, b, c1_r_col, c1_g_col, c1_b_col, cov1)

            # 4. Card 2 shadow (smooth Gaussian elevation over Card 1 + backdrop)
            d2_sh = sd_box(px, py, c2_cx, c2_cy + 0.028, c2_hw, c2_hh, c2_r)
            if d2_sh < 0.16:
                if d2_sh <= 0.0:
                    sh2_a = 0.44
                else:
                    t_sh2 = d2_sh / 0.038
                    fade2 = smoothstep(0.16, 0.06, d2_sh)
                    sh2_a = 0.44 * exp(-0.5 * t_sh2 * t_sh2) * fade2
                if sh2_a > 0.001:
                    r, g, b = _blend(r, g, b, 3.0, 10.0, 32.0, sh2_a)

            # 5. Card 2 body (crisp elevated white-to-ice PiP subtitle card)
            d2 = sd_box(px, py, c2_cx, c2_cy, c2_hw, c2_hh, c2_r)
            if d2 < half_aa:
                cov2 = smoothstep(half_aa, -half_aa, d2)
                v2 = clamp01((py - (c2_cy - c2_hh)) / (2.0 * c2_hh))
                # Pure crisp white top (255, 255, 255) -> soft cool ice bottom (236, 244, 255)
                c2_r_col = 255.0 + (236.0 - 255.0) * v2
                c2_g_col = 255.0 + (244.0 - 255.0) * v2
                c2_b_col = 255.0

                # Row 1 caption pills (soft cool slate-indigo: original caption)
                for cx, cy, hw, hh, cr in (r1_a, r1_b):
                    dp = sd_box(px, py, cx, cy, hw, hh, cr)
                    if dp < half_aa:
                        pcov = smoothstep(half_aa, -half_aa, dp)
                        c2_r_col, c2_g_col, c2_b_col = _blend(
                            c2_r_col, c2_g_col, c2_b_col, 146.0, 168.0, 204.0, pcov
                        )

                # Row 2 primary translated caption bar (bold deep cobalt-indigo)
                dp = sd_box(px, py, *r2_a)
                if dp < half_aa:
                    pcov = smoothstep(half_aa, -half_aa, dp)
                    u_bar = clamp01((px - (r2_a[0] - r2_a[2])) / (2.0 * r2_a[2]))
                    br_col = 26.0 + (34.0 - 26.0) * u_bar
                    bg_col = 54.0 + (98.0 - 54.0) * u_bar
                    bb_col = 148.0 + (214.0 - 148.0) * u_bar
                    c2_r_col, c2_g_col, c2_b_col = _blend(
                        c2_r_col, c2_g_col, c2_b_col, br_col, bg_col, bb_col, pcov
                    )

                # Row 2 live streaming accent pill (vibrant cyan-sky)
                dp = sd_box(px, py, *r2_b)
                if dp < half_aa:
                    pcov = smoothstep(half_aa, -half_aa, dp)
                    c2_r_col, c2_g_col, c2_b_col = _blend(
                        c2_r_col, c2_g_col, c2_b_col, 14.0, 165.0, 233.0, pcov
                    )

                r, g, b = _blend(r, g, b, c2_r_col, c2_g_col, c2_b_col, cov2)

            buf[idx] = int(r + 0.5) if r < 255.0 else 255
            buf[idx + 1] = int(g + 0.5) if g < 255.0 else 255
            buf[idx + 2] = int(b + 0.5) if b < 255.0 else 255
            idx += 3

    return buf


def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def write_rgb_png(path: Path, width: int, height: int, rgb: bytes | bytearray) -> None:
    """Write an opaque 8-bit RGB PNG file with optimal zlib compression."""
    stride = width * 3
    raw = bytearray((stride + 1) * height)
    # Use Sub filter (1) on each scanline for smaller PNG sizes on smooth gradients
    for y in range(height):
        row_start = y * stride
        out_start = y * (stride + 1)
        raw[out_start] = 1  # Filter type 1: Sub
        row = rgb[row_start : row_start + stride]
        raw[out_start + 1 : out_start + 4] = row[0:3]
        for i in range(3, stride):
            raw[out_start + 1 + i] = (row[i] - row[i - 3]) & 0xFF

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)  # 8-bit RGB (no alpha)
    idat = zlib.compress(bytes(raw), level=9)
    png = b"\x89PNG\r\n\x1a\n" + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", idat) + _png_chunk(b"IEND", b"")
    path.write_bytes(png)


def generate_asset_catalog(
    assets_dir: Path,
    rendered_by_size: dict[int, bytearray],
) -> None:
    assets_dir.mkdir(parents=True, exist_ok=True)
    catalog_contents = {
        "info": {
            "author": "xcode",
            "version": 1,
        }
    }
    (assets_dir / "Contents.json").write_text(
        json.dumps(catalog_contents, indent=2) + "\n",
        encoding="utf-8",
    )

    appiconset_dir = assets_dir / "AppIcon.appiconset"
    appiconset_dir.mkdir(parents=True, exist_ok=True)

    # Remove stale PNGs not in ICON_SLOTS
    expected_files = {slot["filename"] for slot in ICON_SLOTS}
    for existing in appiconset_dir.glob("*.png"):
        if existing.name not in expected_files:
            existing.unlink()

    contents_images = []

    for slot in ICON_SLOTS:
        px = slot["pixels"]
        if px not in rendered_by_size:
            rendered_by_size[px] = render_icon(px)
        out_path = appiconset_dir / slot["filename"]
        write_rgb_png(out_path, px, px, rendered_by_size[px])
        contents_images.append(
            {
                "filename": slot["filename"],
                "idiom": slot["idiom"],
                "scale": slot["scale"],
                "size": slot["size"],
            }
        )

    contents = {
        "images": contents_images,
        "info": {
            "author": "xcode",
            "version": 1,
        },
    }
    (appiconset_dir / "Contents.json").write_text(
        json.dumps(contents, indent=2) + "\n",
        encoding="utf-8",
    )


def main() -> None:
    repo_root = Path(__file__).resolve().parent.parent
    targets = [
        repo_root / "LiveSub" / "Assets.xcassets",
        repo_root / "BroadcastExtension" / "Assets.xcassets",
    ]
    rendered_by_size: dict[int, bytearray] = {}
    for assets_dir in targets:
        generate_asset_catalog(assets_dir, rendered_by_size)
        print(f"Generated {len(ICON_SLOTS)} AppIcon PNGs + Contents.json in {assets_dir / 'AppIcon.appiconset'}")


if __name__ == "__main__":
    main()
