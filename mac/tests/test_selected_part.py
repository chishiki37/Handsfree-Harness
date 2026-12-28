"""A part of the screen selected for the next question goes with that request, once."""

from __future__ import annotations

import asyncio
from io import BytesIO

import pytest
from PIL import Image
from test_harness_session import until
from test_live_quick import backend
from test_meeting import media
from test_server import client, send

from handsfree.providers.base import ProviderError
from handsfree.providers.fake import FakeProvider
from handsfree.server.part import SelectedPart, told


def picture(size=(300, 120)) -> bytes:
    b = BytesIO()
    Image.new("RGB", size, "white").save(b, "JPEG")
    return b.getvalue()


class Planner(FakeProvider):
    def __init__(self):
        super().__init__()
        self.name, self.seen = "stand-in", []

    async def stream(self, messages, *, images=(), **kw):
        self.seen.append((messages[-1].content, [(i.width, i.height) for i in images]))
        yield 'done "ok"\n'


def ready(monkeypatch):
    p = Planner()
    monkeypatch.setattr("handsfree.server.session.get_provider", lambda *_: p)
    monkeypatch.setenv("OPENROUTER_API_KEY", "k")
    return p


def test_the_next_request_takes_it_and_the_one_after_does_not(monkeypatch):
    p = ready(monkeypatch)

    async def run():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:t/p"
            await send(ws, "part.set", box=[10, 20, 60, 40])
            await media(ws, 6, picture())
            await send(ws, "input.text.append", text="what does this mean")
            await until(ws, "part.used")
            await until(ws, "task.updated", state="done")
            await s.job
            await send(ws, "input.text.append", text="and what is the title of the page")
            await until(ws, "task.updated", state="done", title="and what is the title of the page")

    asyncio.run(run())
    (first, one), (second, two) = p.seen
    assert (300, 120) in one and "(10, 20, 60, 40)" in first and "selected a part of the screen" in first
    assert (300, 120) not in two and "selected a part" not in second


def test_cleared_or_never_announced_it_is_not_sent(monkeypatch):
    p = ready(monkeypatch)

    async def run():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:t/p"
            await media(ws, 6, picture())  # no part.set before it
            await send(ws, "part.set")
            await media(ws, 6, picture())
            await send(ws, "part.clear")
            await send(ws, "input.text.append", text="what does this mean")
            await until(ws, "task.updated", state="done")

    asyncio.run(run())
    assert (300, 120) not in p.seen[0][1]


def test_only_a_picture_and_a_real_box_are_taken():
    part = SelectedPart(None)
    for bad in ([1, 2, 3], [5, 5, 5, 9], [0, 0, -1, 4], ["a", 0, 1, 1], [0, 0, True, 4]):
        with pytest.raises(ValueError):
            part.set({"box": bad})
    part.set({})
    with pytest.raises(ValueError):
        part.media(b"not a picture")
    assert not part.there and part.take() is None


class Held:
    """A selected part, without a session."""

    def __init__(self):
        from handsfree.types import Frame

        self.frame = Frame(jpeg=picture(), width=300, height=120, t=0, meta={"told": told([1, 2, 30, 40])})

    @property
    def there(self):
        return self.frame is not None

    async def taken(self):
        got, self.frame = self.frame, None
        return got


def pictures(payload):
    return [
        sum(x.get("type") == "image_url" for x in m["content"]) if isinstance(m["content"], list) else 0
        for m in payload["messages"]
        if m["role"] == "user"
    ]


def test_in_live_it_rides_with_the_question_and_skips_the_quick_path(monkeypatch):
    async def run():
        b, _ = backend(monkeypatch, heard=["click this", "and now"])
        sent, quick = [], []

        async def never():
            sent.append(b._payload())

        async def fast(text):
            quick.append(text)
            return None

        b._run_reply, b.quick, b.part = never, fast, Held()
        await b._heard_turn(b"\0\0" * 1600)
        await asyncio.sleep(0)
        await b._heard_turn(b"\0\0" * 1600)
        await asyncio.sleep(0)
        return sent, quick

    sent, quick = asyncio.run(run())
    assert "(1, 2, 30, 40)" in str(sent[0]["messages"][-1])
    assert pictures(sent[0])[-1] >= 1 and pictures(sent[1])[0] == 0  # gone from the history with its request
    assert quick == ["and now"]


def test_a_server_that_takes_one_picture_still_answers(monkeypatch):
    calls = []

    async def run():
        b, _ = backend(monkeypatch, heard=["what is this"])

        async def stream(*a, payload, **kw):
            calls.append(pictures(payload)[-1])
            if len(calls) == 1:
                raise ProviderError("HTTP 400: at most 1 image(s) may be provided in one request", status=400)
            yield {"choices": [{"delta": {"content": "A chart."}, "finish_reason": "stop"}]}

        monkeypatch.setattr("handsfree.live.local_omni.sse_json", stream)
        b.part = Held()
        await b._heard_turn(b"\0\0" * 1600)
        await asyncio.wait_for(b._reply, 5)

    asyncio.run(run())
    assert len(calls) == 2 and calls[1] == calls[0] - 1
