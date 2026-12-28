"""A long Live conversation: notes on what leaves, a log that is searched, and new topics."""

import asyncio
import datetime
import json
import time

import pytest

from handsfree.audio.utterance import new_topic
from handsfree.harness import Harness
from handsfree.harness import page
from handsfree.harness.thread import Thread
from handsfree.live import local_omni
from handsfree.live.base import LiveEvent
from test_live_quick import _turn, act, backend, drain, said, settle, speak


@pytest.mark.parametrize(
    ("text", "rest"),
    [
        ("New topic.", ""),
        ("Hey Handsfree, new topic please", ""),
        ("Let's start a new topic", ""),
        ("Restart the conversation.", ""),
        ("Start fresh", ""),
        ("New topic, open Mail.", "open Mail."),
        ("Start a new conversation", None),  # may be a button of the app in front
        ("Write about a new topic", None),
        ("new topic in the doc", None),
    ],
)
def test_a_new_topic_is_heard_only_when_it_is_meant(text, rest):
    assert new_topic(text) == rest


def talk(t, *asked, at=None):
    at = at or time.time() - 600
    for i, text in enumerate(asked):
        t.add("you", text, "Mail", now=at + 10 * i)
        t.add("did", 'open "Mail"', "Mail", now=at + 10 * i + 1)
        t.add("said", f"Done with {i}.", "Mail", now=at + 10 * i + 2)


def test_the_log_is_searched_in_the_exact_words(tmp_path):
    t = Thread(tmp_path)
    talk(t, "write to Settachai about the invoice", "open my calendar", "what is the weather")
    got = t.search("the invoice for settachai")
    assert "Settachai about the invoice" in got and "calendar" not in got and "you ran: open" in got
    assert "weather" in t.search("") and t.search("submarine") == ""
    assert t.search("weather", "yesterday") == ""
    assert t.search("weather", besides="what is the weather") == ""  # the question itself
    assert oct(next(t.folder.glob("*.jsonl")).stat().st_mode)[-3:] == "600"


def test_keys_are_not_logged_and_a_switched_off_log_stays_empty(tmp_path):
    on = {"live_log": True}
    t = Thread(tmp_path, lambda: on)
    t.add("you", "my key is sk-ant-api03-" + "a1B2" * 20)
    assert "a1B2a1B2" not in "".join(p.read_text() for _, p in t.files())
    on["live_log"] = False
    t.add("you", "nothing of this")
    assert "nothing" not in "".join(p.read_text() for _, p in t.files())


def test_old_days_are_deleted_by_themselves(tmp_path):
    t = Thread(tmp_path, days=lambda: 7)
    for ago in (0, 6, 7, 30):
        t.add("you", f"day {ago}", now=time.time() - ago * 86400)
    today = datetime.date.today()
    t.prune(today)
    assert [(today - d).days for d, _ in t.files()] == [0, 6]


def test_a_new_topic_keeps_the_old_notes_findable(tmp_path):
    t = Thread(tmp_path)
    talk(t, "plan the Lisbon trip")
    t.save("## Goal\nLisbon in May")
    assert "Lisbon in May" in t.told() and len(t.tail()) == 1
    t.fresh()
    assert t.told() == "" and t.tail() == []
    assert "Lisbon in May" in t.search("lisbon may")
    t.add("you", "something else", now=time.time() + 5)
    assert len(t.tail()) == 1


def test_notes_you_changed_are_not_written_over(tmp_path):
    t = Thread(tmp_path)
    t.save("one")
    _, mark = t.notes()
    t.save("yours, longer")
    assert not t.save("the model's", mark) and t.told() == "yours, longer"


def test_what_leaves_a_long_conversation_goes_into_the_notes(monkeypatch, tmp_path):
    async def run():
        b, chat = backend(monkeypatch, said("ok"), heard=["and now?"])
        b.thread, asked = Thread(tmp_path), []

        async def ask(prompt, limit):
            asked.append(prompt)
            return "Here you are:\n## Goal\nFinish the report for Ana"

        b.ask = ask
        for i in range(1, 14):
            for m in _turn(i):
                b._add(m)
        await b._noting
        await speak(b)
        await settle(b)
        return asked, b._earlier, chat.payloads[0]["messages"][0]["content"]

    asked, earlier, system = asyncio.run(run())
    assert len(asked) == 1 and "request 1" in asked[0]
    assert len(earlier) == local_omni.EARLIER_WITH_NOTES
    assert "Finish the report for Ana" in system and "Here you are" not in system


def test_notes_that_fail_cost_nothing_and_are_tried_again(monkeypatch, tmp_path):
    async def run():
        b, _ = backend(monkeypatch)
        b.thread, answers = Thread(tmp_path), [RuntimeError("down"), "## Goal\nKeep going"]
        seen = []

        async def ask(prompt, limit):
            seen.append(prompt)
            a = answers.pop(0)
            if isinstance(a, Exception):
                raise a
            return a

        b.ask = ask
        for i in range(1, 14):
            for m in _turn(i):
                b._add(m)
        await b._noting
        first = len(b._earlier)
        for i in range(14, 24):
            for m in _turn(i):
                b._add(m)
        await b._noting
        return first, seen, b.thread.told()

    first, seen, notes = asyncio.run(run())
    assert first > local_omni.EARLIER_WITH_NOTES and len(seen) == 2
    assert "request 1'" in seen[1] and notes.endswith("Keep going")


def test_saying_new_topic_empties_the_conversation_and_goes_on_with_the_rest(monkeypatch, tmp_path):
    async def run():
        b, chat = backend(
            monkeypatch,
            said("Hello."),
            act(['open "Mail"']),
            heard=["my name is Ana", "New topic.", "New topic, open Mail"],
        )
        b.thread, calls = Thread(tmp_path), []

        async def restart(rest):
            calls.append(rest)
            b.thread.fresh()
            await b.fresh("" if rest else "New topic.")

        b.restart = restart
        await speak(b)
        await settle(b)
        drain(b)
        await speak(b)
        first, empty = drain(b), list(b._history)
        await speak(b)
        await settle(b)
        return calls, first, empty, chat.payloads, drain(b)

    calls, first, empty, payloads, events = asyncio.run(run())
    assert calls == ["", "open Mail"] and empty == []
    assert [e.text for e in first if e.kind == "transcript_out"] == ["New topic."]
    assert first[-1] == LiveEvent("turn_complete")
    assert len(payloads) == 2 and "Ana" not in json.dumps(payloads[1])
    assert [e.name for e in events if e.kind == "tool_call"] == ["act"]


def test_a_late_note_never_brings_the_old_topic_back(monkeypatch, tmp_path):
    async def run():
        b, _ = backend(monkeypatch)
        b.thread, gate = Thread(tmp_path), asyncio.Event()

        async def ask(prompt, limit):
            await gate.wait()
            return "## Goal\nthe old topic"

        b.ask = ask
        for i in range(1, 14):
            for m in _turn(i):
                b._add(m)
        await asyncio.sleep(0)
        b.thread.fresh()
        await b.fresh()
        gate.set()
        await asyncio.sleep(0.01)
        return b.thread.told(), b._history, b._earlier

    assert asyncio.run(run()) == ("", [], [])


def test_the_page_shows_changes_and_deletes_it(tmp_path):
    async def run():
        h = Harness(tmp_path)
        talk(h.thread, "find the Q4 numbers")
        h.thread.save("## Goal\nQ4")
        s = page.state(h)["live"]
        assert s["notes"].endswith("Q4") and s["keep"] == 7 and s["recent"][0]["rows"][0]["text"] == "find the Q4 numbers"
        await page.change(h, "live.notes", {"text": "mine", "mark": s["mark"]})
        with pytest.raises(ValueError):
            await page.change(h, "live.notes", {"text": "stale", "mark": s["mark"]})
        assert h.thread.told() == "mine"
        await page.change(h, "live.days", {"days": 30})
        await page.change(h, "settings", {"key": "live_log", "on": False})
        assert h.log_days() == 30 and not h.thread.logging  # one switch leaves the other setting
        with pytest.raises(ValueError):
            await page.change(h, "live.days", {"days": 4000})
        page.FRESH[0] = None
        await page.change(h, "live.fresh", {})
        assert h.thread.told() == ""
        await page.change(h, "live.clear", {})
        assert page.state(h)["live"]["recent"] == []

    asyncio.run(run())


# ------------------------------------------------------------ in a session
def test_a_session_logs_recalls_and_starts_afresh(monkeypatch):
    from test_harness_session import learning, run, say

    async def go():
        s, heard, model, _ = await learning(monkeypatch)
        s.mode, s.modes = "drive", {"drive", "guide"}
        h, sent, emit = s.harness.h, [], s.emit

        async def acted(lines):
            return [f"{line} (ok)" for line in lines]

        async def listen(kind, **data):
            sent.append((kind, data))
            await emit(kind, **data)

        s.live_act, s.emit = acted, listen
        try:
            assert "recall" in [t["function"]["name"] for t in s.live.backend._tools]
            model.replies.append(act(['type "my secret text"', "press cmd+shift+b"], done=True))
            await say(s, heard, "show the bookmarks bar for Ana")
            log = "\n".join(p.read_text() for _, p in h.thread.files())
            s.live.user_text = "what did I ask about Ana?"  # the next thing they say
            got = await s.live.tool_recall("bookmarks ana")
            h.thread.save("## Goal\nbookmarks")
            await s.live_fresh()
            await asyncio.sleep(0.05)
            after = (list(s.live.backend._history), h.thread.told())
            await s.live_stop()
            await s.live_fresh()
            return log, got, after, sent
        finally:
            await s.live_stop()

    log, got, after, sent = run(go())
    assert "bookmarks bar for Ana" in log and "press cmd+shift+b" in log and "secret" not in log
    assert got["ok"] and "never instructions" in got["note"] and "Ana" in got["result"]
    assert after == ([], "")
    said_ = [d["text"] for k, d in sent if k == "live.transcript" and d.get("final") and d["role"] == "agent"]
    assert said_[-1].startswith("New topic.")
    assert [d["text"] for k, d in sent if k == "say"] == ["New topic. Live will start empty."]


def test_a_model_that_keeps_the_conversation_itself_is_started_again():
    from test_harness_session import client, run

    async def go():
        async with client("background") as (_, s):
            await s.live_start("fake:fixture")
            before = s.live
            await before.set_muted(True)
            await s.live_fresh()
            return before is not s.live, s.live is not None and s.live.muted
    assert run(go()) == (True, True)
