#!/usr/bin/env python3
"""Draws Handsfree's AppIcon.icns: the round mark with three sound bars on a
soft grey tile. Needs Pillow (`python app/scripts/make_icon.py [out.icns]`)."""

import sys

from PIL import Image, ImageDraw

S = 1024
SCALE = 4  # drawn larger, then scaled down for smooth edges


def icon() -> Image.Image:
    n = S * SCALE
    img = Image.new("RGBA", (n, n), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)

    def box(x0, y0, x1, y1):
        return [round(v * n) for v in (x0, y0, x1, y1)]

    d.rounded_rectangle(box(0.098, 0.098, 0.902, 0.902), radius=round(0.18 * n), fill=(245, 245, 245, 255))
    d.ellipse(box(0.22, 0.22, 0.78, 0.78), fill=(17, 17, 17, 255))
    size, width = 0.56, 0.056
    for x, height in ((-0.098, 0.32), (0, 0.58), (0.098, 0.45)):
        h = size * height
        d.rounded_rectangle(
            box(0.5 + x - width / 2, 0.5 - h / 2, 0.5 + x + width / 2, 0.5 + h / 2),
            radius=round(width / 2 * n),
            fill=(255, 255, 255, 255),
        )
    return img.resize((S, S), Image.LANCZOS)


if __name__ == "__main__":
    out = sys.argv[1] if len(sys.argv) > 1 else "app/Resources/AppIcon.icns"
    icon().save(out)
