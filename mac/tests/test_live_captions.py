"""Full-duplex Live: the captions are what Handsfree says, not what speech-to-text made of your words."""

import asyncio

import pytest

from handsfree.config import Config
from handsfree.live.base import LiveEvent
from handsfree.server.session import Session
from test_live_minicpm_duplex import acting


def heard(monkeypatch, *, duplex=True, **cfg):
    a, b, _ = acting(monkeypatch)
    sent = []

    async def emit(event, **data):
        sent.append((event, data))

    a.s.emit, a.s.cfg, a.duplex = emit, Config(**cfg), duplex

    async def run():
        await a._on_event(LiveEvent("transcript_in", text="Where is Measurewards?", final=True))
        await a._on_event(LiveEvent("transcript_out", text="Here: Measure Words."))
        await a._on_event(LiveEvent("turn_complete"))

    asyncio.run(run())
    return [(d["role"], d["text"]) for e, d in sent if e == "live.transcript"], a


def test_your_words_are_not_shown_and_still_known(monkeypatch):
    shown, a = heard(monkeypatch)
    assert shown and {role for role, _ in shown} == {"agent"}
    assert a._words_of_late() == ["Where is Measurewards?"] and a.s.user_spoke is True


@pytest.mark.parametrize("how", [{"live_captions_you": True}, {"duplex": False}])
def test_they_are_shown_when_asked_for_and_on_any_other_live(monkeypatch, how):
    shown, _ = heard(monkeypatch, **how)
    assert ("user", "Where is Measurewards?") in shown


def test_the_same_answer_is_read_out_again_for_a_second_question():
    """The app does not read a line twice in a row, until it is told the user spoke."""

    class WS:
        sent = []

        async def send(self, m):
            import json

            e = json.loads(m)
            self.sent.append(e["data"]["text"])

    async def run():
        s = Session(Config())
        s.ws = WS()
        await s.emit("say", text="OK.")
        await s.emit("say", text="OK.")  # not full-duplex: untouched
        for _ in range(3):
            s.user_spoke = True
            await s.emit("live.transcript", role="agent", text="Here it is.", final=True)
            await s.emit("say", text="Here it is.")  # written and said in one reply: the app reads it once
        s.user_spoke = True
        await s.emit("say", text="Done.")
        s.user_spoke = True
        await s.emit("say", text="Done.")
        s.ws = None
        await s.close()
        return WS.sent

    sent = asyncio.run(run())
    assert sent[:2] == ["OK.", "OK."]
    assert sent[2:8] == ["Here it is."] * 2 + ["Here  it is."] * 2 + ["Here it is."] * 2
    assert sent[8] == "Done." and sent[9] != "Done."
