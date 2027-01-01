"""Cards as Live models write them: "can you flash this explanation on the screen?"
went round 18 times in a minute and ended with nothing shown (2 January 2027)."""

import asyncio
from types import SimpleNamespace

import pytest

from handsfree.commands import Command, Rejected, parse_line
from handsfree.live import local_omni
from handsfree.live.agent import LiveAgent
from handsfree.live.repair import draw_items, drawable
from test_live_quick import act, backend, drain, said, settle, speak

# The line from brain.log, as the model wrote it.
MOM = (
    "我先坐渡船，再坐电车去我妈妈家。 Wǒ xiān zuò dùchuán, zài zuò diànchē qù wǒ māma jiā. = I first take the ferryboat, "
    "then the tram to get to my mom's house. 我 wǒ = I · 先 xiān = first · 坐 zuò = take/ride (lit. sit) · 渡船 dùchuán = "
    "ferryboat (渡 cross + 船 boat) · 再 zài = then, next · 电车 diànchē = tram (电 electricity + 车 vehicle) · 去 qù = go "
    "to · 我妈妈 wǒ māma = my mom · 家 jiā = home/house. Pattern: 先 + 坐 + vehicle, 再 + 坐 + vehicle + 去 + place. Same "
    "frame as 我先坐公共汽车，再坐地铁去上班."
)


def read(line):
    return parse_line(line, width=1280, height=800)


def text_of(line):
    p = read(line)
    assert isinstance(p, Command), getattr(p, "reason", p)
    return p.args["text"]


def test_an_apostrophe_in_a_text_without_quotes_is_not_an_open_quote():
    assert text_of("answer " + MOM) == MOM
    assert drawable("answer " + MOM) == "answer " + MOM


@pytest.mark.parametrize(
    "text",
    [
        "**Bold** isn't a problem, nor is *this*",
        "- it's one\\n- it's two",
        "## What's new?\\n1. Mom's house",
        "1. First, it's here",
        "3 reasons it's good",
        "(it's in brackets), and so on: a = b; c/d — e…",
        'She said "it\'s fine" and left',
        "我妈妈's 家 · l'été · บ้าน · منزل · 🏠",
        "size=2 isn't an option here",
        "#hashtags aren't elements",
        "`code` and C:\\Users aren't escapes",
        "plain words with no marks",
    ],
)
def test_bare_text_is_taken_as_it_is(text):
    meant = text.replace("\\n", "\n")
    assert text_of("answer " + text) == meant
    assert text_of("answer: " + text) == meant


def test_explicit_places_and_quotes_are_read_as_before():
    p = read('answer 500 300 "It\'s here"')
    assert (p.args["x"], p.args["y"], p.args["text"]) == (500, 300, "It's here")
    assert text_of("answer 'in single quotes'") == "in single quotes"
    assert text_of('answer,500,500,"x"') == "x" and text_of('answer,"a,b"') == "a,b"
    for line in ("answer", "answer 500 300", "answer #3", 'answer 500 300 "cut off', 'answer "never closed'):
        assert not isinstance(read(line), Command), line


def test_the_refusal_says_what_to_write_and_not_the_whole_text():
    """It was `"answer <600 characters>": unterminated quoted string`, for a line with no quote in it."""

    async def run(line):
        agent = LiveAgent.__new__(LiveAgent)
        agent.s = SimpleNamespace(ring=SimpleNamespace(newest=lambda: None))
        agent.looser = agent.lenient = False
        agent._eyes = None
        return await agent.tool_draw([line])

    told = asyncio.run(run('answer ""'))
    assert told["ok"] is False and "double quotes" in told["error"]
    told = asyncio.run(run("circle " + "x" * 600))["error"]
    assert not told.startswith("'circle") and len(told) < 250


@pytest.mark.parametrize(
    ("line", "text"),
    [
        ('answer "Numbers\n一 yī — one\n二 èr — two"', "Numbers\n一 yī — one\n二 èr — two"),
        ('answer "He said "hi" to me"', 'He said "hi" to me'),
        ('answer "It\'s here\n- one\n- two" color=red', "It's here\n- one\n- two"),
        ('answer "never closed', "never closed"),
        ("answer one\ntwo", "one\ntwo"),
        ('answer "fine as it is"', "fine as it is"),
    ],
)
def test_a_card_is_read_as_it_was_meant(line, text):
    assert text_of(drawable(line)) == text


def test_the_lines_of_a_text_stay_with_their_card():
    card = 'answer "Title\n- one\n- two"'
    assert draw_items(card + "\nclear") == [card, "clear"]
    assert draw_items(['answer "Title', "- one", '- two"', "circle 10 10 5"]) == [card, "circle 10 10 5"]
    assert draw_items(['answer "Title"', "click 10 10"]) == ['answer "Title"', "click 10 10"]  # not its text


@pytest.mark.parametrize(
    ("name", "args", "told"),
    [("draw", {"lines": ["circle"]}, local_omni.NOT_DRAWN), ("find", {"target": "x"}, local_omni.STUCK)],
)
def test_the_same_refused_call_is_not_made_for_ever(monkeypatch, name, args, told):
    async def run():
        calls = [act(args, call_id=f"c{i}", name=name) for i in range(9)]
        b, chat = backend(monkeypatch, *calls, said("no"), heard=["Flash this on the screen"])
        await speak(b)
        out = ""
        for _ in range(9):
            await settle(b)
            events = drain(b)
            out += "".join(e.text for e in events if e.kind == "transcript_out")
            asked = [e for e in events if e.kind == "tool_call"]
            if not asked:
                break
            await b.send_tool_result(asked[0].call_id, name, {"ok": False, "error": "no"})
        return len(chat.payloads), out

    assert asyncio.run(run()) == (local_omni.SAME_TRIES, told)
