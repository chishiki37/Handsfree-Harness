"""Private mode shares one or more apps, and nothing else. Synthetic app names
only: no real app, screen, permission or input is touched. What the client
itself captures and posts is tested in app/Tests (SharedApps*Tests.swift)."""

import asyncio

import pytest
from test_server import client, send, until

from handsfree import shared_apps
from handsfree.app_notes import AppNotes
from handsfree.brain.prompt import build_context
from handsfree.commands import parse_line
from handsfree.config import Config
from handsfree.server.dispatch import WireSink
from handsfree.server.session import Session
from handsfree.types import Frame

MODE = "background"
A, B, OTHER = "Fixture One", "Fixture Two", "Fixture Bank"


def session(tmp_path, **cfg):
    return Session(Config(provider="fake", decider="fake", data_dir=str(tmp_path / "data"), **cfg))


def created(tmp_path, **data):
    async def go():
        s = session(tmp_path)
        s.local = False
        await s.create({"mode": MODE, "modes": [MODE], "drive_consent": True, **data})
        return s

    return asyncio.run(go())


# ------------------------------------------------- an empty list is never "any app"
EMPTY = [{}, {"target_apps": []}, {"target_app": None}, {"target_app": None, "target_apps": []}, {"target_app": "  "}]


@pytest.mark.parametrize("empty", EMPTY)
def test_no_app_picked_is_no_app_and_never_the_screen(tmp_path, empty):
    s = created(tmp_path, capture="app", **empty)
    try:
        assert s.capture_mode == "app" and s.private_capture and s.nothing_shared
        # Even a client that wrongly reports another app in front opens nothing up.
        s.state.update(frontmost_app=OTHER, active_app=OTHER)
        assert shared_apps.in_use(s) is None and shared_apps.names(s) == []
    finally:
        s.tasks.close()


def test_the_whole_screen_is_a_choice_of_its_own(tmp_path):
    s = created(tmp_path, capture="screen")
    try:
        assert s.capture_mode == "screen" and not s.private_capture and not s.nothing_shared
        s.state["frontmost_app"] = OTHER
        assert shared_apps.in_use(s) == OTHER
    finally:
        s.tasks.close()


@pytest.mark.parametrize("empty", EMPTY)
def test_with_no_app_picked_no_task_starts_and_no_line_is_sent(empty):
    async def go():
        async with client(MODE, capture="app", drive_consent=True, **empty) as (ws, s):
            sent = []
            real = s.request

            async def watched(cmd_id, kind, *a, **kw):
                sent.append(kind)
                return await real(cmd_id, kind, *a, **kw)

            s.request = watched
            for text in ("scroll down", "open Fixture Bank", "write a letter"):
                await send(ws, "input.text.append", text=text)
                err = await until(ws, "error", code="no_shared_app")
                assert "no app is picked" in err["message"] and s.job is None
            # A line that got past every other check is stopped here too.
            shot = await s.ring.wait_first()
            for line in ("click 5 5", 'type "x"', "press cmd+v", 'open "Fixture Bank"', "scroll 5 5 0 3"):
                cmd = parse_line(line, width=shot.width, height=shot.height)
                s.cmd_id = "c_000000000001"
                got = await WireSink(s).execute(cmd, shot)
                assert got.error, line
            assert "computer.commands" not in sent

    asyncio.run(go())


def test_deselecting_every_app_is_a_new_session_that_shares_nothing(tmp_path):
    before = created(tmp_path, capture="app", target_app=A, target_apps=[A, B])
    before.tasks.close()
    after = created(tmp_path, capture="app")  # what the app sends once the last one is unticked
    try:
        after.state["frontmost_app"] = A  # still in front, no longer shared
        assert after.nothing_shared and shared_apps.in_use(after) is None
    finally:
        after.tasks.close()


# ------------------------------------------------------------- the shared list
def test_one_or_more_apps_each_once(tmp_path):
    assert shared_apps.parse({}) == []
    assert shared_apps.parse({"target_app": A}) == [A]
    assert shared_apps.parse({"target_app": A, "target_apps": [A, B]}) == [A, B]
    assert shared_apps.parse({"target_apps": [A, "fixture one", "Fixture One.app", B]}) == [A, B]


@pytest.mark.parametrize(
    "bad",
    [
        {"target_apps": "Fixture One"},
        {"target_apps": [A, ""]},
        {"target_apps": [A, 3]},
        {"target_apps": [A, "x" * 257]},
        {"target_apps": [A, "two\nlines"]},
        {"target_apps": [f"App {n}" for n in range(11)]},
        {"target_app": OTHER, "target_apps": [A, B]},  # a first app outside the list
        {"target_app": 5},
    ],
)
def test_a_malformed_list_is_refused(bad):
    with pytest.raises(ValueError):
        shared_apps.parse(bad)


def test_the_app_in_use_is_a_shared_one_or_unknown(tmp_path):
    s = created(tmp_path, capture="app", target_app=A, target_apps=[A, B])
    try:
        assert shared_apps.in_use(s) is None  # nothing reported yet: not a guess
        s.state["frontmost_app"] = B
        assert shared_apps.in_use(s) == B
        s.state["active_app"] = A  # keys go there, whatever is in front
        assert shared_apps.in_use(s) == A
        s.state.update(frontmost_app=OTHER, active_app=OTHER)
        assert shared_apps.in_use(s) is None
    finally:
        s.tasks.close()


def test_a_report_without_the_active_app_forgets_the_old_one():
    async def go():
        async with client(MODE, capture="app", target_app=A, target_apps=[A, B], drive_consent=True) as (ws, s):
            point = {"x": 0, "y": 0}
            await send(ws, "client.state", held=[], pointer=point, active_app=A)
            for _ in range(100):
                if s.state.get("active_app"):
                    break
                await asyncio.sleep(0.01)
            assert shared_apps.in_use(s) == A
            await send(ws, "client.state", held=[], pointer=point)  # an unshared app came to the front
            for _ in range(100):
                if not s.state.get("active_app"):
                    break
                await asyncio.sleep(0.01)
            assert shared_apps.in_use(s) is None

    asyncio.run(go())


def test_a_click_can_move_the_keys_between_shared_apps(tmp_path):
    one = created(tmp_path, capture="app", target_app=A)
    two = created(tmp_path, capture="app", target_app=A, target_apps=[A, B])
    try:
        assert one.brain().clicks_keep_app()
        assert not two.brain().clicks_keep_app()
    finally:
        one.tasks.close()
        two.tasks.close()


def test_insert_only_goes_into_a_shared_app():
    async def go():
        async with client("drive", capture="app", target_app=A, target_apps=[A, B], drive_consent=True) as (ws, s):
            s.state["frontmost_app"] = OTHER
            await s.insert_answer("Meet at 3 pm.")
            err = await until(ws, "error", code="insert")
            assert "apps you share" in err["message"] and s.job is None

    asyncio.run(go())


# -------------------------------------------------------- Cua has none of the client's checks
@pytest.mark.parametrize("apps", [{}, {"target_app": A}, {"target_app": A, "target_apps": [A, B]}])
def test_cua_never_acts_in_private_mode(monkeypatch, apps):
    from handsfree.harness import cua

    monkeypatch.setattr(cua, "find", lambda: "/fixture/cua-driver")

    async def go(capture):
        async with client(MODE, capture=capture, drive_consent=True, **apps) as (_, s):
            if s.harness is None:
                return None
            s.harness._hands_asked = False
            return s.harness.can_hand_over()

    assert asyncio.run(go("app")) in (False, None)
    assert asyncio.run(go("screen")) in (True, None)  # the whole screen keeps it


def test_a_hand_over_from_before_is_not_used_in_private_mode():
    class Hands:
        used = False

        async def do(self, *a):
            Hands.used = True

    async def go():
        async with client(MODE, capture="app", target_app=A, drive_consent=True) as (ws, s):
            if s.harness is None:
                return
            s.harness.hands = Hands()
            shot = await s.ring.wait_first()
            s.cmd_id = "c_000000000001"
            work = asyncio.create_task(WireSink(s).execute(parse_line("press return"), shot))
            await until(ws, "computer.commands")  # to the client, which checks the app
            work.cancel()
            assert not Hands.used

    asyncio.run(go())


# ------------------------------------------------------------ instructions per app
def test_every_shared_app_brings_its_own_instructions_and_no_other_does(tmp_path):
    s = created(tmp_path, capture="app", target_app=A, target_apps=[A, B])
    try:
        notes = AppNotes.in_data_dir(tmp_path / "data")
        notes.add(A, "Sign as Sam")
        notes.add(B, "Use short titles")
        notes.add(OTHER, "Never mention the balance")
        got = s.brain().notes_now()
        assert got == [(A, ["Sign as Sam"]), (B, ["Use short titles"])]
    finally:
        s.tasks.close()


def test_one_shared_app_and_the_whole_screen_keep_the_notes_of_the_app_in_use(tmp_path):
    AppNotes.in_data_dir(tmp_path / "data").add(A, "Sign as Sam")
    AppNotes.in_data_dir(tmp_path / "data").add(OTHER, "Never mention the balance")
    one = created(tmp_path, capture="app", target_app=A)
    screen = created(tmp_path, capture="screen")
    none = created(tmp_path, capture="app")
    try:
        for s in (one, screen, none):
            s.state["frontmost_app"] = OTHER
        assert one.brain().notes_now() == (A, ["Sign as Sam"])
        assert screen.brain().notes_now() == (OTHER, ["Never mention the balance"])
        assert none.brain().notes_now() is None
    finally:
        for s in (one, screen, none):
            s.tasks.close()


def test_the_prompt_keeps_each_apps_instructions_apart():
    shot = Frame(b"\xff\xd8jpeg", 1280, 800, 0.0)
    text = build_context(
        task="t", frame=shot, turn=1, max_turns=2, held="none", confirmed=[], feedback=[],
        app_notes=[(A, ["Sign as Sam"]), (B, ["Use short titles"])],
    )
    first, second = text.index(f"notes for {A}"), text.index(f"notes for {B}")
    assert first < text.index("- Sign as Sam") < second < text.index("- Use short titles")


def test_the_planner_is_told_which_apps_are_shared(tmp_path):
    two = created(tmp_path, capture="app", target_app=A, target_apps=[A, B])
    one = created(tmp_path, capture="app", target_app=A)
    try:
        told = shared_apps.hint(two)
        assert A in told and B in told and OTHER not in told
        assert shared_apps.hint(one) is None
        assert told in two.brain(planning=True).hints
    finally:
        two.tasks.close()
        one.tasks.close()

