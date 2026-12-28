"""A quiet voice is heard, a noise is not, and nothing more leaves this computer for it.

The recordings are the ones in tests/fixtures/voice, made quieter: simulated
distance, not a microphone in a room.
"""

from __future__ import annotations

import array
import asyncio
import json
import math
import random
import sys
import wave
from functools import partial
from pathlib import Path
from types import SimpleNamespace

import pytest
from test_live_quick import backend, drain, settle

from handsfree.audio import hearing as ears
from handsfree.live import local_omni
from handsfree.live.base import resample_pcm16

VOICE = Path(__file__).parent / "fixtures" / "voice"
RATE = local_omni.RATE
PIECE = RATE * 40 // 1000  # samples in the 40 ms the app sends at a time
FAINT = 0.03  # a whole sentence at this volume never reaches the old minimum
STOPS = ["en_stop.wav", "fr_stop.wav", "ar_stop.wav"]


@pytest.fixture
def detector():
    pytest.importorskip("numpy", reason="the detector needs numpy (the local-stt extra)")
    ears._why = ""
    return ears.load()


def clip(name: str, loud: float = 1.0) -> array.array:
    with wave.open(str(VOICE / name)) as w:
        a = array.array("h", resample_pcm16(w.readframes(w.getnframes()), w.getframerate(), RATE))
    return array.array("h", [round(x * loud) for x in a])


def still(seconds: float) -> array.array:
    return array.array("h", bytes(2 * int(seconds * RATE)))


def noise(seconds: float, level: float, seed: int = 1, rumble: float = 0.97) -> array.array:
    """A fan: steady, mostly low."""
    r, y, out = random.Random(seed), 0.0, []
    for _ in range(int(seconds * RATE)):
        y = rumble * y + r.gauss(0, 1)
        out.append(y)
    scale = level * 32768 / math.sqrt(sum(v * v for v in out) / len(out))
    return array.array("h", [max(-32768, min(32767, round(v * scale))) for v in out])


def mixed(a, b) -> array.array:
    return array.array("h", [max(-32768, min(32767, x + y)) for x, y in zip(a, b)])


def pieces(sound, skip: int = 0):
    raw = sound[skip:].tobytes()
    return [raw[i : i + 2 * PIECE] for i in range(0, len(raw) - 2 * PIECE + 1, 2 * PIECE)]


def turns(monkeypatch, sound, hearing=None, words=(), skip=0, setup=None):
    """What reaches speech-to-text, as (seconds, bytes); and the backend after."""

    async def run():
        b, chat = backend(monkeypatch, heard=list(words) or [""] * 200)
        got = []
        transcribe = b._stt.transcribe

        async def spy(pcm, rate):
            got.append(bytes(pcm))
            return await transcribe(pcm, rate)

        b._stt.transcribe = spy
        if hearing is not None:
            b.listen_with(hearing)
        if setup is not None:
            setup(b)
        for p in pieces(sound, skip):
            await b.send_audio(p, RATE)
        await settle(b)
        return got, b, chat, drain(b)

    return asyncio.run(run())


def heard_share(monkeypatch, make, name, loud, **kw):
    hits = 0
    for skip in range(0, PIECE, PIECE // 8):  # where the word falls in the pieces must not matter
        got, *_ = turns(monkeypatch, still(1) + clip(name, loud) + still(1), make(), skip=skip, **kw)
        hits += bool(got)
    return hits / 8


# ---------------------------------------------------------------- what is heard
@pytest.mark.parametrize("name", STOPS)
@pytest.mark.parametrize("loud", [1.0, 0.08, 0.05])
@pytest.mark.parametrize("mode", ["open", "named"])
def test_stop_is_heard_at_any_of_these_volumes(monkeypatch, detector, name, loud, mode):
    assert heard_share(monkeypatch, lambda: ears.Hearing(ears.load(), "normal", mode), name, loud) == 1


@pytest.mark.parametrize("name", STOPS)
def test_without_the_detector_it_is_as_it_was(monkeypatch, name):
    assert heard_share(monkeypatch, lambda: None, name, 1.0) == 1
    assert heard_share(monkeypatch, lambda: None, name, 0.05) == 0


@pytest.mark.parametrize("mode", ["filter", "open", "named"])
@pytest.mark.parametrize("name", ["en_open_type.wav", "fr_open_type.wav", "ar_open_type.wav", "en_fast.wav"])
def test_normal_speech_reaches_transcription_as_before(monkeypatch, detector, mode, name):
    sound = still(3) + clip(name) + still(1)
    before, *_ = turns(monkeypatch, sound)
    now, *_ = turns(monkeypatch, sound, ears.Hearing(detector, "normal", mode))
    assert len(now) == len(before) == 1
    if mode == "open":
        assert len(now[0]) >= len(clip(name)) * 2  # all of the words
    else:
        assert now == before


@pytest.mark.parametrize("gap_ms", [40, 80, 160, 300])
def test_a_brief_gap_does_not_lose_a_quiet_request(monkeypatch, detector, gap_ms):
    whole = clip("en_open_type.wav", 0.05)
    middle = len(whole) // 3
    sound = still(2) + whole[:middle] + still(gap_ms / 1000) + whole[middle:] + still(1)
    got, *_ = turns(monkeypatch, sound, ears.Hearing(detector, "normal", "open"))
    assert len(got) == 1 and len(got[0]) >= 2 * len(whole)


def quiet_gaps():
    """A voice at the old minimum with a dip in every 160 ms: never 200 ms in a row."""

    class Always:
        def feed(self, pcm):
            return [0.9]

        def reset(self):
            pass

    up, down = array.array("h", [600, -600] * (PIECE // 2)), array.array("h", [60, -60] * (PIECE // 2))
    return Always(), still(1) + (up + up + up + down) * 6 + still(1)


def test_dips_between_syllables_do_not_start_the_count_again(monkeypatch):
    always, sound = quiet_gaps()
    assert not turns(monkeypatch, sound)[0]
    assert len(turns(monkeypatch, sound, ears.Hearing(always, "normal", "open"))[0]) == 1


@pytest.mark.parametrize("mode", ["filter", "open", "named"])
@pytest.mark.parametrize(
    "sound",
    [
        still(20),
        noise(20, 0.004),
        noise(20, 0.02),
        still(3) + noise(12, 0.03, 2),  # a fan that starts: taken for a voice before
        still(1) + clip("cough.wav") + still(2) + clip("cough.wav", 0.3) + still(2),
    ],
    ids=["silence", "fan", "loud-fan", "fan-starts", "coughs"],
)
def test_silence_and_noise_are_not_transcribed(monkeypatch, detector, mode, sound):
    assert not turns(monkeypatch, sound, ears.Hearing(detector, "normal", mode))[0]


def test_a_quiet_voice_over_a_fan(monkeypatch, detector):
    word = clip("en_open_type.wav", 0.1)
    sound = still(3) + word + still(1)
    got, *_ = turns(
        monkeypatch, mixed(sound, noise(len(sound) / RATE + 1, 0.004)), ears.Hearing(detector, "normal", "open")
    )
    assert len(got) == 1


def test_near_is_no_further_than_before_and_far_is_further(monkeypatch, detector):
    levels = [ears.LEVELS[r] for r in ears.REACHES]
    assert levels == sorted(levels, reverse=True) and levels[0] == 0.01
    faint = lambda reach: heard_share(  # noqa: E731
        monkeypatch, lambda: ears.Hearing(ears.load(), reach, "named"), "en_open_type.wav", 0.012
    )
    assert faint("far") == 1 and faint("normal") == 0


# ---------------------------------------------------------------- what may leave this computer
@pytest.mark.parametrize(
    "reach, sound_stays, words_stay, words_known, mode",
    [
        ("normal", True, True, True, "open"),
        ("normal", True, True, False, "open"),  # a model that hears, on this computer
        ("normal", True, False, True, "named"),
        ("normal", False, False, True, "filter"),  # transcribed on a server
        ("far", False, True, True, "filter"),
        ("far", True, True, True, "named"),
        ("far", True, False, True, "named"),
        ("far", True, True, False, "filter"),
        ("near", True, True, True, "filter"),
    ],
)
def test_how_far_it_listens_follows_where_things_go(reach, sound_stays, words_stay, words_known, mode):
    assert ears.plan(reach, sound_stays=sound_stays, words_stay=words_stay, words_known=words_known) == mode


class Moody:
    """A detector that says anything at all."""

    def __init__(self, seed):
        self.r = random.Random(seed)

    def feed(self, pcm):
        return [self.r.choice([0.0, 0.1, 0.3, 0.6, 0.99])]

    def reset(self):
        pass


@pytest.mark.parametrize("seed", range(25))
def test_a_filter_never_sends_a_sound_that_was_not_sent_before(monkeypatch, seed):
    """Whatever the detector says and whatever the room does. Every sample is
    numbered, so what is sent can be told exactly."""
    monkeypatch.setattr(local_omni, "MAX_TURN_S", 3)
    r = random.Random(seed)
    levels = iter([r.choice([0.0, 0.002, 0.008, 0.012, 0.03, 0.2]) for _ in range(400) for _ in range(r.randint(1, 9))])
    sound = array.array("h", [i % 30011 + 1 for i in range(400 * PIECE)])
    from handsfree.live import agent

    def at(sent):
        """Which samples of `sound` these are."""
        a, out = array.array("h", sent), set()
        base = next(i for i in range(a[0] - 1, len(sound), 30011) if sound[i : i + len(a)] == a and i not in seen)
        out.update(range(base, base + len(a), PIECE))
        return out

    said = [next(levels) for _ in range(400)]
    sets = []
    for hearing in (None, ears.Hearing(Moody(seed), "normal", "filter")):
        monkeypatch.setattr(agent, "loudness", partial(lambda it, pcm: next(it), iter(said)))
        got, *_ = turns(monkeypatch, sound, hearing)
        seen: set[int] = set()
        for g in got:
            seen |= at(g)
        sets.append(seen)
    before, now = sets
    assert before and now <= before


def quiet_request(words, monkeypatch, detector, setup=None, sound=None, mode="named"):
    sound = sound or still(1) + clip("en_open_type.wav", FAINT) + still(1)
    return turns(monkeypatch, sound, ears.Hearing(detector, "normal", mode), words=words, setup=setup)


def test_quiet_words_without_the_name_go_nowhere(monkeypatch, detector):
    got, b, chat, events = quiet_request(["did you see the numbers for March"], monkeypatch, detector)
    assert len(got) == 1  # read here
    assert not chat.payloads and not b._history and not events and not b._said and b.ignored == 1


def test_quiet_words_with_the_name_are_a_request(monkeypatch, detector):
    got, b, chat, events = quiet_request(["Handsfree, open the calendar"], monkeypatch, detector)
    assert [e.text for e in events if e.kind == "transcript_in"] == ["Open the calendar"]
    assert len(chat.payloads) == 1


def test_a_quiet_stop_needs_no_name(monkeypatch, detector):
    _, _, _, events = quiet_request(["Stop."], monkeypatch, detector)
    assert [e.text for e in events if e.kind == "transcript_in"] == ["Stop."]


def test_a_quiet_yes_in_the_room_presses_nothing(monkeypatch, detector):
    asked = []

    async def aside(text):
        asked.append(text)
        return True

    quiet_request(["yes"], monkeypatch, detector, setup=lambda b: setattr(b, "aside", aside))
    assert not asked


def test_muted_a_quiet_voice_can_only_unmute_by_name(monkeypatch, detector):
    async def switch(to):
        done.append(to)

    def setup(b):
        b.muted, b.switch = True, switch

    done = []
    quiet_request(["unmute"], monkeypatch, detector, setup=setup)
    assert not done
    quiet_request(["Handsfree, unmute"], monkeypatch, detector, setup=setup)
    assert done == ["on"]


def test_talk_in_the_room_is_not_added_to_a_request(monkeypatch, detector):
    """Quiet words, the user's own request, quiet words again: the request goes as it went before."""
    low = clip("fr_open_type.wav", FAINT)
    sound = still(3) + low + still(0.2) + clip("en_open_type.wav") + still(0.1) + low + still(1)
    before, *_ = turns(monkeypatch, sound)
    words = ["people talking", "open the notes", "more of it", "and more"]
    got, b, chat, events = quiet_request(words, monkeypatch, detector, sound=sound)
    assert before[0] in got
    asked = [e.text for e in events if e.kind == "transcript_in"]
    mine = words[got.index(before[0])]
    assert len(got) == 3 and asked == [mine] and len(chat.payloads) == 1
    assert not any(w in str(chat.payloads) for w in words if w != mine)


def config(**kw):
    urls = {
        "local-omni": "https://models.example/v1",
        "local-planner": "https://models.example/v1",
        "openai-compatible": "https://models.example/v1",
        **kw.pop("urls", {}),
    }
    c = SimpleNamespace(
        stt="parakeet:v3",
        provider="openai-compatible:m",
        live_provider="local-omni:m",
        live_delegate="auto",
        live_planner="",
        local_omni_hears="stt",
        live_reach="normal",
        live_detector=True,
        live_silence_ms=300,
        base_url=urls.get,
        api_key=lambda v: None,
        **kw,
    )
    return c


HERE = "http://127.0.0.1:9/v1"


def test_a_server_that_transcribes_only_ever_gets_a_filter(detector):
    c = config()
    c.stt = "openai-compatible:transcribe"
    for reach in ears.REACHES:
        c.live_reach = reach
        assert local_omni.ear(c).hearing.mode == "filter"


def test_transcribed_here_then_sent_needs_the_name(detector):
    assert local_omni.ear(config()).hearing.mode == "named"
    here = config(urls={"local-omni": HERE, "local-planner": HERE, "openai-compatible": HERE})
    assert local_omni.ear(here).hearing.mode == "open"
    # One of the models a request may go to is elsewhere: the name is asked for.
    away = config(urls={"local-omni": HERE, "local-planner": HERE})
    assert local_omni.ear(away).hearing.mode == "named"


# ---------------------------------------------------------------- without the detector
def test_it_can_be_turned_off(detector):
    c = config()
    c.live_detector = False
    assert local_omni.ear(c).hearing is None


@pytest.mark.parametrize("broken", ["no numpy", "no weights", "damaged"])
def test_when_it_cannot_run_loudness_decides_as_before(monkeypatch, tmp_path, capsys, broken):
    monkeypatch.setattr(ears, "_why", "")
    monkeypatch.setattr(ears, "_weights", None)
    if broken == "no numpy":
        monkeypatch.setitem(sys.modules, "numpy", None)
    else:
        pytest.importorskip("numpy")
        monkeypatch.setattr(ears, "WEIGHTS", tmp_path / "w")
        if broken == "damaged":
            (tmp_path / "w").write_bytes(b"not it")
    e = local_omni.ear(config())
    assert e.hearing is None and e._low is None and ears.missing()
    assert "loudness decides as before" in capsys.readouterr().err


def test_the_detector_gives_the_numbers_of_the_original_model(detector):
    """Silero 6.3's own ONNX model gave these for this recording."""
    got = detector.feed(clip("en_stop.wav").tobytes())
    assert [round(p, 3) for p in got] == GOLDEN


GOLDEN = [0.775, 0.882, 0.871, 0.942, 0.978, 0.999, 1.0, 1.0, 1.0, 1.0, 0.999, 0.999, 0.999, 0.998, 0.994, 0.887]


# ---------------------------------------------------------------- the microphone check
def check(sound, c):
    from handsfree.server.miccheck import MicCheck

    async def run():
        said = []

        async def emit(kind, **d):
            said.append((kind, d))

        s = SimpleNamespace(cfg=c, live=None, meetings=SimpleNamespace(on=False), emit=emit)
        m = MicCheck(s)
        await m.start()
        for p in pieces(sound):
            await m.feed(resample_pcm16(p, RATE, 24_000))
        on, takes = m._ear is not None, m.takes
        await m.stop()
        return said, on, takes, m.takes

    return asyncio.run(run())


def test_the_check_says_what_live_would_hear(detector):
    said, on, _, _ = check(still(1) + clip("en_open_type.wav", FAINT) + still(1), config())
    assert on and all(k == "mic.level" for k, _ in said)
    assert "name" in {d["heard"] for _, d in said} and "yes" not in {d["heard"] for _, d in said}
    said, *_ = check(still(1) + clip("en_open_type.wav") + still(1), config())
    assert "yes" in {d["heard"] for _, d in said}
    assert not any(isinstance(v, (bytes, list)) for _, d in said for v in d.values())


def test_the_check_ends_by_itself_and_keeps_what_still_comes_away_from_the_talk_keys():
    said, on, takes, after = check(still(65), config())
    assert not on and said[-1][1]["on"] is False
    assert takes and not after


def test_the_check_does_not_start_during_live():
    from handsfree.server.miccheck import MicCheck

    async def run():
        said = []

        async def emit(kind, **d):
            said.append(d)

        s = SimpleNamespace(cfg=config(), live=object(), meetings=SimpleNamespace(on=False), emit=emit)
        m = MicCheck(s)
        await m.start()
        return said, m.takes

    said, takes = asyncio.run(run())
    assert said[0]["on"] is False and "Turn off Live" in said[0]["note"] and not takes


def session(monkeypatch, steps):
    """A whole engine session: what it said back, and what its transcriber was given."""
    from handsfree.config import Config
    from handsfree.server.session import HEADER, Session

    async def run():
        sent, given = [], []

        async def transcribe(pcm, rate):
            given.append(len(pcm))
            return ""

        async def send(raw):
            sent.append(json.loads(raw))

        monkeypatch.setattr("handsfree.server.session.make_stt", lambda *_: SimpleNamespace(transcribe=transcribe))
        s = Session(Config(provider="fake", decider="fake", stt="fake"), ws=SimpleNamespace(send=send))
        try:
            for step in steps:
                if isinstance(step, tuple):
                    await s.receive(json.dumps({"type": step[0], "data": step[1]}))
                else:
                    for i, p in enumerate(pieces(step)):
                        await s.receive(HEADER.pack(2, 0.1, i + 1) + resample_pcm16(p, RATE, 24_000))
            if s.transcription:
                await s.transcription
        finally:
            await s.close()
        return sent, given

    return asyncio.run(asyncio.wait_for(run(), 30))


def test_the_check_transcribes_nothing_and_leaves_nothing_for_the_talk_keys(monkeypatch):
    word = still(0.4) + clip("en_open_type.wav") + still(1)
    off, end = ("mic.check", {"on": False}), ("input.audio.end", {})
    sent, given = session(monkeypatch, [("mic.check", {"on": True}), word, off, end])
    levels = [e["data"] for e in sent if e["type"] == "mic.level"]
    assert levels[0]["on"] and not levels[-1]["on"] and max(d["level"] for d in levels) > 0.1
    assert "yes" in {d["heard"] for d in levels}
    assert not given  # and the talk keys, let go right after, had no sound to send
    assert "audio_empty" in {e["data"].get("code") for e in sent if e["type"] == "error"}
    # The talk keys work as before afterwards.
    assert len(session(monkeypatch, [("mic.check", {"on": True}), word, off, word, end])[1]) == 1


def test_the_setting_is_read_and_checked(monkeypatch, tmp_path):
    from handsfree.config import ConfigError, load_config

    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("HANDSFREE_LIVE_REACH", raising=False)
    assert load_config().live_reach == "normal" and load_config().live_detector is True
    monkeypatch.setenv("HANDSFREE_LIVE_REACH", "Far")
    monkeypatch.setenv("HANDSFREE_LIVE_DETECTOR", "0")
    assert load_config().live_reach == "far" and load_config().live_detector is False
    monkeypatch.setenv("HANDSFREE_LIVE_REACH", "everywhere")
    with pytest.raises(ConfigError, match="near, normal or far"):
        load_config()
    # A folder's own config may not make it listen further.
    monkeypatch.delenv("HANDSFREE_LIVE_REACH")
    (tmp_path / "handsfree.toml").write_text('live_reach = "far"\n')
    assert load_config().live_reach == "normal"
