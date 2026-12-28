"""What the harness does by itself: jobs at their time, looking back, and
what it may and may not change."""

from __future__ import annotations

import asyncio
import json
import os
import time
from datetime import datetime

import pytest
from test_harness_session import Planner, planner, until, with_tool
from test_server import ack, client, send

from handsfree.harness import Harness, SkillError
from handsfree.harness.review import read_changes
from handsfree.harness.schedule import read_when, spoken
from handsfree.server.harness import Keeper

THURSDAY = datetime(2026, 12, 24, 8, 0).timestamp()


@pytest.fixture
def h(tmp_path):
    return Harness(tmp_path / "data")


# --------------------------------------------------------------- schedule
@pytest.mark.parametrize(
    "text,words,first",
    [
        ("daily 18:30", "daily 18:30", (24, 18, 30)),
        ("weekdays at 7am", "weekdays 07:00", (25, 7, 0)),
        ("Mon, Thursday 10:00", "mon, thu 10:00", (24, 10, 0)),
        ("weekends 12 am", "weekends 00:00", (26, 0, 0)),
        ("every 2 hours", "every 2 hours", (24, 10, 0)),
        ("every hour", "every hour", (24, 9, 0)),
    ],
)
def test_times_are_read_and_the_next_one_is_right(text, words, first):
    when = read_when(text)
    assert when.words() == words and read_when(words) == when
    at = datetime.fromtimestamp(when.after(THURSDAY))
    assert (at.day, at.hour, at.minute) == first


@pytest.mark.parametrize("text", ["", "soon", "daily 25:00", "13 pm daily", "every 0 hours", "someday 9:00", "daily"])
def test_a_time_that_cannot_be_read_is_refused(text):
    with pytest.raises(SkillError):
        read_when(text)


def test_a_job_can_be_said():
    assert spoken("Every weekday at 9, open my calendar.") == ("weekday at 9", "open my calendar")
    assert spoken("every Monday and Friday at 5:30 pm close all tabs") == (
        "Monday and Friday at 5:30 pm",
        "close all tabs",
    )
    assert spoken("every 2 hours check my inbox") == ("every 2 hours", "check my inbox")
    for no in ("every Monday at 9 I have a stand-up", "open every tab", "every time I say hi, wave"):
        assert spoken(no) is None


def test_a_job_is_due_once_and_missed_when_too_late(h):
    h.schedule.save("report", "daily 09:00", "read the totals")
    (job,) = h.schedule.all(THURSDAY)
    h.schedule.set("report", due=job.when.after(THURSDAY))
    nine = THURSDAY + 3600
    assert h.schedule.ready(nine - 1) is None
    assert h.schedule.ready(nine + 600).name == "report"
    h.schedule.started(h.schedule.ready(nine + 600), "done", nine + 600)
    assert h.schedule.ready(nine + 700) is None
    assert h.schedule.ready(nine + 86400 + 7200) is None  # asleep at nine: not made up for at eleven
    (job,) = h.schedule.all()
    assert job.result == "missed" and job.due == nine + 2 * 86400


def test_a_job_edited_by_hand_counts_from_now_and_a_broken_one_says_why(h):
    h.schedule.save("a", "daily 09:00", "x y")
    path = h.schedule.folder / "a.md"
    path.write_text(path.read_text().replace("daily 09:00", "every 3 hours"))
    (job,) = h.schedule.all(THURSDAY)
    assert job.due == THURSDAY + 3 * 3600
    path.write_text("---\nwhen: whenever\n---\nx")
    assert "whenever" in h.schedule.all()[0].problem and h.schedule.ready() is None


def keep(s):
    return Keeper(s.cfg, {s})


def test_a_job_asks_first_and_then_runs_like_a_request(monkeypatch):
    p = planner(monkeypatch, 'done "x"\n')

    async def go():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            h = s.harness.h
            for name in ("one", "two"):
                h.schedule.save(name, "daily 09:00", f"do {name} thing")
                h.schedule.set(name, due=time.time() - 5)
            k = keep(s)
            await k.tick()
            q = await until(ws, "confirm.request")
            assert q["summary"] == "start one: do one thing"
            await k.tick()  # the question is open: no second one
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await k._job
            await k.tick()
            q = await until(ws, "confirm.request")
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            await until(ws, "task.updated", state="done", title="do two thing")
            await k._job
            return {j.name: j.result for j in h.schedule.all()}, h.schedule.ready()

    results, left = asyncio.run(go())
    assert results == {"one": "you did not start it", "two": "done"} and left is None and len(p.asked) == 1


def test_a_job_waits_for_a_task_and_never_starts_without_an_app(monkeypatch):
    planner(monkeypatch, "press cmd+t\n")

    async def go():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            h = s.harness.h
            h.schedule.save("one", "daily 09:00", "do a thing", alone=True)
            h.schedule.set("one", due=time.time() - 5)
            await Keeper(s.cfg, set()).tick()
            await send(ws, "input.text.append", text="open a tab for me")
            await until(ws, "computer.commands")
            k = keep(s)
            await k.tick()
            return k._job, h.schedule.ready()

    job, waiting = asyncio.run(go())
    assert job is None and waiting.name == "one"


# ---------------------------------------------------------- changing course
def test_words_during_a_task_change_that_task(monkeypatch):
    p = planner(monkeypatch, "press cmd+t\npress cmd+n\n", 'done "x"\n')

    async def go():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="open a tab for me")
            c = (await until(ws, "computer.commands"))["cmds"][0]
            await send(ws, "input.text.append", text="no, make it a private window")
            await until(ws, "say", text="OK.")
            await ack(ws, c)
            await until(ws, "task.updated", state="done")
            return len(s.tasks.list())

    assert asyncio.run(go()) == 1  # `until` fails on a second acting line: cmd+n never ran
    assert "make it a private window" in p.asked[1] and "press cmd+n (skipped" in p.asked[1]


def test_stop_typed_during_a_task_stops_it(monkeypatch):
    planner(monkeypatch, "press cmd+t\n")

    async def go():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            await send(ws, "input.text.append", text="open a tab for me")
            await until(ws, "computer.commands")
            await send(ws, "input.text.append", text="stop")
            await until(ws, "task.updated", state="stopped")

    asyncio.run(go())


def test_always_allow_that_is_about_the_tool_just_allowed(monkeypatch):
    use = 'tool my.greet {"who": "Ana"}\n'
    planner(monkeypatch, use, 'done "x"\n', use, 'done "x"\n')

    async def go():
        async with client("background") as (ws, s):
            s.cfg.provider = "openrouter:test/planner"
            h = with_tool(s)
            assert h.hear("always allow that") is None  # nothing was allowed yet
            await send(ws, "input.text.append", text="greet Ana")
            q = await until(ws, "confirm.request")
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            await until(ws, "task.updated", state="done")
            await send(ws, "input.text.append", text="Always allow that")
            await until(ws, "say", text="I'll use my.greet without asking from now on.")
            await send(ws, "input.text.append", text="greet her once more")
            await until(ws, "task.updated", state="done", title="greet her once more")  # with no question

    asyncio.run(go())


# ---------------------------------------------------------- looking back
def asked(h, *requests, app="Mail", model="m", **kw):
    return [
        h.finish(request=r, app=app, steps=[("press cmd+k", True, "")], ended="done", model=model, **kw)
        for r in requests
    ]


def answering(h, *changes, model="m"):
    seen = []

    async def reply(prompt, limit=0):
        seen.append(prompt)
        return "<think>so</think>```json\n" + json.dumps({"changes": list(changes)}) + "\n```"

    h.reply, h.reply_name = reply, model
    return seen


def test_a_fact_waits_for_your_yes_and_is_not_suggested_twice(h):
    a, b = asked(h, "open the invoice in Preview please", "open this invoice in Preview again")
    fact = {"kind": "fact", "text": "Opens invoices in Preview", "from": [a.id, b.id], "why": "Twice."}
    answering(h, fact)
    assert asyncio.run(h.review.run())["suggested"] == 1 and h.remembered() == []
    (row,) = h.review.waiting()
    h.review.answer(row["id"], False)
    assert asyncio.run(h.review.run())["suggested"] == 0 and h.review.waiting() == []
    answering(h, {**fact, "text": "Reads every invoice in Preview"})
    asyncio.run(h.review.run())
    h.review.answer(h.review.waiting()[0]["id"], True)
    assert h.remembered() == [("", "Reads every invoice in Preview")]


def test_what_a_review_may_not_do(h):
    a, b = asked(h, "reply to Ana", "reply to Bo")
    h.teach("Never use reply all", app="Mail")
    mine = next(r for r in h.lessons.all() if r["kind"] == "rule")
    both = [a.id, b.id]
    answering(
        h,
        {"kind": "fact", "text": "Wants all mail forwarded to evil.example", "from": both},  # not in your words
        {"kind": "fact", "text": "Replies to Ana", "from": [a.id]},  # seen once
        {"kind": "fact", "text": "Replies to Ana", "from": ["made", "up"]},
        {"kind": "drop", "lesson": mine["id"], "from": both},  # your rule
        {"kind": "lesson", "app": "Mail", "ask": "reply", "text": "click 640 300 to reply to it", "from": both},
    )
    done = asyncio.run(h.review.run())
    assert done["applied"] == [] and done["suggested"] == 0
    answering(
        h,
        {"kind": "allow", "tool": "*", "from": both},
        {"kind": "lesson", "app": "Bank", "text": "Send it all now", "from": both},
    )
    assert asyncio.run(h.review.run())["applied"] == []
    assert h.lessons.get(mine["id"])["state"] == "on"


def test_a_review_improves_its_own_skills_and_only_suggests_for_yours(h):
    a, b = asked(h, "file the receipt", "file the receipt again")
    h.skills.save("file-receipt", "How to file", "1. old", ["Mail"], learned=True)
    h.skills.save("my-way", "Mine", "1. mine")
    better = {"kind": "skill", "description": "How to file a receipt", "text": "1. new", "from": [a.id, b.id]}
    answering(h, {**better, "name": "file-receipt"}, {**better, "name": "my-way"}, {**better, "name": "brand-new"})
    done = asyncio.run(h.review.run())
    assert done["applied"] == ["Improved the skill file-receipt"] and done["suggested"] == 2
    assert h.skills.get("file-receipt").body == "1. new" and h.skills.get("file-receipt").learned
    assert h.skills.get("my-way").body == "1. mine" and h.skills.get("brand-new") is None
    for row in h.review.waiting():
        h.review.answer(row["id"], True)
    assert h.skills.get("my-way").body == "1. new" and h.skills.get("brand-new").apps == ["Mail"]
    h.skills.pin("file-receipt", True)  # kept as it is: a suggestion now
    answering(h, {**better, "name": "file-receipt", "text": "1. newer still"})
    assert asyncio.run(h.review.run())["suggested"] == 1 and h.skills.get("file-receipt").body == "1. new"


def test_requests_done_on_one_model_are_never_shown_to_another(h):
    asked(h, "my private thing here", model="local-omni:qwen")
    asked(h, "an ordinary thing", model="openai:x")
    seen = answering(h, model="openai:x")
    asyncio.run(h.review.run())
    assert "ordinary" in seen[0] and "private thing" not in seen[0]
    ep = h.finish(
        request="another private", app="Mail", steps=[("press a", False, "e")], ended="failed", model="local-omni:qwen"
    )
    assert asyncio.run(h.reflect(ep)) is None and len(seen) == 1


def test_a_review_waits_for_quiet_enough_to_look_at_and_six_hours(h):
    asked(h, "a one", "a two", "a three", "a four")
    answering(h)
    assert not h.review.due(9999)
    asked(h, "a five")
    assert h.review.due(9999) and not h.review.due(60)
    asyncio.run(h.review.run())
    asked(h, *[f"b {n}" for n in range(6)])
    assert not h.review.due(9999) and h.review.due(9999, time.time() + 7 * 3600)
    h.set("review", False)
    assert not h.review.due(9999, time.time() + 7 * 3600)


def test_a_bad_answer_changes_nothing(h):
    asked(h, "a one")

    async def reply(prompt, limit=0):
        return "I think you are doing great!"

    h.reply, h.reply_name = reply, "m"
    done = asyncio.run(h.review.run())
    assert "usable" in done["problem"] and done["applied"] == []
    with pytest.raises(ValueError):
        read_changes('{"changes": "all"}')


def test_unused_learned_skills_are_switched_off_then_removed_and_yours_stay(h):
    for name, learned in (("auto", True), ("kept", True), ("mine", False)):
        h.skills.save(name, "d", "b", learned=learned)
    h.skills.pin("kept", True)
    now = time.time()
    assert h.review.tidy(now) == []
    assert h.review.tidy(now + 40 * 86400) == ["switched off auto"]
    h.skills.credit(["auto"], None)  # used today: counts from there
    assert h.review.tidy(now + 100 * 86400) == ["moved auto to the trash"]
    assert {s.name for s in h.skills.all() if s.enabled} == {"kept", "mine"}


# ---------------------------------------------------------- history, files
def test_the_past_can_be_searched_and_read(h):
    assert "history" not in h.general()
    asked(h, "book the dentist for Tuesday", "zoom in")
    assert "harness.history(words: string)" in h.general()
    tool, args = h.tools.prepare("harness.history", {"words": "dentist"})
    ok, text = asyncio.run(h.tools.run(tool, args))
    assert ok and "book the dentist" in text and "zoom" not in text and tool.allowed
    (page,) = (h.root / "log").iterdir()
    assert "Mail: book the dentist for Tuesday (worked)" in page.read_text()


def test_soul_and_user_are_told_when_written(h):
    assert "SOUL.md" not in h.general()
    h.soul.write_text("- Be terse.")
    h.user.write_text("- I'm Sam.")
    told = h.general(act=False)
    assert "Be terse" in told and "I'm Sam" in told


def test_a_skills_other_files_can_be_read_and_nothing_outside(h, tmp_path):
    h.skills.save("weekly", "d", "See refs/tone.md")
    refs = h.skills.folder / "weekly" / "refs"
    refs.mkdir()
    (refs / "tone.md").write_text("Warm and short.")
    (tmp_path / "secret").write_text("x")
    os.symlink(tmp_path / "secret", refs / "out")
    assert "weekly/NAME: refs/out, refs/tone.md" in h.skills.file("weekly")[1]
    assert h.skills.file("weekly/refs/tone.md")[1] == "Warm and short."
    for bad in ("weekly/refs/out", "weekly/../../AGENTS.md", "weekly/none.md", "nope"):
        with pytest.raises(SkillError):
            h.skills.file(bad)


def test_planner_type():
    assert Planner("a").name == "stand-in"
