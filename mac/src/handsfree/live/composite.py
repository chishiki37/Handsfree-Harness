"""The one picture a full-duplex model gets each second: the active window and,
beside it, a close-up of where things are happening.

A duplex model takes exactly one frame a second and sees it small (a 720p frame
is about 66 visual tokens on MiniCPM-o 5.5), so small text is lost. Both views
therefore share that frame, always in the same places:

    +---------------------------+----------------+
    |                           |                |
    |       active window       |    close-up    |
    |   (outline: the close-up) |  (at full size)|
    +---------------------------+----------------+

The close-up follows the cursor when it moved, else the last change on screen,
else it stays where it was. Nothing here decides where to click: targets are
found on a fresh frame by live/resolve.py, never from this picture.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from io import BytesIO

from PIL import Image, ImageDraw

from ..types import Frame

WIDTH, HEIGHT = 1344, 840
WINDOW_W = 848  # the left part; the close-up has the rest
GAP = 8
CLOSE_W, CLOSE_H = WIDTH - WINDOW_W - GAP, HEIGHT
ZOOM = 1.25  # the close-up shows this many picture pixels per screen pixel
INK = (255, 64, 64)
PAPER = (16, 16, 16)
QUALITY = 82

Box = tuple[int, int, int, int]  # x, y, w, h in frame pixels


@dataclass
class View:
    """What the agent knows about the screen now."""

    frame: Frame | None  # None: nothing may be shown (held back, or nothing yet)
    windows: list = field(default_factory=list)  # the front app's windows, [x, y, w, h]
    pointer: tuple[int, int] | None = None
    changed: Box | None = None


def _clip(box, w: int, h: int) -> Box | None:
    try:
        x, y, bw, bh = (int(v) for v in box)
    except (TypeError, ValueError):
        return None
    x0, y0, x1, y1 = max(0, x), max(0, y), min(w, x + bw), min(h, y + bh)
    return (x0, y0, x1 - x0, y1 - y0) if x1 - x0 >= 40 and y1 - y0 >= 40 else None


def active_window(windows, pointer, w: int, h: int) -> Box:
    """The window to show: the one under the cursor, else the largest, else the screen."""
    boxes = [b for b in (_clip(r, w, h) for r in windows or []) if b]
    if not boxes:
        return 0, 0, w, h
    if pointer is not None:
        px, py = pointer
        under = [b for b in boxes if b[0] <= px < b[0] + b[2] and b[1] <= py < b[1] + b[3]]
        if under:
            return max(under, key=lambda b: b[2] * b[3])
    return max(boxes, key=lambda b: b[2] * b[3])


def close_up(center: tuple[int, int], window: Box) -> Box:
    """The part of `window` around `center`, kept inside it."""
    x, y, w, h = window
    cw, ch = min(w, round(CLOSE_W / ZOOM)), min(h, round(CLOSE_H / ZOOM))
    cx = min(max(center[0] - cw // 2, x), x + w - cw)
    cy = min(max(center[1] - ch // 2, y), y + h - ch)
    return cx, cy, cw, ch


class Composer:
    """Makes the picture, and remembers where the close-up was."""

    def __init__(self) -> None:
        self._pointer: tuple[int, int] | None = None
        self._center: tuple[int, int] | None = None

    def forget(self) -> None:
        self._pointer = self._center = None

    def _where(self, view: View, window: Box) -> tuple[int, int]:
        x, y, w, h = window

        def inside(p) -> bool:
            return p is not None and x <= p[0] < x + w and y <= p[1] < y + h

        moved = view.pointer != self._pointer
        self._pointer = view.pointer
        if moved and inside(view.pointer):
            self._center = view.pointer
        elif view.changed is not None:
            cx, cy, cw, ch = view.changed
            mid = (cx + cw // 2, cy + ch // 2)
            # A change over most of the window says nothing about where to look.
            if inside(mid) and cw * ch < 0.5 * w * h:
                self._center = mid
        if not inside(self._center):
            self._center = view.pointer if inside(view.pointer) else (x + w // 2, y + h // 2)
        return self._center

    def make(self, view: View) -> bytes:
        """The picture as a JPEG. Raises when the frame cannot be read."""
        frame = view.frame
        if frame is None:
            return blank()
        with Image.open(BytesIO(frame.jpeg)) as im:
            screen = im.convert("RGB")
        w, h = screen.size
        window = active_window(view.windows, view.pointer, w, h)
        close = close_up(self._where(view, window), window)
        out = Image.new("RGB", (WIDTH, HEIGHT), PAPER)
        scale, left = _paste(out, screen, window, (0, 0, WINDOW_W, HEIGHT), grow=1.0)
        near, right = _paste(out, screen, close, (WINDOW_W + GAP, 0, CLOSE_W, CLOSE_H), grow=ZOOM)
        draw = ImageDraw.Draw(out)
        x0 = left[0] + (close[0] - window[0]) * scale
        y0 = left[1] + (close[1] - window[1]) * scale
        draw.rectangle((x0, y0, x0 + close[2] * scale - 1, y0 + close[3] * scale - 1), outline=INK, width=2)
        if view.pointer is not None:
            px, py = view.pointer
            for (bx, by, bw, bh), s, at in ((window, scale, left), (close, near, right)):
                if bx <= px < bx + bw and by <= py < by + bh:
                    _cross(draw, at[0] + (px - bx) * s, at[1] + (py - by) * s)
        return _jpeg(out)


def _paste(out: Image.Image, screen: Image.Image, part: Box, into: Box, *, grow: float):
    x, y, w, h = part
    ix, iy, iw, ih = into
    s = min(iw / w, ih / h, grow)
    size = max(1, round(w * s)), max(1, round(h * s))
    at = ix + (iw - size[0]) // 2, iy + (ih - size[1]) // 2
    out.paste(screen.crop((x, y, x + w, y + h)).resize(size, Image.Resampling.LANCZOS), at)
    return s, at


def _cross(draw: ImageDraw.ImageDraw, x: float, y: float, r: int = 9) -> None:
    draw.line((x - r, y, x + r, y), fill=INK, width=2)
    draw.line((x, y - r, x, y + r), fill=INK, width=2)


def _jpeg(im: Image.Image) -> bytes:
    buf = BytesIO()
    im.save(buf, "JPEG", quality=QUALITY)
    return buf.getvalue()


_BLANK: bytes | None = None


def blank() -> bytes:
    """What goes out while the screen may not be shown: the beat still has a picture."""
    global _BLANK
    if _BLANK is None:
        _BLANK = _jpeg(Image.new("RGB", (WIDTH, HEIGHT), PAPER))
    return _BLANK
