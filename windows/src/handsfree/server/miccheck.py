"""The microphone check: how loud you are from where you sit, and whether
Live would hear you there.

The sound runs through the very code Live hears with (live/local_omni.py),
on this computer. Nothing is transcribed, kept or sent anywhere: a turn that
is cut out is only counted.
"""

from __future__ import annotations

from ..config import split_spec

EVERY_MS = 200
MOST_MS = 60_000  # it ends by itself


class MicCheck:
    def __init__(self, session):
        self.s = session
        self._ear = None
        self._ms = self._since = 0.0
        self._level = 0.0
        self._voice = False
        # From the app's "on" to its "off" its sound is for this alone: none of
        # it may be left over in what is said next with the talk keys.
        self.takes = False

    async def start(self) -> None:
        s = self.s
        self.takes = s.live is None and not s.meetings.on
        if s.live is not None or s.meetings.on:
            return await self._say(False, "Turn off Live and meeting notes first, then check again.")
        from ..live.local_omni import VENDOR, ear

        self._ear = ear(s.cfg)
        self._ms = self._since = self._level = 0.0
        self._voice = False
        # Google's and OpenAI's Live get all of the sound and decide themselves.
        own = split_spec(s.cfg.live_provider or "")[0] != VENDOR
        await self._say(True, "service" if own else "")

    async def stop(self) -> None:
        """The app closed it."""
        self.takes = False
        await self._end()

    async def _end(self) -> None:
        if self._ear is not None:
            self._ear = None
            await self._say(False)

    async def feed(self, pcm: bytes) -> None:
        ear = self._ear
        if ear is None:
            return
        await ear.send_audio(pcm, 24_000)
        if self._ear is not ear:
            return
        ms = len(pcm) / 2 / 24
        self._ms += ms
        self._since += ms
        self._level = max(self._level, ear._level)
        self._voice = self._voice or (ear.hearing.voice if ear.hearing is not None else ear._speaking)
        if self._ms >= MOST_MS:
            return await self._end()
        if self._since >= EVERY_MS:
            await self._say(True)
            self._since = self._level = 0.0
            self._voice = False

    async def _say(self, on: bool, note: str = "") -> None:
        ear = self._ear
        h = ear.hearing if ear is not None else None
        heard = ""
        if ear is not None:
            heard = "yes" if ear._speaking else "name" if ear._low is not None and ear._low.open else ""
        await self.s.emit(
            "mic.level",
            on=on,
            level=round(self._level, 4),
            needed=round(ear._needed, 4) if ear is not None else 0.0,
            voice=self._voice,
            heard=heard,
            detector=h is not None,
            mode=h.mode if h is not None else "",
            note=note,
        )
