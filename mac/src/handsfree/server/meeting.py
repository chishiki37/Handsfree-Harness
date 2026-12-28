"""Observer mode in a session: started and stopped by the user's button.

    meeting.start -> notice: "recording" is posted in the meeting's chat
                  -> recording, or tell: it could not be posted, so the user
                     tells people and presses again (meeting.told)
    in the room   -> tell at once: there is no chat to post in
    meeting.stop  -> writing: the notes -> off

Nothing is heard or kept before people have been told. While it runs, the
microphone goes to the notes and not to Live, so what is said in the meeting
never works the Mac.
"""

from __future__ import annotations

import asyncio
import time
from contextlib import suppress

from ..audio.stt import make_stt, voice_stays_local
from ..config import split_spec
from ..meeting import Observer, Record, meeting_spec
from ..providers import get_provider
from ..providers.base import Message
from ..types import Frame

NAME = "Handsfree"
NOTICE = (
    "Hi everyone, I'm using Handsfree to take notes in this meeting: a written transcript with names{slides} "
    "and a summary. No audio is kept. Please say so if you'd rather I didn't."
)
CALLS = ' You can ask it something by saying "Handsfree" first.'
# The model only finds the box. What goes in it is typed by the engine, so
# nothing said in a meeting is ever part of a request that acts.
FIND_CHAT = (
    "In the online meeting window in front ({app}), put the text cursor in the message box of the meeting's own chat. "
    "Open the meeting's chat panel (or the huddle's thread) first if it is closed. Do not type anything and do not "
    "send anything. When the cursor is in the empty message box, you are done."
)
TELL_ROOM = (
    "Say out loud that Handsfree is taking written notes, and tell anyone on a call on this Mac too. "
    "Nothing is recorded until you press Everyone knows."
)
SOUND, PICTURE = 4, 5  # media kinds: what the meeting (or, in the room, this Mac) plays, its window


def _text(value, limit: int) -> str:
    if value is None:
        return ""
    if not isinstance(value, str) or len(value) > limit:
        raise ValueError("invalid meeting text")
    return " ".join(value.split())


class Meetings:
    def __init__(self, session):
        self.s = session
        self.phase = "off"
        self.observer: Observer | None = None
        self.chat = False
        self.app = ""
        self._setup: dict | None = None
        self._task: asyncio.Task | None = None  # the notice, or the notes at the end
        self._posting = asyncio.Lock()

    @property
    def on(self) -> bool:
        """Between start and stop: the microphone belongs to the meeting."""
        return self.phase in ("notice", "tell", "recording")

    async def _go(self, phase: str, note: str = "", folder: str = "") -> None:
        self.phase = phase
        await self.s.emit("meeting.state", phase=phase, note=note, folder=folder)

    # ------------------------------------------------------------ the button
    async def start(self, d: dict) -> None:
        s = self.s
        if self.phase != "off":
            return
        if not s.owner and not s.local:
            raise ValueError("only the app that started this engine can record a meeting")
        room = d.get("room") is True
        self.app = "in the room" if room else _text(d.get("app"), 80) or "the meeting"
        title = _text(d.get("title"), 200) or ("Meeting in the room" if room else f"{self.app} meeting")
        anyone, slides = d.get("who", "anyone") != "me", d.get("slides") is not False and not room
        self.chat = d.get("chat") is True and not room
        spec = meeting_spec(s.cfg)
        if split_spec(s.cfg.stt)[0] == "off":
            return await self._go("off", "Pick a speech model under Settings > Models > Listening first.")
        if split_spec(spec)[0] == "fake":
            return await self._go("off", "Pick a model under Settings > Models > Meetings first.")
        try:
            s.require_key(spec)
            provider, stt = get_provider(spec, s.cfg), make_stt(s.cfg.stt, s.cfg)
        except Exception as exc:
            return await self._go("off", f"The meeting could not start: {exc}"[:200])
        self._setup = dict(title=title, anyone=anyone, slides=slides, provider=provider, stt=stt, room=room)
        if room:
            return await self._go("tell", TELL_ROOM)
        await self._go("notice", "Telling everyone in the chat")
        self._task = asyncio.create_task(self._tell(anyone, slides))

    async def _tell(self, anyone: bool, slides: bool) -> None:
        text = NOTICE.format(slides=", pictures of shared slides" if slides else "") + (CALLS if anyone else "")
        why = await self.post(text)
        if self.phase != "notice":
            return
        if why:
            await self._go(
                "tell", f"The notice could not be posted ({why}). Tell everyone yourself, then press Everyone knows."
            )
        else:
            await self._record()

    async def told(self) -> None:
        """The user says they told everyone."""
        if self.phase == "tell":
            await self._record()

    def _hearing(self, room: bool):
        """The speech detector for the microphone. It listens further only in
        a room where everyone was told, and only when nothing leaves this
        computer; else it only keeps out what is not a voice."""
        from ..audio import hearing

        cfg = self.s.cfg
        return hearing.hearing(
            cfg,
            sound_stays=voice_stays_local(cfg),
            words_stay=room and hearing.model_here(cfg, meeting_spec(cfg)),
            words_known=False,
        )

    async def _record(self) -> None:
        cfg, at = self.s.cfg, self._setup
        provider = at["provider"]

        async def ask(system: str, prompt: str, frames: list[Frame]) -> str:
            out = ""
            messages = [Message("system", system), Message("user", prompt)]
            async for chunk in provider.stream(messages, images=frames, max_tokens=60 if frames else 1500):
                out += chunk
            return out

        try:
            record = Record(cfg.data_dir, at["title"], self.app, now=time.time())
        except OSError as exc:
            return await self._go("off", f"The meeting's folder could not be made ({type(exc).__name__}).")
        self.observer = Observer(
            record,
            stt=at["stt"],
            ask=ask,
            answer=self._answer,
            anyone=at["anyone"],
            slides=at["slides"],
            name=NAME,
            room=at["room"],
            hearing=self._hearing(at["room"]),
        )
        await self._go("recording", folder=str(record.folder))

    async def stop(self, *, write: bool = True) -> None:
        if self.phase in ("off", "writing"):
            if not write and self._task is not None:
                self._task.cancel()  # the app is closing while the notes are written
                await asyncio.gather(self._task, return_exceptions=True)
            return
        observer, self.observer = self.observer, None
        if self._task is not None and not self._task.done():
            self._task.cancel()
            await asyncio.gather(self._task, return_exceptions=True)
        if observer is None:
            return await self._go("off", "Nothing was recorded.")
        if not write:
            self.phase = "off"
            await observer.close(write=False)
            return
        await self._go("writing", "Writing the notes", str(observer.record.folder))
        self._task = asyncio.create_task(self._finish(observer))

    async def _finish(self, observer: Observer) -> None:
        try:
            problem = await observer.close()
        except asyncio.CancelledError:
            with suppress(Exception):
                observer.record.finish(observer.notes, now=time.time())
            raise
        except Exception as exc:
            problem = f"The notes could not be saved ({type(exc).__name__})."
        await self._go("off", problem or "The notes are ready.", str(observer.record.folder))

    async def ask(self, text) -> None:
        text = _text(text, 500)
        if self.observer is None or not text or not self.observer.question(text):
            await self.s.emit("say", text="Handsfree is not taking notes, or is still answering.")

    # ------------------------------------------------------------ sound and pictures
    def media(self, kind: int, payload: bytes) -> bool:
        """True: it was the meeting's. Before people are told it is thrown away."""
        if kind == 2 and not self.on:
            return False
        if kind not in (2, SOUND, PICTURE):
            return False
        o = self.observer
        if kind == 2 and getattr(self.s.live, "muted", False):
            # Muted: not for the notes either. Live still gets it, to hear "Handsfree, unmute".
            if o is not None:
                o.cut("me")
            return False
        if o is None:
            return True
        if kind == PICTURE:
            self._picture(o, payload)
            return True
        if len(payload) % 2:
            raise ValueError("invalid PCM16")
        o.feed("me" if kind == 2 else "them", payload)
        return True

    def _picture(self, o: Observer, payload: bytes) -> None:
        from io import BytesIO

        from PIL import Image

        if len(payload) > 4_000_000:
            raise ValueError("invalid picture")
        try:
            with Image.open(BytesIO(payload)) as im:
                if im.format != "JPEG" or im.width * im.height > 16_000_000:
                    raise ValueError("invalid picture")
                size = im.size
        except (OSError, SyntaxError):
            raise ValueError("invalid picture") from None
        o.picture(Frame(jpeg=payload, t=time.monotonic(), width=size[0], height=size[1]))

    # ------------------------------------------------------------ out
    async def _answer(self, who: str, question: str, text: str) -> None:
        await self.s.emit("live.transcript", role="agent", text=text, final=True)
        if self.chat and self.phase == "recording":
            why = await self.post(text)
            if why:
                await self.s.emit("say", text=f"That answer was not posted in the chat ({why}).")

    async def post(self, text: str) -> str:
        """Sends `text` in the meeting's chat, through the same safety check
        as any action. "" when sent, else why not, in plain words."""
        from ..commands import quote
        from .session import insert_text

        s = self.s
        async with self._posting:
            try:
                task = await s.start(FIND_CHAT.format(app=self.app), user=False, provider=meeting_spec(s.cfg))
                if s.job is not None:
                    await asyncio.gather(s.job, return_exceptions=True)
                # "done" is also what a job that ended on a question says.
                if s.describe_mcp(s.tasks.get(task["task_id"])).get("outcome") != "completed":
                    return "its message box was not found"
                said = await s.live_act(["type " + quote(insert_text(" ".join(text.split()))), "press return"])
            except ValueError as exc:
                return str(exc)[:120]
            sent = [line for line in said if line.endswith("(ok)")]
            return "" if len(sent) >= 2 else "it was not allowed, or the box did not take it"
