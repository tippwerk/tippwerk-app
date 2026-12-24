#!/usr/bin/env python3
"""Draws the Tippwerk app icon (one keycap with a "T" and an orange dot) as SVG and renders the
dark (also used in light mode) and tinted 1024 px variants into App/Assets.xcassets with rsvg-convert.

    python3 scripts/make_app_icon.py [--out DIR]   (DIR: only write PNGs/SVGs there, for previews)

Geometry: the keycap sits in the optical centre with the same margin on the left, right and top;
its front edge (the darker band) adds to the bottom, so the cap as a whole is centred. The "T" is
centred on the cap's top face and drawn as strokes (no font needed); the dot sits in the face's
top-right corner, as far from both edges as the T bar is from the top.
"""
from __future__ import annotations

import argparse
import shutil
import subprocess
import tempfile
from pathlib import Path

S = 1024
# keycap: body (with front edge) and top face
CAP_W = 600
CAP_H = 600
CAP_X = (S - CAP_W) / 2
CAP_Y = (S - CAP_H) / 2
CAP_R = 132
EDGE = 44                     # visible front edge below the face
SIDE = 18                     # face inset left/right/top
FACE_X, FACE_Y = CAP_X + SIDE, CAP_Y + SIDE * 0.6
FACE_W, FACE_H = CAP_W - 2 * SIDE, CAP_H - SIDE * 0.6 - EDGE
FACE_R = CAP_R - SIDE
# "T", centred on the face (slightly above the geometric centre, which reads as centred)
STROKE = 62
T_W = 248
T_H = 262
T_CX = FACE_X + FACE_W / 2
T_TOP = FACE_Y + (FACE_H - T_H) / 2 + 4
DOT_R = 30
DOT_INSET = 100              # dot centre from the face's top and right edge, clear of the corner

PALETTES = {
    # background top/bottom, cap body, face top/bottom, T, dot
    "dark": dict(bg1="#474c53", bg2="#2a2e33", body="#17191c", face1="#3a3f45", face2="#2c3035",
                 t="#eceff2", dot="#ff6a2b"),
    "light": dict(bg1="#f4f5f7", bg2="#d9dde2", body="#b9bfc6", face1="#ffffff", face2="#eef0f3",
                  t="#1b1e21", dot="#ff6a2b"),
    "tinted": dict(bg1="#000000", bg2="#000000", body="#3a3a3a", face1="#8a8a8a", face2="#707070",
                   t="#ffffff", dot="#ffffff"),
}


def svg(p: dict) -> str:
    bar_y = T_TOP + STROKE / 2
    dot_cx = FACE_X + FACE_W - DOT_INSET
    dot_cy = FACE_Y + DOT_INSET
    return f"""<svg xmlns="http://www.w3.org/2000/svg" width="{S}" height="{S}" viewBox="0 0 {S} {S}">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="{p['bg1']}"/><stop offset="1" stop-color="{p['bg2']}"/>
    </linearGradient>
    <linearGradient id="face" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="{p['face1']}"/><stop offset="1" stop-color="{p['face2']}"/>
    </linearGradient>
  </defs>
  <rect width="{S}" height="{S}" fill="url(#bg)"/>
  <rect x="{CAP_X}" y="{CAP_Y + 14}" width="{CAP_W}" height="{CAP_H}" rx="{CAP_R}" fill="#000" opacity="0.28"/>
  <rect x="{CAP_X}" y="{CAP_Y}" width="{CAP_W}" height="{CAP_H}" rx="{CAP_R}" fill="{p['body']}"/>
  <rect x="{FACE_X}" y="{FACE_Y}" width="{FACE_W}" height="{FACE_H}" rx="{FACE_R}" fill="url(#face)"/>
  <g stroke="{p['t']}" stroke-width="{STROKE}" stroke-linecap="round" fill="none">
    <path d="M{T_CX - T_W / 2 + STROKE / 2} {bar_y}H{T_CX + T_W / 2 - STROKE / 2}"/>
    <path d="M{T_CX} {bar_y}V{T_TOP + T_H - STROKE / 2}"/>
  </g>
  <circle cx="{dot_cx}" cy="{dot_cy}" r="{DOT_R}" fill="{p['dot']}"/>
</svg>
"""


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out")
    a = ap.parse_args()
    root = Path(__file__).resolve().parent.parent
    icons = root / "App/Assets.xcassets/AppIcon.appiconset"
    out = Path(a.out) if a.out else None
    with tempfile.TemporaryDirectory() as tmp:
        for name, p in PALETTES.items():
            src = Path(tmp) / f"{name}.svg"
            src.write_text(svg(p))
            png = Path(tmp) / f"{name}.png"
            subprocess.run(["rsvg-convert", "-w", str(S), "-h", str(S), "-o", str(png), str(src)], check=True)
            if out:
                out.mkdir(parents=True, exist_ok=True)
                shutil.copy(src, out / src.name)
                shutil.copy(png, out / png.name)
                continue
            if name == "light":
                continue  # kept for previews (--out); the app uses the dark icon in light mode too
            if name == "dark":
                shutil.copy(png, icons / "AppIcon.png")
                shutil.copy(png, root / "App/Assets.xcassets/AppIconImage.imageset/AppIconImage.png")
            shutil.copy(png, icons / {"dark": "AppIcon-dark.png", "tinted": "AppIcon-tinted.png"}[name])
    print("written to", out or icons)


if __name__ == "__main__":
    main()
