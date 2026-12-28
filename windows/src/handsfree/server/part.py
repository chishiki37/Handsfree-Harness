"""The part of the screen the user selected for their next question.

    part.set (where it is) + a picture (media kind 6) -> kept until the next
    request, typed or spoken, takes it -> part.used
    part.clear -> dropped

The picture is the app's own, sharper than a screenshot, with password fields
blacked out like every frame. It goes with one request and is written nowhere.
"""

from __future__ import annotations

import asyncio
import time
from io import BytesIO

from ..types import Frame

PICTURE = 6  # media kind
TTL_S = 300.0  # a selection forgotten for this long belongs to no question
MAX_BYTES = 4_000_000


def _jpeg_size(payload: bytes) -> tuple[int, int]:
    from PIL import Image

    if len(payload) > MAX_BYTES:
        raise ValueError("invalid picture")
    try:
        with Image.open(BytesIO(payload)) as im:
            if im.format != "JPEG" or im.width * im.height > 16_000_000:
                raise ValueError("invalid picture")
            return im.size
    except (OSError, SyntaxError):
        raise ValueError("invalid picture") from None


def told(box: list[int] | None) -> str:
    """What the model is told beside the picture (the frame's meta "told")."""
    where = f" It is at {tuple(box)} (left, top, right, bottom) in the screenshot." if box else ""
    return (
        "The user selected a part of the screen for this request: the extra picture shows it up close."
        f"{where} Words like this, here or it mean that part."
    )


class SelectedPart:
    def __init__(self, session):
        self.s = session
        self._waiting = False
        self._box: list[int] | None = None
        self._frame: Frame | None = None
        self._until = 0.0
        self._sending: asyncio.Future | None = None

    def set(self, d: dict) -> None:
        box = d.get("box")
        if box is not None:
            whole = isinstance(box, list) and len(box) == 4 and all(type(v) is int and 0 <= v <= 20_000 for v in box)
            if not whole or box[2] <= box[0] or box[3] <= box[1]:
                raise ValueError("invalid box")
        self._waiting, self._box, self._frame = True, box, None

    def clear(self) -> None:
        self._waiting, self._box, self._frame = False, None, None

    def media(self, payload: bytes) -> None:
        if not self._waiting:
            return  # cleared before its picture came
        width, height = _jpeg_size(payload)
        self._waiting = False
        frame = Frame(
            jpeg=payload,
            width=width,
            height=height,
            t=self.s.clock.now(),
            label=f"the part the user selected {tuple(self._box) if self._box else ''}".strip(),
            meta={"part": True, "told": told(self._box)},
        )
        self._until = time.monotonic() + TTL_S
        live = getattr(self.s, "live", None)
        if live is not None and not hasattr(live.backend, "part"):
            # A Live model that keeps the conversation on its side takes pictures as they come.
            self._sending = asyncio.ensure_future(live.backend.send_frame(frame, frame.meta["told"]))
        self._frame = frame

    @property
    def there(self) -> bool:
        return self._frame is not None and time.monotonic() < self._until

    def take(self) -> Frame | None:
        """The picture, once: the request that asks for it is the one it was selected for."""
        frame = self._frame if self.there else None
        if frame is not None or self._frame is not None:
            self.clear()
        return frame

    async def taken(self) -> Frame | None:
        """`take`, and the app is told, so it stops marking the part."""
        frame = self.take()
        if frame is not None:
            await self.s.emit("part.used")
        return frame
