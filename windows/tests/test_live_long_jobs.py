"""A job takes as many steps as it needs: Live does not stop to ask how to go on.
Only a request that goes nowhere ends by itself."""

from __future__ import annotations

import asyncio
import json

import pytest
from test_live_quick import act, backend, drain, said, settle, speak

from handsfree.live import local_omni


def play(monkeypatch, steps, *, last="All done.", moves=True, ok=True, heard="archive the newsletters", keep=None):
    """Runs `steps` (act lines) one after the other. `moves`: they change the screen."""

    async def run():
        replies = [act(lines, call_id=f"c{i}") for i, lines in enumerate(steps)] + [said(last)]
        b, chat = backend(monkeypatch, *replies, heard=[heard])
        screen = {"n": 0}
        b.changes = lambda: screen["n"]
        await speak(b)
        for i in range(len(steps)):
            await settle(b)
            screen["n"] += bool(moves)
            await b.send_tool_result(f"c{i}", "act", {"ok": True} if ok else {"ok": False, "error": "not there"})
        await settle(b)
        return b, chat, drain(b)

    b, chat, events = asyncio.run(run())
    return b, chat, [e.text for e in events if e.kind == "transcript_out"], [e for e in events if e.kind == "tool_call"]


def test_forty_steps_run_to_the_end_without_a_pause(monkeypatch):
    b, chat, told, calls = play(monkeypatch, [[f'click @"mail {i}"'] for i in range(40)])
    assert len(calls) == 40 and len(chat.payloads) == 41
    assert told == ["All done."] and not b._ended


def test_the_same_button_on_the_next_item_is_no_loop(monkeypatch):
    _, _, told, calls = play(monkeypatch, [['click @"Archive"']] * 30)
    assert len(calls) == 30 and told == ["All done."]


def test_the_same_button_that_does_nothing_is_a_loop(monkeypatch):
    b, _, told, calls = play(monkeypatch, [['click @"Archive"']] * 3, moves=False)
    assert len(calls) == 1 and told == [local_omni.STUCK] and b._ended == "stuck"


def test_typing_the_same_again_right_away_is_a_loop_but_not_after_something_else(monkeypatch):
    again = ['click @"Search"', 'type "tea"', "press enter"]
    _, _, told, calls = play(monkeypatch, [again] * 3)
    assert len(calls) == 1 and told == [local_omni.STUCK]
    _, _, told, calls = play(monkeypatch, [again, ['click @"Next"'], again])
    assert len(calls) == 3 and told == ["All done."]


@pytest.mark.parametrize("moves, ok", [(True, False), (False, True)])
def test_ten_steps_that_fail_or_change_nothing_end_it(monkeypatch, moves, ok):
    b, _, told, calls = play(monkeypatch, [[f"press f{i}"] for i in range(1, 15)], moves=moves, ok=ok)
    assert len(calls) == local_omni.STALLED_STEPS and told == [local_omni.STUCK] and b._ended == "stuck"


def test_waiting_for_something_slow_is_not_standing_still(monkeypatch):
    _, _, told, calls = play(monkeypatch, [["wait 5000"]] * 25, moves=False)
    assert len(calls) == 25 and told == ["All done."]


def test_going_back_and_forth_ends_in_the_end(monkeypatch):
    steps = [['click @"Menu"'], ['click @"Close"']] * 40
    b, _, told, calls = play(monkeypatch, steps)
    assert len(calls) == local_omni.NOTHING_NEW_STEPS + 2 and told == [local_omni.STUCK]


def test_without_a_limit_the_planner_is_told_so_and_a_limit_is_kept():
    b = local_omni.LocalOmniBackend("m", planner="p")
    assert b.planner_steps == 0 and "as many steps as it takes" in b._go_deep()
    b._steps = 500
    assert not b._out_of_steps()
    b = local_omni.LocalOmniBackend("m", planner="p", planner_steps=80)
    assert "up to 80 steps" in b._go_deep()
    b._steps = 80
    assert b._out_of_steps()


def test_a_very_long_request_keeps_its_words_a_list_of_its_first_steps_and_the_newest_whole(monkeypatch):
    monkeypatch.setattr(local_omni, "JOB_CHARS", 6_000)
    monkeypatch.setattr(local_omni, "JOB_KEEP_CHARS", 2_000)
    monkeypatch.setattr(local_omni, "JOB_DONE_CHARS", 1_500)
    b, chat, told, calls = play(monkeypatch, [[f'click @"mail {i}"'] for i in range(120)], heard="archive every newsletter")
    assert len(calls) == 120 and told == ["All done."]
    for p in chat.payloads:
        messages = p["messages"]
        assert local_omni._size(messages[1:]) < 9_000
        # Every call has its result, and every result its call.
        made = [t["id"] for m in messages for t in m.get("tool_calls") or ()]
        assert made == [m["tool_call_id"] for m in messages if m["role"] == "tool"]
        assert sum(local_omni._is_request(m) for m in messages) == 1
    first = local_omni._text_of(chat.payloads[-1]["messages"][1])
    assert first.startswith("archive every newsletter") and first.count("Your first steps for this request") == 1
    assert "steps before these" in first and 'click @"mail 100"' in first
    assert 'mail 119' in json.dumps(chat.payloads[-1]["messages"][2:])
    # Folded into the conversation later, the request is still only its words.
    assert local_omni._fold(b._history, 700)[0].startswith("- user: 'archive every newsletter'")
