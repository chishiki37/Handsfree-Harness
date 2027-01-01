"""Questions about the screen go to the model that can read it (30 December 2026)."""

import asyncio
import time
from io import BytesIO

import pytest
from PIL import Image

from handsfree.config import Config
from handsfree.live import reading
from handsfree.live.composite import View
from handsfree.types import Frame
from test_live_minicpm_duplex import TOOL, Heard, Server, acting, backend, drain, tone, until

ASKED = "What does the sentence here mean?"
GUESS = "It means I'm going to sleep first, goodnight."
READ = "It says: we are eating hot pot tonight."


@pytest.mark.parametrize(
    "words",
    [
        ASKED,
        "Can you tell me what this sentence here means first?",
        "What movie is this from?",
        "Just read what's written here.",
        "Translate this for me.",
        "What does the error message say?",
        "Can you explain this chart?",
        "What’s on the screen?",
    ],
)
def test_a_question_that_takes_reading(words):
    assert reading.about_screen(words)


@pytest.mark.parametrize(
    "words",
    [
        "What is the capital of France?",
        "What does democracy mean?",
        "Open this link.",
        "Can you click here?",
        "What did you say that for?",
        "Ask ChatGPT what this means.",
        "Never mind, stop.",
        "Thank you.",
        "What is it?",
        "",
    ],
)
def test_and_what_does_not(words):
    assert not reading.about_screen(words)


def test_a_short_question_after_an_answer_is_about_the_same():
    assert reading.about_screen("What is it?", just_answered=True)
    assert reading.about_screen("Are you sure?", just_answered=True)
    assert not reading.about_screen("Thank you.", just_answered=True)
    assert not reading.about_screen("What is the capital of France and of Spain?", just_answered=True)


def shot(w=1280, h=831):
    out = BytesIO()
    Image.new("RGB", (w, h), "white").save(out, "JPEG")
    return Frame(out.getvalue(), w, h, 0.0)


class Muse:
    name, supports_images = "local-planner:glimmer_1_5", True

    def __init__(self, reply=READ):
        self.reply, self.asked = reply, []

    async def stream(self, messages, *, images=(), tools=(), max_tokens=0):
        self.asked.append((messages[-1].content, [(f.width, f.height) for f in images]))
        yield self.reply


def test_it_gets_the_whole_screen_and_the_part_at_the_cursor_enlarged():
    m = Muse()
    said = asyncio.run(reading.answer(m, ASKED, shot(), (1270, 5), [("What movie?", "None.")]))
    ((prompt, sizes),) = m.asked
    assert said == READ and sizes == [(1280, 831), (1280, 640)]
    assert ASKED in prompt and "red ring" in prompt and "never guess" in prompt and "What movie?" in prompt
    asyncio.run(reading.answer(m, ASKED, shot(), None, []))
    assert m.asked[1][1] == [(1280, 831)] and "red ring is" not in m.asked[1][0]


def asked(words, reply, *, reads, early=False, call=None):
    """The user asks `words`; the model answers `reply` -> (what is passed on, backend, results)."""

    async def run():
        async with Server("vllm") as srv:
            b = backend(srv, stt=Heard(words))
            b.only_writes, b.reads, b.about_screen = True, reads, reading.about_screen
            await b.connect("s", (TOOL,))
            try:
                n = len(srv.sound) + (1 if early else 4)
                srv.script[n] = [
                    *([call] if call else []),
                    {"type": "response.output_text.delta", "delta": reply[:9]},
                    {"type": "response.output_text.delta", "delta": reply[9:]},
                    {"type": "response.done"},
                ]
                await b.send_audio(tone(400), 24000)
                await b.send_audio(bytes(48000), 24000)
                await until(lambda: len(srv.sound) > n + 6)
                out = [e.text for e in await drain(b) if e.kind == "transcript_out"]
            finally:
                await b.close()
            return out, b, srv

    return asyncio.run(run())


async def read(question):
    await asyncio.sleep(0.05)
    return READ


@pytest.mark.parametrize("early", [False, True])
def test_the_guess_is_never_heard_and_the_reading_is(early):
    out, b, srv = asked(ASKED, GUESS, reads=read, early=early)
    assert out == [READ] and b.read_out == 1 and not srv.problems


def test_any_other_question_is_the_models_own():
    out, b, _ = asked("What is the capital of France?", "Paris.", reads=read)
    assert "".join(out) == "Paris." and b.read_out == 0


def test_when_it_cannot_be_asked_there_is_still_no_guess():
    async def broken(question):
        raise RuntimeError("off")

    out, _, _ = asked(ASKED, GUESS, reads=broken)
    assert len(out) == 1 and "couldn't read" in out[0]


def test_without_such_a_model_all_is_as_before():
    out, _, _ = asked(ASKED, GUESS, reads=None)
    assert "".join(out) == GUESS


def test_the_agent_reads_with_the_planners_model_when_it_is_yours(monkeypatch):
    from handsfree import providers

    muse = Muse()
    monkeypatch.setattr(providers, "get_provider", lambda spec, cfg=None: muse)

    async def run():
        a, b, _ = acting(monkeypatch)
        a.s.cfg = Config(live_planner="glimmer_1_5", provider="openai:gpt-6-luna")
        a.s.cfg.base_urls["local-planner"] = "http://127.0.0.1:18102/v1"
        reader = a._reader()
        a.s.cfg.base_urls["local-planner"] = "https://models.example.com/v1"
        elsewhere = a._reader()

        async def view():
            return View(shot(), pointer=(300, 300))

        async def dark():
            return View(None)

        a._view = view
        first = await a._read_screen(reader, ASKED)
        follows = a._about_screen("What is it?")
        a._view = dark
        return reader, elsewhere, first, follows, await a._read_screen(reader, ASKED)

    reader, elsewhere, first, follows, hidden = asyncio.run(run())
    assert reader is muse and elsewhere is None  # the screen goes nowhere new
    assert first == READ and follows and "can't see the screen" in hidden and len(muse.asked) == 1


# ------------------------------------------------------------------ on the screen
FLASH = "Can you flash the meaning of each of the words in the sentence on the screen."
LIST = "- **我们** (wǒmen): we\n- **吃** (chī): to eat"


@pytest.mark.parametrize(
    "words",
    [
        FLASH,
        "Flash the numbers 1 to 10 in Chinese.",
        "Put the takeaways on screen.",
        "Show the translation on my screen, please.",
    ],
)
def test_what_goes_on_a_card(words):
    assert reading.for_a_card(words)


@pytest.mark.parametrize(
    "words",
    [
        "Show me where the save button is on the screen.",
        "Highlight the word on the screen.",
        "Show the desktop.",
        "Write a note in Notes.",
        "Open the list on the screen.",
        "What does this word mean?",
    ],
)
def test_and_what_is_no_card(words):
    assert not reading.for_a_card(words)


def test_the_card_is_what_was_read_and_a_remark_is_not_on_it():
    for reply in (LIST, "Here are the words.- " + LIST[2:]):
        assert asyncio.run(reading.answer(Muse(reply), FLASH, shot(), (300, 300), [], card=True)) == LIST
    assert asyncio.run(reading.answer(Muse("CANNOT"), FLASH, shot(), None, [], card=True)) == ""


def carded(monkeypatch, reply, pieces, *, drawn=True):
    async def run():
        a, b, _ = acting(monkeypatch)
        ran, m = [], Muse(reply)

        async def live_act(lines, **kw):
            ran.extend(lines)
            return [f"{x} (ok)" if drawn else "busy: a task is running" for x in lines]

        async def view():
            return View(shot(), pointer=(300, 300))

        a.s.live_act, a._view = live_act, view
        said = []
        for words in pieces:
            if a._about_screen(words):
                said.append(await a._read_screen(m, words))
            a._said.append((time.monotonic(), words))
        return ran, said, m

    return asyncio.run(run())


def test_the_meanings_are_put_on_the_screen(monkeypatch):
    ran, said, m = carded(monkeypatch, LIST, [FLASH])
    assert ran == ['answer "- **我们** (wǒmen): we\\n- **吃** (chī): to eat"'] and said == ["It's on your screen."]
    assert "it is put on their screen as a card" in m.asked[0][0]


def test_a_request_said_in_pieces_is_taken_whole(monkeypatch):
    ran, _, m = carded(monkeypatch, LIST, ["Can you flash for me", "what is meant by each of the words"])
    assert len(ran) == 1 and "Can you flash for me what is meant by each of the words" in m.asked[0][0]


def test_what_cannot_be_drawn_is_said(monkeypatch):
    _, said, _ = carded(monkeypatch, LIST, [FLASH], drawn=False)
    assert "couldn't put it on the screen" in said[0] and "wǒmen" in said[0]


@pytest.mark.parametrize(
    ("wrote", "lines"),
    [
        (
            ['circle @"t2" 40 step 1 @"t2" "我们 (wǒmen) — we" step 2 @"t2" "吃 (chī) — to eat"'],
            ['answer "- 我们 (wǒmen) — we\\n- 吃 (chī) — to eat"'],
        ),
        (['circle @"t3" 40'], ["circle @t3 40"]),
        (['step 1 @"Save" "first" step 2 @"Send" "then"'], ['step 1 @"Save" "first"', 'step 2 @"Send" "then"']),
        (['answer "circle 1 2 3 and step 4 5"'], ['answer "circle 1 2 3 and step 4 5"']),
        (['circle @"t2 bus" 40'], ['circle @"t2 bus" 40']),
    ],
)
def test_drawings_as_minicpm_writes_them(wrote, lines):
    from handsfree.live.repair import draw_lines

    assert draw_lines(wrote) == lines


def test_a_place_that_was_found_is_not_searched_for_by_its_number(monkeypatch):
    async def run():
        a, b, _ = acting(monkeypatch)
        a.lenient, ran = True, []

        async def never(desc):
            raise AssertionError(f"searched for {desc}")

        async def live_act(lines, **kw):
            ran.extend(lines)
            return [f"{x} (ok)" for x in lines]

        a.resolver = type("R", (), {"find": staticmethod(never)})()
        a.refs["t2"] = type("F", (), {"x": 640, "y": 300})()
        a.s.live_act = live_act
        a.s.ring.push(shot())
        out = await a.tool_draw(['circle @"t2" 40'])
        gone = await a.tool_draw(['circle @"t9" 40'])
        return ran, out, gone

    ran, out, gone = asyncio.run(run())
    assert out["ok"] and ran == ["circle 640 300 40"] and not gone["ok"]


def test_what_is_not_on_the_screen_after_all_is_the_models_own_answer():
    async def not_there(question):
        await asyncio.sleep(0.5)
        return ""

    out, b, _ = asked("What is this about Paris?", "Paris is in France.", reads=not_there)
    assert out == ["Paris is in France."] and b.read_out == 1


# ------------------------------------------------------------------ "flash it" (1 January 2027)
RADISH = "You'd say, \"我想吃萝卜.\" That's wo xiang chi luo bo."


@pytest.mark.parametrize(
    "words",
    [
        "Flash it on the screen.",
        "Can you flash that on the screen, please?",
        "Put it on my screen.",
        "No, flash it on the screen.",
    ],
)
def test_flash_it_is_what_was_just_answered(words):
    assert reading.for_a_card(words) and reading.flash_it(words)


@pytest.mark.parametrize(
    "words", ["Flash the numbers 1 to 10 in Chinese.", "Flash how I say it in Thai on the screen.", "Open it.", FLASH]
)
def test_and_what_says_more_is_not(words):
    assert not reading.flash_it(words)


def spoken(monkeypatch, steps, muse, *, drawn=True):
    """`steps`: ("you", words), ("model", reply) or ("say", text of its say tool)."""
    from handsfree.live.base import LiveEvent

    async def run():
        a, b, _ = acting(monkeypatch)
        a.duplex = True
        ran, out, sent = [], [], []

        async def live_act(lines, **kw):
            ran.extend(lines)
            return [f"{x} (ok)" if drawn else "busy: a task is running" for x in lines]

        async def view():
            return View(shot(), pointer=(300, 300))

        async def emit(event, **data):
            sent.append((event, data))

        a.s.live_act, a._view, a.s.emit = live_act, view, emit
        for who, text in steps:
            if who == "you":
                await a._on_event(LiveEvent("transcript_in", text=text, final=True))
                if a._about_screen(text):
                    out.append(await a._read_screen(muse, text))
            elif who == "model":
                await a._on_event(LiveEvent("transcript_out", text=text))
                await a._on_event(LiveEvent("turn_complete"))
            else:
                out.append(await a.tool_say(text))
        return ran, out, [d["text"] for e, d in sent if e == "say"]

    return asyncio.run(run())


HOW = ("you", "How do I say I want to eat radishes in Chinese?")


def test_the_translation_it_just_said_is_flashed_at_once(monkeypatch):
    muse = Muse("CANNOT")
    ran, out, _ = spoken(monkeypatch, [HOW, ("model", RADISH), ("you", "Flash it on the screen.")], muse)
    assert len(ran) == 1 and ran[0].startswith("answer ") and "我想吃萝卜" in ran[0]
    assert out == ["It's on your screen."] and muse.asked == []


def test_what_the_model_meant_for_the_screen_is_shown_once(monkeypatch):
    steps = [
        HOW,
        ("say", "On screen: 我想吃萝卜 (Wo xiang chi luo bo)"),
        ("model", "On screen: 我想吃萝卜, wo xiang chi luo bo."),
    ]
    ran, out, said = spoken(monkeypatch, steps, Muse(""))
    assert ran == ['answer "我想吃萝卜 (Wo xiang chi luo bo)"'] and out[0]["ok"] and said == []


def test_what_could_not_be_shown_is_still_said(monkeypatch):
    _, _, said = spoken(monkeypatch, [("say", "On screen: 我想吃萝卜")], Muse(""), drawn=False)
    assert said == ["On screen: 我想吃萝卜"]


def test_the_reader_is_told_what_the_live_model_answered(monkeypatch):
    muse = Muse("CANNOT")
    steps = [HOW, ("model", RADISH), ("you", "Flash the pinyin for each word on the screen.")]
    ran, _, _ = spoken(monkeypatch, steps, muse)
    assert "我想吃萝卜" in muse.asked[0][0] and "我想吃萝卜" in ran[0]  # and it is shown when the reader gives up


def test_flash_it_with_nothing_answered_is_read_from_the_screen(monkeypatch):
    muse = Muse(LIST)
    ran, _, _ = spoken(monkeypatch, [("model", "Opening Safari now."), ("you", "Flash it on the screen.")], muse)
    assert len(muse.asked) == 1 and "我们" in ran[0]


def test_a_command_after_a_question_is_not_its_answer(monkeypatch):
    muse = Muse(LIST)
    steps = [
        HOW,
        ("model", RADISH),
        ("you", "Open Safari."),
        ("model", "Opening Safari now."),
        ("you", "Flash it on the screen."),
    ]
    ran, _, _ = spoken(monkeypatch, steps, muse)
    assert "Safari" not in ran[0] and len(muse.asked) == 1 and "我想吃萝卜" in muse.asked[0][0]
