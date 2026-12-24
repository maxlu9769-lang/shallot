#!/usr/bin/env python3
"""Renders app/Icon/icon.svg in every theme colour (needs rsvg-convert and Pillow).

The drawing follows Apple's icon guidelines: a plain background, few and large shapes,
no sharp corners and no painted light or depth, because the system adds those itself.

The first theme is the default icon, the others are alternates the user can choose. The
ids must match `Theme` in App/Theme.swift, the colours are its light accents, and the
names must match patch-plist.py.
"""
import io, pathlib, subprocess
from PIL import Image

OUT = pathlib.Path(__file__).resolve().parents[1] / "app/Icon"
THEMES = {"purple": "#7A4FCF", "green": "#4B9929", "blue": "#2F6FDE", "orange": "#D2611C", "pink": "#CB3C75", "graphite": "#525A64"}
SIZES = {"20x20@2x": 40, "29x29@2x": 58, "40x40@2x": 80, "60x60@2x": 120, "60x60@3x": 180, "76x76@2x~ipad": 152, "83.5x83.5@2x~ipad": 167}


def render(source, size, path):
    png = subprocess.run(["rsvg-convert", "-w", str(size), "-h", str(size)], input=source.encode(), capture_output=True, check=True).stdout
    Image.open(io.BytesIO(png)).convert("RGB").save(path, optimize=True)  # icons must not have an alpha channel


drawing = (OUT / "icon.svg").read_text()
default = next(iter(THEMES.values()))
assert default in drawing
for old in OUT.glob("*.png"): old.unlink()
for index, (name, colour) in enumerate(THEMES.items()):
    source = drawing.replace(default, colour)
    prefix = "AppIcon" if index == 0 else f"Icon-{name}-"
    for suffix, size in SIZES.items(): render(source, size, OUT / f"{prefix}{suffix}.png")
    render(source, 320, OUT / f"Preview-{name}.png")
render(drawing, 1024, OUT / "icon-1024.png")
