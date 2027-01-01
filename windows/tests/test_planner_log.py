"""What brain.log says of a planned task. A job handed to the planner that went
wrong, or never began, left no trace in it (30 December 2026)."""

import asyncio
import os
from types import SimpleNamespace

from handsfree.apps import App, open_name
from handsfree.brain.loop import RunResult
from handsfree.config import Config
from handsfree.server.session import Session


def planned(capsys, result, debug):
    async def run():
        s = Session(Config(live_debug=debug))
        t = s.tasks.add("look at Cuba", activate=True)

        async def brain_run(title):
            b.print('cmd 1.1  type "my secret words"')
            b.print("rejected: 'type \"my secret' (unfinished)")
            b.print('cmd 1.2  open "Grok Bot"')
            if isinstance(result, Exception):
                raise result
            return result

        b = SimpleNamespace(
            provider=SimpleNamespace(name="glimmer"),
            run=brain_run,
            print=lambda _: None,
            said=["Hello."],
            cfg=SimpleNamespace(guide=False),
            confirmed=[],
        )
        try:
            await s.plan(b, t)
            return t.id, s.ended.get(t.id)
        finally:
            await s.close()

    out = asyncio.run(run())
    return *out, capsys.readouterr().err


def test_a_planned_task_says_when_it_began_and_how_it_ended(capsys):
    tid, ended, log = planned(capsys, RunResult("done", "No change.", turns=2, commands=3), False)
    assert ended == ("done", "No change.", ["Hello."])
    assert f"task {tid} started (glimmer, " in log and f"task {tid} done: 2 turns, 3 lines" in log
    assert "Grok Bot" not in log and "No change" not in log  # what it did is the user's own


def test_with_live_debug_its_lines_are_there_and_typed_words_are_not(capsys):
    _, ended, log = planned(capsys, RunResult("stuck", error="it went in circles"), True)
    assert 'open "Grok Bot"' in log and "secret" not in log
    assert ended[0] == "stuck" and "kept repeating" in ended[1]


def test_a_crash_is_kept_as_the_end_too(capsys):
    _, ended, _ = planned(capsys, RuntimeError("no model"), False)
    assert ended[0] == "failed" and "no model" in ended[1]


def test_an_app_out_of_reach_is_told_with_the_one_of_a_like_name():
    text, why = open_name("Grok", [App("Grok Bot", True), App("Grok", False)])
    assert text is None and 'open "Grok Bot"' in why and "Spotlight" in why


def test_an_update_that_waits_for_a_restart_is_noticed(tmp_path):
    from handsfree.server import session

    f = tmp_path / "a.py"
    f.write_text("")
    os.utime(f, (session.STARTED - 60, session.STARTED - 60))
    assert not session.changed_since_start(tmp_path)
    os.utime(f, (session.STARTED + 60, session.STARTED + 60))
    assert session.changed_since_start(tmp_path)


def test_play_is_not_playlist():
    from handsfree.live.resolve import match_ax

    at = lambda name, y: {"label": name, "role": "AXButton", "x": 10, "y": y, "w": 9, "h": 9}  # noqa: E731
    save, play = at("Save to playlist", 10), at("Play (k)", 90)
    assert match_ax("Play button", [save], strict=True) is None
    assert match_ax("Play button", [save, play], strict=True)[0] is play
    assert match_ax("Notification button", [at("Notifications", 10)], strict=True) is not None


def test_a_screen_the_app_holds_back_is_in_the_log(capsys):
    async def run():
        s = Session(Config())
        try:
            s.note_frames_held("frame held: focused password field has no bounds")
            s.note_frames_held("frame held: focused password field has no bounds")
            s.frames_held = (s.frames_held[0], s.clock.now() - 5)
            s.note_frames_held(None)
            s.note_frames_held(None)
        finally:
            await s.close()

    asyncio.run(run())
    log = capsys.readouterr().err
    assert log.count("holds it back (frame held: focused password field has no bounds)") == 1
    assert log.count("shown again after 5 s") == 1


def test_with_live_debug_the_app_in_front_is_named_when_the_screen_is_held(capsys):
    async def run(debug):
        s = Session(Config(live_debug=debug))
        try:
            s.state["frontmost_app"] = "The one before"
            s.note_frames_held("frame held: x", "Grok Bot")
        finally:
            await s.close()

    asyncio.run(run(False))
    assert "Grok Bot" not in capsys.readouterr().err
    asyncio.run(run(True))
    assert "with Grok Bot in front" in capsys.readouterr().err
