"""Mute: Live stays on but hears no requests; and switching Live by voice."""

import asyncio
import json
from types import SimpleNamespace

import pytest

from handsfree.audio.utterance import live_switch, unmutes
from handsfree.live.agent import LiveAgent
from handsfree.live.base import LiveEvent
from test_live_names_and_wake import backend, drain, said, settle, speak


@pytest.mark.parametrize(
    "text, to",
    [
        ("Turn off live mode.", "off"),
        ("Handsfree, live mode off", "off"),
        ("Mute yourself", "mute"),
        ("Handsfree, mute.", "mute"),
        ("stop listening", "mute"),
        ("Unmute", "on"),
        ("Un-mute yourself", "on"),
        ("Turn on live mode, please", "on"),
        ("start listening", "on"),
        ("mute", None),  # the Mac's sound, as before
        ("mute the video", None),
        ("stop listening to that song", None),
        ("turn on live captions", None),
        ("stop", None),
    ],
)
def test_what_switches_live(text, to):
    assert live_switch(text) == to


@pytest.mark.parametrize(
    "text, yes",
    [
        ("Handsfree, unmute.", True),
        ("Unmute Handsfree", True),
        ("Hands free, un-mute yourself", True),
        ("Turn on live mode", True),
        ("Handsfree, start listening", True),
        ("Unmute", False),  # said to a call, or by someone in it
        ("Unmute yourself", False),
        ("unmute the mic", False),
        ("start listening", False),
        ("wake up", False),
        ("Handsfree, mute", False),
        ("Is Handsfree still muted?", False),
    ],
)
def test_only_its_name_unmutes_it(text, yes):
    assert unmutes(text) is yes


def test_muted_turns_never_reach_the_model_and_unmute_is_heard(monkeypatch):
    async def run():
        heard = ["Mute yourself.", "Buy the blue one.", "Unmute", "Handsfree, unmute.", "What is this?"]
        b, chat = backend(monkeypatch, said("A video."), heard=heard)
        switched = []

        async def switch(to):
            switched.append(to)
            b.muted = to == "mute"

        b.bind(switch=switch)
        for _ in heard:
            await speak(b)
            await settle(b)
        return switched, chat.payloads, [e.text for e in drain(b) if e.kind == "transcript_in"]

    switched, payloads, shown = asyncio.run(run())
    assert switched == ["mute", "on"] and shown == ["What is this?"]
    assert len(payloads) == 1 and "blue" not in json.dumps(payloads)


class Hosted:
    """A Live model that hears the sound itself."""

    name, model, max_fps, audio_rate, prefers_crops = "x", "x", 1.0, 24000, False


def agent(backend):
    sent = []

    async def emit(kind, **data):
        sent.append((kind, data))

    clock = SimpleNamespace(now=lambda: 1.0)
    session = SimpleNamespace(cfg=SimpleNamespace(stt="off"), clock=clock, emit=emit, state={}, platform="macos")
    return LiveAgent(session, backend, None, None), sent


def test_muted_sends_no_sound_to_a_model_that_hears_it_itself():
    async def run():
        a, sent = agent(Hosted())
        await a.set_muted(True)
        a.feed_audio(b"\0\0" * 100)
        assert a.audio_q.empty() and not a.wakes
        await a.set_muted(False)
        a.feed_audio(b"\0\0" * 100)
        assert not a.audio_q.empty()
        await a._on_event(LiveEvent("transcript_in", text="Turn off live mode", final=True))
        assert ("live.switch", {"to": "off"}) in sent

    asyncio.run(run())
