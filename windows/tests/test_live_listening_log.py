"""The log says how loud the microphone was and what came of it, never the words."""

from __future__ import annotations

import array
import asyncio

from test_live_quick import backend

from handsfree.live import local_omni


def tone(level: float, ms: int) -> bytes:
    v = int(level * 32768)
    return array.array("h", [v, -v] * (local_omni.RATE * ms // 2000)).tobytes()


def feed(monkeypatch, heard, *parts):
    lines = []
    monkeypatch.setattr(local_omni, "_log", lines.append)

    async def run():
        b, _ = backend(monkeypatch, heard=heard)
        for level, ms in parts:
            for _ in range(ms // 40):
                await b.send_audio(tone(level, 40), local_omni.RATE)

    asyncio.run(run())
    return lines


def test_a_spoken_turn_says_how_loud_it_was_and_not_what_was_said(monkeypatch):
    lines = feed(monkeypatch, ["secret words"], (0.2, 800), (0.0, 800))
    said = [l for l in lines if l.startswith("listened to")]
    assert len(said) == 1 and "loudest 0.200" in said[0] and "2 words" in said[0]
    assert not any("secret" in l for l in lines)


def test_a_voice_too_quiet_to_count_shows_in_the_log(monkeypatch):
    lines = feed(monkeypatch, [], (0.006, 31_000))
    assert [l for l in lines if l.startswith("no voice")] == ["no voice for 30 s: loudest 0.006, a voice needs 0.011"]
