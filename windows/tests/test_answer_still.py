"""Waiting for an answer: until it stops growing, whatever else moves."""

import asyncio
from io import BytesIO

import pytest
from PIL import Image, ImageDraw

from handsfree.brain import loop
from handsfree.brain.still import Watcher
from handsfree.types import Frame
from test_brain import make
from test_muse_glimmer import glimmer

ASK = "What is the controversy about, and what is known of it so far?"


def screen(lines=0, *, caret=False, dot=-1, scrolled=0):
    """A chat window: `lines` of answer, a caret in the message box, a dot of an animation."""
    im = Image.new("RGB", (1280, 831), "white")
    d = ImageDraw.Draw(im)
    for i in range(lines):
        for x in range(400, 1100, 9):
            d.rectangle((x, 90 + 24 * i, x + (3 + (x * 7 + (i + scrolled) * 13) % 5), 104 + 24 * i), fill="black")
    if caret:
        d.rectangle((420, 760, 421, 780), fill="black")
    if dot >= 0:
        d.rectangle((400, 700, 500, 716), fill=(200, 200, 200))
        d.rectangle((400 + 25 * (dot % 4), 700, 425 + 25 * (dot % 4), 716), fill="black")
    out = BytesIO()
    im.save(out, "JPEG", quality=80)
    return out.getvalue()


def looks(pictures):
    w = Watcher()
    return [w.look(p) for p in pictures], w


def test_a_growing_answer_is_new_each_time_and_a_whole_one_is_not():
    new, _ = looks([screen(n) for n in (0, 1, 2, 3, 3, 3)])
    assert new == [False, True, True, True, False, False]


def test_a_caret_and_a_dot_far_apart_are_no_answer():
    new, w = looks([screen(5, caret=n % 2 == 0, dot=n) for n in range(12)])
    assert not any(new[5:]) and w.animated


def test_a_page_that_scrolls_while_it_is_written_is_not_taken_for_an_animation():
    new, w = looks([screen(25, scrolled=n) for n in range(10)])
    assert all(new[1:]) and not w.animated


def test_a_picture_that_cannot_be_read_is_nothing_new():
    assert looks([b"x", b"y"])[0] == [False, False]


def waits(monkeypatch, pictures, *, every=0.1):
    """-> (seconds waited, brain) while `pictures` come in."""
    for name, value in dict(
        ANSWER_MAX_S=3.0,
        ANSWER_BEGINS_S=0.8,
        ANSWER_STILL_S=0.5,
        ANSWER_THINKS_S=1.2,
        ANSWER_LOOK_S=0.05,
        ANSWERED_S=0.6,
    ).items():
        monkeypatch.setattr(loop, name, value)
    brain, *_ = make("")
    brain._typed_text = ASK

    async def run():
        async def show():
            for p in pictures:
                brain.ring.push(Frame(p, 1280, 831, brain.clock.now()))
                await asyncio.sleep(every)

        now = asyncio.get_running_loop().time
        showing, began = asyncio.create_task(show()), now()
        await brain._answer_ends()
        took = now() - began
        showing.cancel()
        return took

    return asyncio.run(run()), brain


def test_it_ends_soon_after_the_answer_though_a_caret_and_a_dot_go_on(monkeypatch):
    grows = [screen(n, caret=n % 2 == 0) for n in range(8)]
    took, brain = waits(monkeypatch, [*grows, *(screen(7, caret=n % 2 == 0) for n in range(40))])
    assert 1.0 < took < 2.6 and brain.sent_texts == [ASK]


def test_while_it_thinks_it_is_waited_for_longer_and_never_for_ever(monkeypatch):
    took, _ = waits(monkeypatch, [screen(1), *(screen(2, dot=n) for n in range(60))])
    assert 1.2 < took <= 3.4


def test_no_answer_at_all_is_seen_soon_and_the_message_may_be_sent_again(monkeypatch):
    took, brain = waits(monkeypatch, [screen(2)] * 40)
    assert took < 1.5 and brain.sent_texts == []


@pytest.mark.parametrize("turns", [3])
def test_looking_and_waiting_on_does_not_use_up_the_job(monkeypatch, turns):
    ask = f'click 500 900\ntype "{ASK}"\npress return'
    p, _ = glimmer(monkeypatch, [("", ask), *[("", "wait 10")] * 6, ("", 'done "Read it."')])
    brain, *_ = make("", dry_run=False, verify_done=False, app_response_timeout_s=0.01, max_turns=turns)
    brain.provider, brain.handed_over = p, "x"
    waited, told = [], []

    async def ends():
        waited.append(brain._look_after)

    brain._answer_ends = ends
    result = asyncio.run(brain.run("part"))
    assert result.status == "done" and result.turns == 8 and len(waited) == 7 and not told
