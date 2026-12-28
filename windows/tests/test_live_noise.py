"""Live with sound in the room: a noise never costs the answer being made."""

import asyncio

from handsfree.live.base import LiveEvent
from test_live_quick import act, backend, drain, said, settle, silence, tone


def hum(seconds, level=0.02):
    """Steady noise (a fan), in the 40 ms pieces a client sends."""
    import array
    import math

    n = 960
    a = array.array("h", [int(level * 1.414 * 32768 * math.sin(i * 0.21)) for i in range(n)]).tobytes()
    return [a] * round(seconds / 0.04)


def quiet(seconds):
    return [b"\x00\x00" * 960] * round(seconds / 0.04)


async def hear(b, pieces):
    for p in pieces:
        await b.send_audio(p, 24000)
        await asyncio.sleep(0)


def test_a_noise_does_not_cancel_an_answer_nothing_was_shown_of(monkeypatch):
    async def run():
        b, chat = backend(monkeypatch, act(['click @"Calendar"']), heard=["go to the calendar", ""])
        chat.gate = asyncio.Event()
        await hear(b, hum(0.6, 0.2) + quiet(0.6))
        await asyncio.sleep(0)
        await b.send_audio(tone(0.5), 24000)
        chat.gate.set()
        for _ in range(10):
            await asyncio.sleep(0)
        # While someone may be speaking, nothing is started.
        assert not [e for e in drain(b) if e.kind in ("tool_call", "interrupted")]
        await b.send_audio(silence(0.6), 24000)
        await settle(b)
        return len(chat.payloads), [e for e in drain(b) if e.kind == "tool_call"]

    asked, calls = asyncio.run(run())
    assert asked == 1 and len(calls) == 1


def test_words_replace_the_answer_that_was_waiting(monkeypatch):
    async def run():
        b, chat = backend(
            monkeypatch, act(['click @"Calendar"']), said("Fine."), heard=["go to the calendar", "no, tell me a joke"]
        )
        chat.gate = asyncio.Event()
        await hear(b, hum(0.6, 0.2) + quiet(0.6))
        await asyncio.sleep(0)
        await b.send_audio(tone(0.5), 24000)
        chat.gate.set()
        for _ in range(10):
            await asyncio.sleep(0)
        await b.send_audio(silence(0.6), 24000)
        await settle(b)
        return drain(b), b._history

    events, history = asyncio.run(run())
    assert not [e for e in events if e.kind == "tool_call"]
    assert "".join(e.text for e in events if e.kind == "transcript_out") == "Fine."
    assert [m["role"] for m in history] == ["user", "user", "assistant"]


def test_steady_noise_after_a_request_does_not_hold_the_answer(monkeypatch):
    async def run():
        b, chat = backend(monkeypatch, act(['click @"Calendar"']), heard=["go to the calendar", "", "", ""])
        await hear(b, quiet(3) + hum(0.8, 0.2) + quiet(0.52) + hum(5))
        await settle(b)
        return [e for e in drain(b) if e.kind == "tool_call"]

    calls = asyncio.run(asyncio.wait_for(run(), 10))
    assert len(calls) == 1


def test_a_request_spoken_over_steady_noise_ends_when_the_words_do(monkeypatch):
    async def run():
        b, chat = backend(monkeypatch, said("ok"), heard=["", "go to the calendar"])
        await hear(b, hum(4))
        drain(b)
        b._stt.texts = ["go to the calendar"]
        await hear(b, hum(1.0, 0.2) + hum(0.8))
        return [e.text for e in drain(b) if e.kind == "transcript_in"]

    assert asyncio.run(run()) == ["go to the calendar"]


def test_words_already_shown_are_still_cut_off_at_once(monkeypatch):
    async def run():
        b, chat = backend(monkeypatch, heard=["read it", ""])
        go = asyncio.Event()

        async def stream(url, **kw):
            yield said("Here is ")[0]
            await go.wait()
            yield said("the text.")[0]

        from handsfree.live import local_omni

        monkeypatch.setattr(local_omni, "sse_json", stream)
        await hear(b, hum(0.6, 0.2) + quiet(0.6))
        await asyncio.sleep(0)
        await b.send_audio(tone(0.5), 24000)
        assert LiveEvent("interrupted") in drain(b)
        await b._cancel_reply()

    asyncio.run(run())
