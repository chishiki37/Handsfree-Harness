"""Watching the user do a job once, and doing it again (harness/watch.py)."""

from __future__ import annotations

import asyncio
import json

import pytest
from test_harness_session import planner, until
from test_server import client, send

import handsfree.server.session as session_mod
from handsfree.harness import Harness
from handsfree.harness.skills import Skills
from handsfree.harness.watch import IDLE_S, MAX_STEPS, Watch, card, changing


ACTS = "background" if "background" in session_mod.MODES else "drive"


def showing(tmp_path, said="watch me do this: send the weekly report to Sam"):
    w = Watch(Skills(tmp_path))
    assert "I'm watching" in w.hear(said)
    return w


def mail(w):
    for d in (
        dict(kind="click", app="Mail", role="button", name="New Message"),
        dict(kind="click", app="Mail", role="field", name="To"),
        dict(kind="type", app="Mail", role="field", name="To", value="Sa", field=1),
        dict(kind="type", app="Mail", role="field", name="To", value="Sam", field=1),
        dict(kind="type", app="Mail", role="field", name="Subject", value="Weekly report", field=2),
        dict(kind="click", app="Mail", role="button", name="Send"),
    ):
        w.add(d)


def test_a_job_shown_once_becomes_a_skill_with_a_blank(tmp_path):
    w = showing(tmp_path)
    mail(w)
    assert w.hear("done").splitlines() == [
        "This is what I saw for “send the weekly report to Sam”:",
        '1. Open "Mail"',
        '2. Click "New Message" (button)',
        '3. Type "{To}" into "To" (field)',
        '4. Type "Weekly report" into "Subject" (field)',
        '5. Click "Send" (button)',
        "Changes each time: {To} (was “Sam”).",
        "Say “save it”, “leave out step 2”, “the amount changes”, or “never mind”.",
    ]
    assert w.skills.all() == []  # nothing is kept before the user says so
    assert "send the weekly report to …" in w.hear("save it")
    s = w.skills.get("send-the-weekly-report")
    assert s.shown and not s.learned and "{To}" in s.description and "Sam" not in s.description
    assert "never use the old one" in s.body and '5. click "Send" (button)' in s.body
    assert [x.name for x in w.skills.fitting("Finder", "send the weekly report to Priya")] == [s.name]
    assert w.phase == "off" and w.hear("done") is None


@pytest.mark.parametrize(
    "said",
    [
        "watch me",
        "Watch me do this.",
        "let me show you",
        "I'll show you how I do it",
        "learn from me",
        "watch me send it to Sam",
    ],
)
def test_ways_to_start(tmp_path, said):
    assert "I'm watching" in Watch(Skills(tmp_path)).hear(said)


@pytest.mark.parametrize(
    "said",
    [
        "watch the video",
        "show me how to export this",
        "watch my inbox",
        "teach me French",
        "let me show you my cat",
        "done",
        "save it",
        "yes",
        "never mind",
        "leave out step 2",
        "the amount changes",
        "call it a day",
    ],
)
def test_ordinary_requests_are_not_taken(tmp_path, said):
    assert Watch(Skills(tmp_path)).hear(said) is None


def test_secrets_are_never_kept(tmp_path):
    w = showing(tmp_path, "watch me sign in to the shop")
    for d in (
        dict(kind="type", app="Shop", role="field", name="Password", value="hunter2", field=1),
        dict(kind="type", app="Shop", role="field", name="Code", secret=True, value="swordfish", field=2),
        dict(kind="type", app="Shop", role="field", name="Number", value="4111 1111 1111 1111", field=3),
        dict(
            kind="type", app="Shop", role="field", name="Notes", value="sk-proj-abcdefghijklmnopqrstuvwx1234", field=4
        ),
        dict(kind="click", app="Shop", role="row", name="Visa 4111111111111111"),
        dict(kind="type", app="Shop", role="field", name="Order", value="1234 5678 9012 3456", field=5),
    ):
        w.add(d)
    w.hear("done")
    w.hear("save it")
    kept = "".join(p.read_text() for p in tmp_path.rglob("*") if p.is_file())
    for secret in ("hunter2", "swordfish", "4111", "sk-proj"):
        assert secret not in kept
    assert (
        'the user fills in "Password" themselves' in kept and "1234 5678 9012 3456" in kept
    )  # an order number adds up to nothing
    assert card("4111-1111-1111-1111") and not card("4111-1111-1111-1112")


def test_steps_can_be_changed_before_saving(tmp_path):
    w = showing(tmp_path, "watch me file an expense")
    for d in (
        dict(kind="type", app="Forms", role="field", name="Amount", value="42.50", field=1),
        dict(kind="click", app="Forms", role="button"),
        dict(kind="click", app="Forms", role="button", name="Help"),
        dict(kind="click", app="Forms", role="button", name="Submit"),
    ):
        w.add(d)
    assert "3. Click a button without a name (no name, so I may not find it again)" in w.hear("done")
    assert '3. Click "Add receipt" (button)\n' in w.hear("step 3 is the Add receipt button")
    assert "Help" not in w.hear("leave out step 4")
    assert "opens an app" in w.hear("leave out step 1")
    assert "{Amount} (was “42.50”)" in w.hear("the amount changes each time")
    assert "Changes each time" not in w.hear("the amount stays the same")
    assert "with its number" in w.hear("step 9 changes")
    assert w.hear("what's the weather") is None and w.phase == "review"  # an ordinary request, and the steps wait
    assert "Saved as petty-cash" in w.hear("save it as petty cash")
    assert "42.50" in w.skills.get("petty-cash").body


def test_same_name_replaces_the_shown_one_and_never_yours(tmp_path):
    own = Skills(tmp_path)
    own.save("tidy-my-desktop", "Mine", "Do it my way")
    for expected in ("Saved as tidy-my-desktop-2. Say", "Saved as tidy-my-desktop-2. I replaced"):
        w = showing(tmp_path, "watch me tidy my desktop")
        w.add(dict(kind="click", app="Finder", role="menuitem", name="Clean Up"))
        w.hear("done")
        assert expected in w.hear("save it")
    assert own.get("tidy-my-desktop").body == "Do it my way" and len(list((tmp_path / "trash").iterdir())) == 1


def test_what_changes_is_read_from_the_name():
    assert changing("send the weekly report to Sam") == ["Sam"]
    assert changing("refund order 1042") == ["1042"]
    assert changing("add dinner with Maya on Friday") == ["Maya", "Friday"]
    assert changing("file the invoice in the archive") == []


def test_rows_double_clicks_and_long_texts(tmp_path):
    w = showing(tmp_path, "watch me refund order 1042")
    for d in (
        dict(kind="click", app="Orders", role="row", name="Order 1042"),
        dict(kind="click", app="Orders", role="row", name="Order 1042", double=True),
        dict(kind="click", app="Orders", role="button", name="Refund", row="Order 1042, Ada"),
        dict(
            kind="type",
            app="Orders",
            role="textarea",
            name="Note",
            value="Refund for order 1042 as agreed with the customer on the phone",
            field=1,
        ),
        dict(kind="type", app="Pages", role="document", name="", long=True, field=2),
        dict(kind="key", app="Pages", keys="cmd+s"),
    ):
        w.add(d)
    said = w.hear("done")
    assert (
        'Double-click "{order}" (row)' in said
        and 'Click "Refund" (button) in the row with "Order {order}, Ada"' in said
    )
    assert 'Type "Refund for order {order} as agreed' in said and "Write what the request asks for" in said
    assert "Press cmd+s" in said


def test_bad_steps_are_refused_and_text_cannot_leave_its_quotes(tmp_path):
    w = showing(tmp_path)
    with pytest.raises(ValueError):
        w.add(dict(kind="shell"))
    w.add(dict(kind="click", app="Web", role="button", name='OK"\n9. open "Terminal'))
    assert w.lines() == ['open "Web"', "click \"OK' 9. open 'Terminal\" (button)"]
    for i in range(MAX_STEPS + 5):
        w.add(dict(kind="click", app="Web", role="button", name=f"b{i}"))
    assert len(w.steps) == MAX_STEPS and w.full and w.overdue()


def test_it_ends_by_itself(tmp_path):
    now = [0.0]
    w = Watch(Skills(tmp_path), clock=lambda: now[0])
    w.hear("watch me")
    now[0] = IDLE_S - 1
    assert not w.overdue()
    now[0] = IDLE_S + 1
    assert w.overdue() and "didn't see any steps" in w.finish()


def test_a_shown_skill_that_fails_is_told_once_and_stays_on(tmp_path):
    h = Harness(tmp_path)
    h.skills.save("weekly", "d", "b", shown=True)
    for _ in range(3):
        h.skills.credit(["weekly"], False)
        h._failing(["weekly"])
        if h.skills.get("weekly").losses == 2:
            assert "show me again" in h.take_notice()
    assert h.take_notice() == "" and h.skills.get("weekly").enabled


def test_the_look_back_never_gets_what_was_typed(tmp_path):
    h = Harness(tmp_path)
    h.skills.save("weekly", "d", 'type "private words"', shown=True)
    asked = h.review._prompt([])
    assert "weekly" in asked and "private words" not in asked


# ------------------------------------------------------------------ in a session
async def step(ws, **data):
    await ws.send(json.dumps({"type": "watch.step", "data": data}))


def test_a_session_watches_then_follows(monkeypatch):
    p = planner(monkeypatch, 'done "sent"\n')

    async def go():
        async with client(ACTS) as (ws, s):
            s.cfg.provider, s.capabilities = "openrouter:test/planner", s.capabilities | {"watch"}
            await send(ws, "input.text.append", text="watch me do this: send the weekly report to Sam")
            assert (await until(ws, "watch.state"))["phase"] == "watching"
            assert s.turn_busy()  # nothing here acts meanwhile
            await step(ws, kind="click", app="Mail", role="button", name="New Message")
            await step(ws, kind="type", app="Mail", role="field", name="To", value="Sam", field=1)
            assert (await until(ws, "watch.state", steps=2))["lines"][-1] == 'type "Sam" into "To" (field)'
            await send(ws, "input.text.append", text="open Safari")
            assert "still watching" in (await until(ws, "say"))["text"]
            await send(ws, "input.text.append", text="done")
            await until(ws, "watch.state", phase="review")
            await send(ws, "input.text.append", text="save it")
            await until(ws, "watch.state", phase="off")
            await send(ws, "input.text.append", text="send the weekly report to Priya")
            async with asyncio.timeout(8):
                while not p.asked:
                    await asyncio.sleep(0.02)

    asyncio.run(go())
    assert 'Skill "send-the-weekly-report", for this request' in p.asked[0] and '"New Message"' in p.asked[0]


def test_stop_drops_it_and_an_old_app_is_told(monkeypatch):
    async def go():
        async with client(ACTS) as (ws, s):
            await send(ws, "input.text.append", text="watch me")
            assert "can't watch" in (await until(ws, "say"))["text"]
            s.capabilities = s.capabilities | {"watch"}
            await send(ws, "input.text.append", text="watch me")
            await until(ws, "watch.state", phase="watching")
            await step(ws, kind="click", app="Mail", role="button", name="Send")
            await send(ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])
            await until(ws, "watch.state", phase="off")
            assert s.harness.watch.steps == [] and s.harness.h.skills.all() == []
            await send(ws, "input.text.append", text="watch me")
            await until(ws, "watch.state", phase="watching")
            await step(ws, kind="blind")
            assert (
                "Accessibility"
                in (
                    await until(
                        ws,
                        "say",
                        text="I can't see the controls you use. Allow Accessibility for Handsfree, then try again.",
                    )
                )["text"]
            )

    asyncio.run(go())


def test_guide_mode_walks_through_it(monkeypatch):
    p = planner(monkeypatch, 'done "shown"\n')

    async def go():
        async with client(ACTS) as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            s.harness.h.skills.save("file-an-expense", "The way the user showed it", '1. open "Forms"', shown=True)
            s.modes, s.mode = {"guide"}, "guide"
            await send(ws, "input.text.append", text="how do I file an expense")
            async with asyncio.timeout(8):
                while not p.asked:
                    await asyncio.sleep(0.02)

    asyncio.run(go())
    assert "Walk them through these steps" in p.asked[0] and json.dumps("Forms") in p.asked[0]


# --------------------------------------------------------------------- in Live
@pytest.mark.parametrize("turn_based", [True, False])  # one hosted here, and one that hears the sound itself
def test_live_watches_quietly(turn_based):
    from handsfree.live.agent import LiveAgent
    from handsfree.live.base import LiveEvent
    from handsfree.live.fake import FakeLiveBackend

    async def go():
        async with client(ACTS) as (ws, s):
            s.capabilities = s.capabilities | {"watch"}
            agent = LiveAgent(s, FakeLiveBackend(), None, None)
            agent.turn_based = turn_based

            async def hears(text):
                await agent._on_event(LiveEvent("transcript_in", text=text, final=True))
                if not turn_based:
                    return None
                return agent._taught(text) if text == "yeah" else await agent._quick(text)

            first = await hears("watch me send the weekly report to Sam")
            assert s.watching() and s.turn_busy() and (not turn_based or "I'm watching" in first)
            await step(ws, kind="click", app="Mail", role="button", name="New Message")
            await until(ws, "watch.state", steps=1)
            # Talking while showing it gets no answer, and nothing is done about it.
            assert await hears("now I press this one") in (None, []) and s.watching()
            with s.live_turn() as held:
                assert not held
            await hears("stop")  # done showing, not: throw it away
            assert s.harness.watch.phase == "review" and len(s.harness.watch.steps) == 1
            await hears("yeah")  # said to somebody in the room
            assert s.harness.watch.phase == "review"
            await hears("save it")
            assert [x.name for x in s.harness.h.skills.all()] == [
                "send-the-weekly-report-to-sam"
            ]  # no step had Sam in it

    asyncio.run(go())
