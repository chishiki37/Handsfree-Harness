"""Has an answer on the screen stopped growing?

One rectangle around everything that changed cannot tell: a blinking caret in
one corner and a moving dot in another make one as large as the window. Waiting
for that to be still took 150 seconds after the first message, with the answer
long there or not (30 December 2026). So the picture is compared in small
cells, and the few that change all the time are an animation, not an answer.
"""

from __future__ import annotations

from collections import Counter, deque
from io import BytesIO

from PIL import Image

COLS, ROWS = 64, 40
CELL_DIFF = 5  # of 255, the mean of a cell
FEW = 2  # cells: a caret
STEADY = 3  # of the last six looks: it moves by itself
STEADY_SHARE = 0.05  # more of the picture than this is no small animation


class Watcher:
    def __init__(self) -> None:
        self._last: bytes | None = None
        self._size = (0, 0)
        self._recent: deque[set[int]] = deque(maxlen=6)
        self.animated = False  # something small keeps moving, such as "Thinking ..."

    def look(self, jpeg: bytes) -> bool:
        """True when something new is on the picture since the last look."""
        try:
            with Image.open(BytesIO(jpeg)) as im:
                size = im.size
                im.draft("L", (COLS * 4, ROWS * 4))
                cells = im.convert("L").resize((COLS, ROWS), Image.Resampling.BOX).tobytes()
        except Exception:
            return False
        last, self._last = self._last, cells
        if last is None or size != self._size:
            self._size = size
            return False
        changed = {i for i, (a, b) in enumerate(zip(last, cells)) if abs(a - b) >= CELL_DIFF}
        self._recent.append(changed)
        often = Counter(i for seen in self._recent for i in seen)
        steady = {i for i, n in often.items() if n >= STEADY}
        if len(steady) > STEADY_SHARE * COLS * ROWS:
            steady = set()  # a page that scrolls while it is written
        self.animated = len(steady) > FEW
        return len(changed - steady) > FEW
