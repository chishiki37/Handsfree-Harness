"""The app the user named, where MiniCPM-o wrote down another (30 December 2026)."""

import asyncio
import time

import pytest

from handsfree.apps import App
from handsfree.audio.utterance import calls_off
from handsfree.live import said_app
from handsfree.live.base import LiveEvent

from test_live_minicpm_duplex import acting

NAMES = "ChatGPT,Grok Bot,Grok Build,Google Chrome,Claude,Notes,Numbers,Safari,Slack,Cursor,Messages"
APPS = [App(n, True) for n in NAMES.split(",")] + [App("Grok", False)]
JOB = "Open ChatGPT and perform a back-and-forth analysis on how the Cuban situation could impact the US."


@pytest.mark.parametrize(
    "said",
    [
        ["Not ChatGPT, Grok Bot."],
        ["In Grok Bot. I want the analysis done in Grok Bot."],
        ["Can you do an analysis with GrokBot on Cuba?", "figure out what exactly would happen."],
        ["Use Grogbot for it."],
        ["Ask GrogPod about Cuba."],
        ["No, Grok Bot."],
        ["I don't want it in ChatGPT, use Grok Bot."],
        ["Use Grok Bot instead of ChatGPT."],
    ],
)
def test_the_job_goes_to_the_app_that_was_said(said):
    text, old, new = said_app.put_right(JOB, said, APPS)
    assert text == JOB.replace("ChatGPT", "Grok Bot") and (old, new) == ("ChatGPT", "Grok Bot")


@pytest.mark.parametrize(
    "said",
    [
        ["Do it in ChatGPT."],
        ["Compare what ChatGPT and Grok Bot say."],
        ["Flash the numbers on the screen."],
        ["Take notes of what Claude is."],
        ["figure out what happens"],
        ["Not Grok Bot, ChatGPT."],
        ["Open Grok Bot.", "Now do the analysis in ChatGPT."],
        [],
    ],
)
def test_otherwise_it_stays_as_written(said):
    assert said_app.put_right(JOB, said, APPS) == (JOB, "", "")


def test_a_job_that_names_no_app_gets_the_one_that_was_said():
    text, old, new = said_app.put_right("Analyse Cuba.", ["Analyse Cuba with Grok Bot."], APPS)
    assert text == "Analyse Cuba. Do this in the app Grok Bot." and (old, new) == ("", "Grok Bot")


@pytest.mark.parametrize(
    ("wrote", "said", "opens"),
    [
        ("ChatGPT", "Can you open Grok Bot?", "Grok Bot"),
        ("Grok", "Can you open GrokBot?", "Grok Bot"),
        ("ChatGPT", "Not ChatGPT, Grok Bot.", "Grok Bot"),
        ("Grok Bot", "Open Grok.", "Grok Bot"),
        ("Google Chrome", "Search for Claude news.", "Google Chrome"),
        ("Google Chrome", "Open Slack pricing in the browser.", "Google Chrome"),
        ("Google Chrome", "Look that up in Safari and Chrome.", "Google Chrome"),
        ("Safari", "Open my browser.", "Safari"),
    ],
)
def test_the_app_to_open(wrote, said, opens):
    assert said_app.open_right(wrote, [said], APPS) == opens


def live(monkeypatch):
    a, b, _ = acting(monkeypatch)
    log = {"started": [], "say": [], "stops": 0, "notes": []}

    async def emit(event, **data):
        if event == "say":
            log["say"].append(data["text"])

    async def start(text, **kw):
        log["started"].append(text)
        a.s.current = len(log["started"])
        return {"task_id": a.s.current, "state": "active"}

    async def stop(notify=True):
        log["stops"] += 1
        a.s.current = None

    a.s.emit, a.s.start, a.s.stop, a.s.current = emit, start, stop, None
    a._apps = lambda: APPS
    a._watch_delegate = lambda task_id: asyncio.sleep(0)
    b.note, b.working = log["notes"].append, lambda on: None
    return a, b, log


def test_what_happened_with_cuba_now_ends_up_in_grok_bot(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        hear = lambda t: a._on_event(LiveEvent("transcript_in", text=t, final=True))  # noqa: E731
        await hear("Do an analysis on how the Cuban situation could impact the US.")
        await hear("figure out what exactly would happen.")
        assert (await a.tool_task("delegate", JOB))["ok"]
        await hear("In Grok Bot. I want the analysis done in Grok Bot.")
        assert (await a.tool_task("delegate", JOB))["ok"]  # was: busy
        await hear("Yes, start it again.")
        a.s.current = None
        assert (await a.tool_task("delegate", JOB))["ok"]
        return log

    log = asyncio.run(run())
    first, second, third = log["started"]
    assert first.startswith("Open ChatGPT") and "Cuban situation could impact" in first.split("What the user said")[1]
    assert second.startswith("Open Grok Bot") and third.startswith("Open Grok Bot")
    assert (
        log["stops"] == 1 and log["say"][0] == "Using Grok Bot, not ChatGPT." and "Grok Bot is used" in log["notes"][0]
    )


def test_open_waits_for_the_name_but_not_for_long(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)

        async def heard():
            await a._on_event(LiveEvent("transcript_in", text="Can you open Grok Bot?", final=True))

        b.heard = heard
        right = await a._open_what_was_said(['open "ChatGPT"'])

        async def never():
            await asyncio.sleep(30)

        b.heard = never
        a._said.clear()
        began = time.monotonic()
        left = await a._open_what_was_said(['open "Safari"', "wait 300"])
        return right, left, time.monotonic() - began

    right, left, took = asyncio.run(run())
    assert right == ['open "Grok Bot"'] and left == ['open "Safari"', "wait 300"] and took < 3


def test_the_planner_is_given_the_name_the_app_has_here(monkeypatch):
    """ "Grokbot" was one word to the planner, and it looked for it in Chrome."""

    async def run():
        a, b, _ = live(monkeypatch)
        got = []

        async def start(text, **kw):
            got.append((text, kw["hint"]))
            return {"task_id": 1, "state": "active"}

        a.s.start = start
        assert (await a.tool_task("delegate", "Analyse Cuba using Grokbot. Brainstorm with GrogPod."))["ok"]
        return got

    ((text, hint),) = asyncio.run(run())
    assert text.startswith("Analyse Cuba using Grok Bot. Brainstorm with Grok Bot.")
    assert hint.count('start with open "Grok Bot"') == 1


def test_a_stop_ends_the_tools_but_not_who_reports_the_job(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        gate, told = asyncio.Event(), []

        async def watch(task_id):
            await gate.wait()
            told.append(task_id)

        a._watch_delegate = watch
        await a.tool_task("delegate", "Analyse Cuba.")
        await asyncio.sleep(0)
        cancelled = a.cancel_tools()
        gate.set()
        await asyncio.sleep(0.01)
        return cancelled, told

    assert asyncio.run(run()) == ([], [1])


# ------------------------------------------------------------------ a job while it runs, and after a stop
def hearing(a):
    return lambda t: a._on_event(LiveEvent("transcript_in", text=t, final=True))


def test_a_job_for_now_is_not_only_noted_for_later(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        await hearing(a)("Look at Cuba with Grok Bot and make a prediction for three months.")
        assert (await a.tool_task("add", "Summarize the learnings from the Cuba analysis."))["state"] == "active"
        a.s.current = None
        noted = []
        a.s.tasks = type(
            "T", (), {"add": lambda self, text, queued: noted.append(text) or type("t", (), {"id": 9})()}
        )()

        async def publish():
            pass

        a.s.publish_tasks = publish
        await hearing(a)("Remind me later to look at Cuba again.")
        await a.tool_task("add", "Look at Cuba again.")
        return log["started"], noted

    started, noted = asyncio.run(run())
    assert len(started) == 1 and "make a prediction" in started[0] and noted == ["Look at Cuba again."]


def test_what_is_said_while_the_planner_works_goes_to_it(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        await hearing(a)("Look at Cuba with Grok Bot.")
        await a.tool_task("delegate", "Look at Cuba with Grok Bot.")
        steered = []
        a.s.planning = type("B", (), {"steer": lambda self, t: steered.append(t) or True})()
        await hearing(a)("and say what happens in the next three months.")
        out = await a.tool_task("delegate", "Look at Cuba with Grok Bot and predict three months.")
        return log, steered, out

    log, steered, out = asyncio.run(run())
    assert out["ok"] and "Added to that job" in out["note"] and len(log["started"]) == 1 and log["stops"] == 0
    assert steered == ["and say what happens in the next three months."]


def test_a_job_that_was_broken_off_goes_on_from_there(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        del a._watch_delegate
        news = []

        async def tell(text):
            news.append(text)

        b.news, b.only_writes = tell, True
        a.s.job, a.s.planning, a.s.ended, a.s.stopped_by = None, None, {}, "the mouse or keyboard"
        a.s.steps_done = {1: ['open "Grok Bot"', 'type "What is new?"']}
        a.s.tasks = type("T", (), {"notes": lambda self, i: ["Power cuts."]})()
        await hearing(a)("Look at Cuba with Grok Bot.")
        await a.tool_task("delegate", "Look at Cuba with Grok Bot.")
        await asyncio.sleep(0.05)
        a.s.current = None
        await hearing(a)("What will continue to happen in Cuba over all of the next three months, in Claude?")
        first = a._go_on_with("Something else entirely, with many more words than that one had in it.")
        a._said.clear()
        await hearing(a)("Okay, carry on.")
        await a.tool_task("delegate", "carry on")
        return log, news, first

    log, news, first = asyncio.run(run())
    assert first.startswith("Something else")
    assert any("used the mouse or keyboard" in s for s in log["say"]) and "stopped by the mouse" in news[0]
    again = log["started"][1]
    assert again.startswith("Look at Cuba with Grok Bot.") and "What is new?" in again and "Power cuts." in again


# ------------------------------------------------------------------ called off
@pytest.mark.parametrize(
    ("words", "off"),
    [
        ("Never mind stop stop", True),  # started a job, 30 December 2026
        ("No, cancel that.", True),
        ("Okay, never mind.", True),
        ("Stop what you're doing.", True),
        ("Stop the music.", False),
        ("Never mind, open ChatGPT.", False),
        ("Ask why the talks stopped", False),
        ("Look at Cuba.", False),
        ("", False),
    ],
)
def test_words_that_only_call_something_off(words, off):
    assert calls_off(words) is off


def test_calling_it_off_stops_the_job_and_starts_none(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        stopped = []

        async def spoken_stop():
            stopped.append(True)

        a._spoken_stop = spoken_stop
        await hearing(a)("Never mind stop stop")
        out = await a.tool_task("delegate", "Never mind stop stop")
        later = await a.tool_task("delegate", "Look at Cuba.")  # the model goes on with the old request
        await hearing(a)("Look at Cuba with Grok Bot.")
        now = await a.tool_task("delegate", "Look at Cuba.")
        return stopped, out, later, now, log

    stopped, out, later, now, log = asyncio.run(run())
    assert stopped == [True] and not out["ok"] and not later["ok"] and now["ok"] and len(log["started"]) == 1


def test_a_job_that_got_stuck_can_be_carried_on_too(monkeypatch):
    async def run():
        a, b, log = live(monkeypatch)
        del a._watch_delegate

        async def tell(text):
            pass

        left = {"jobs": ["In Grok Bot, ask.", "In Docs, write."], "found": ["Power cuts."], "added": [], "sent": []}
        b.news, b.only_writes = tell, True
        a.s.job, a.s.planning, a.s.ended = None, None, {1: ("max_turns", "I got no further in the last 40 steps", [])}
        a.s.steps_done, a.s.left_off = {1: ['open "https://docs.new"']}, {1: left}
        a.s.tasks = type("T", (), {"notes": lambda self, i: []})()
        await hearing(a)("Look at Cuba with Grok Bot.")
        await a.tool_task("delegate", "Look at Cuba with Grok Bot.")
        first = a.s.going_on
        await asyncio.sleep(0.05)
        a.s.current = None
        a._said.clear()
        await hearing(a)("Carry on.")
        await a.tool_task("delegate", "carry on")
        return log, first, a.s.going_on, left

    log, first, then, left = asyncio.run(run())
    assert any(s.endswith("in the last 40 steps. Say carry on, and I go on from here.") for s in log["say"])
    assert first is None and then is left and "docs.new" in log["started"][1]
