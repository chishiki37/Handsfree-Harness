"""When clicks do not arrive, Cua's driver carries out the same lines
(harness/cua.py). The driver here is a stand-in that answers as the real one
does (libs/cua-driver, 0.79)."""

from __future__ import annotations

import asyncio
import json
import sys
from pathlib import Path

import pytest
from test_harness_session import planner, until
from test_live_session_fixes import run
from test_server import ack, client, send

from handsfree.commands import parse_line
from handsfree.harness import cua
from handsfree.harness.tools import ToolError
from handsfree.types import Frame

WINDOW = {"pid": 7, "window_id": 70, "app_name": "Shop", "title": "Shop", "is_on_screen": True, "z_index": 3}
WINDOW["bounds"] = {"x": 100, "y": 50, "width": 400, "height": 300}


def element(i, label, x, y, role="AXButton", actions=("AXPress",), **more):
    return {
        "role": role, "label": label, "title": label, "element_index": i, "element_token": f"s1:{i}",
        "actions": list(actions), "frame": {"x": x, "y": y, "w": 80, "h": 20}, "enabled": True, **more,
    }  # fmt: skip


class FakeCua:
    def __init__(self):
        self.calls, self.effect, self.fail = [], "unverifiable", None
        self.elements = [
            element(0, "Next", 120, 80),
            element(1, "Delete all", 120, 120),
            element(2, "Password", 120, 160, "AXTextField", (), subrole="AXSecureTextField"),
            element(3, "Name", 120, 200, "AXTextField", ()),
            {"role": "AXGroup", "label": "Everything", "element_token": "s1:9", "element_index": 9,
             "frame": {"x": 100, "y": 50, "w": 400, "h": 300}},
        ]  # fmt: skip

    async def ask(self, tool, args=None):
        self.calls.append((tool, args or {}))
        if self.fail:
            raise ToolError(self.fail)
        if tool == "list_windows":
            return {"windows": [{**WINDOW, "window_id": 71, "z_index": 1}, WINDOW]}
        if tool == "get_window_state" and args.get("include_accessibility_tree") is False:
            return {"screenshot_frame_valid": True, "screenshot_width": 800, "screenshot_height": 600,
                    "window_bounds": WINDOW["bounds"]}  # fmt: skip
        if tool == "get_window_state":
            return {"elements": self.elements}
        return {"effect": self.effect, "route": "accessibility", "hint": "try the menu"}

    def did(self):
        return [c for c in self.calls if c[0] not in ("list_windows", "get_window_state")]


def screen(w=500, h=400, origin=(0, 0)):
    # A frame at half the size of a 1000 x 800 point display.
    frame = Frame(jpeg=b"", width=w, height=h, t=0, meta={"display": 1})
    return cua.Screen(frame, {1: {"origin": list(origin), "width_pt": 1000, "height_pt": 800}})


def hands(app="Shop"):
    return cua.Hands(FakeCua(), app)


def do(h, line, s=None):
    async def go():
        s_ = s or screen()
        await h.look(s_)
        h.cua.calls.clear()
        return await h.do(parse_line(line, width=500, height=400), s_)

    return asyncio.run(go())


def test_a_click_presses_the_control_under_it():
    h = hands()
    assert do(h, "click 80 45") is None
    assert h.cua.did() == [("click", {"element_token": "s1:0"})]


def test_the_front_window_is_read_and_a_pane_is_not_a_control():
    h = hands()
    asyncio.run(h.look(screen()))
    assert h.window["window_id"] == 70
    assert [e["title"] for e in h.elements] == ["Next", "Delete all", "Password", "Name"]
    assert h.hit(80, 45)["title"] == "Next" and h.hit(240, 180) is None


def test_a_point_without_a_control_is_clicked_in_the_windows_own_pixels():
    h = hands()
    assert do(h, "click 200 150") is None
    (tool, args), = h.cua.did()
    # 200.5 px is 401 pt: 301 pt into the window, 602 px of its Retina picture.
    assert (tool, args["x"], args["y"], args["window_id"]) == ("click", 602, 502, 70)


def test_a_second_display_and_the_second_press_of_a_control():
    h = hands()
    s = screen(origin=(100, 0))
    assert do(h, "click 30 45", s) is None
    assert do(h, "click 30 45", s) is None
    assert "element_token" not in h.cua.did()[0][1], "the same control again is clicked where it is"


@pytest.mark.parametrize(
    "line, tool, want",
    [
        ("double 80 45", "click", {"count": 2}),
        ("click 80 45 right", "click", {"button": "right"}),
        ('type "hello"', "type_text", {"text": "hello", "pid": 7}),
        ("press cmd+shift+s", "press_key", {"key": "s", "modifiers": ["cmd", "shift"]}),
        ("press enter", "press_key", {"key": "return"}),
        ("press right", "press_key", {"key": "right"}),
        ("scroll 80 45 0 300", "scroll", {"direction": "down", "amount": 5}),
        ("scroll 80 45 0 -30", "scroll", {"direction": "up", "amount": 1}),
        ("drag 80 45 80 100", "drag", {"from_x": 122, "to_y": 302}),
    ],
)
def test_each_line_has_its_tool(line, tool, want):
    h = hands()
    assert do(h, line) is None
    (name, args), = h.cua.did()
    assert name == tool and want.items() <= args.items(), args


def test_what_it_never_does():
    h = hands()
    h.cua.elements[2]["enabled"] = True
    asyncio.run(h.look(screen()))
    h.elements[2]["focused"] = True
    assert "password" in asyncio.run(h.do(parse_line('type "secret"', width=500, height=400), screen())).lower()
    assert h.cua.did() == []
    assert "not in a window" in do(hands(), "click 490 390")
    for app in ("Handsfree Harness", "SecurityAgent", "CuaDriver"):
        with pytest.raises(ToolError):
            asyncio.run(hands(app).look(screen()))


def test_a_refusal_and_a_doubt_are_told():
    h = hands()
    h.cua.effect = "refused"
    assert do(h, "click 200 150") == "cua: try the menu"
    h.cua.effect = "suspected_noop"
    assert do(h, "click 200 150") is None and "no effect" in h.note


def test_the_whole_window_is_searched_for_the_model():
    h = hands()
    h.cua.elements = [element(i, f"Row {i}", 120, 80) for i in range(300)] + [element(999, "Export invoice", 120, 100)]

    async def go():
        await h.look(screen())
        return h.told("export the invoice", "pixels", screen())

    told = asyncio.run(go())
    assert told.startswith('button "Export invoice" @80,55') and "and 241 more" in told


# ------------------------------------------------------------- in a session
@pytest.fixture
def installed(monkeypatch, tmp_path):
    monkeypatch.setenv("HANDSFREE_CUA", sys.executable)
    return FakeCua()


def shop(s, fake):
    s.harness.h.cua = fake
    s.cfg.provider = "openrouter:test/planner"
    s.cfg.app_response_timeout_s = 0.05
    s.displays = {k: {"origin": [0, 0], "width_pt": 1280, "height_pt": 960} for k in (7, s.display)}


async def next_line(ws):
    while True:
        event = json.loads(await asyncio.wait_for(ws.recv(), 8))
        if event["type"] == "computer.commands":
            return event["data"]["cmds"][0]
        assert event["type"] != "confirm.request", event


def test_two_clicks_that_do_nothing_then_cua_after_one_ok(monkeypatch, installed):
    p = planner(monkeypatch, "click 90 80\n", "click 91 80\n", "click 16 9\n", 'done "ok"\n')

    async def go():
        async with client("background") as (ws, s):
            shop(s, installed)
            await send(ws, "client.state", held=[], frontmost_app="Shop")
            await send(ws, "input.text.append", text="go to the next page")
            for _ in range(2):
                await ack(ws, await next_line(ws))
            q = await until(ws, "confirm.request")
            assert "Cua" in q["summary"] and "Shop" in q["summary"]
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            await until(ws, "computer.commands")  # done
            assert ("click", {"element_token": "s1:0"}) in installed.did()
            return s

    run(go())
    assert "carried out another way" in p.asked[2] and 'button "Next"' in p.asked[2]


def test_delete_still_asks_and_no_means_no(monkeypatch, installed):
    planner(monkeypatch, "click 90 80\n", "click 91 80\n", "click 16 13\n", 'done "ok"\n')

    async def go():
        async with client("background") as (ws, s):
            shop(s, installed)
            await send(ws, "client.state", held=[], frontmost_app="Shop")
            await send(ws, "input.text.append", text="go to the next page")
            for _ in range(2):
                await ack(ws, await next_line(ws))
            q = await until(ws, "confirm.request")
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=True)
            q = await until(ws, "confirm.request")
            assert "Delete all" in json.dumps(q), q
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            await asyncio.sleep(0.3)
            assert not installed.did()

    run(go())


def test_declined_or_switched_off_it_is_not_used(monkeypatch, installed):
    p = planner(monkeypatch, "click 90 80\n", "click 91 80\n", "click 92 80\n", "click 93 80\n", 'done "ok"\n')

    async def go():
        async with client("background") as (ws, s):
            shop(s, installed)
            await send(ws, "client.state", held=[], frontmost_app="Shop")
            await send(ws, "input.text.append", text="go to the next page")
            for _ in range(2):
                await ack(ws, await next_line(ws))
            q = await until(ws, "confirm.request")
            await send(ws, "confirm.reply", confirm_id=q["confirm_id"], approved=False)
            for _ in range(2):
                await ack(ws, await next_line(ws))  # Handsfree's own clicks, and it is not asked again
            assert installed.calls == []
            s.harness.new_request()
            assert s.harness.can_hand_over()
            s.harness.h.set("cua", False)
            assert not s.harness.can_hand_over()

    run(go())
    assert "does not want Cua" in p.asked[2]


def test_try_again_goes_on_counting_and_another_app_or_time_does_not(installed):
    async def go():
        async with client("background") as (ws, s):
            shop(s, installed)
            h, now, app = s.harness, [100.0], ["Microsoft Teams"]
            h.app = lambda: app[0]
            s.clock = type("Clock", (), {"now": lambda self: now[0]})()
            h.count(True)
            now[0] += 20
            h.hear("try again")
            assert h.misses == 1
            h.count(True)
            assert h.misses == 2
            h.new_request()
            h.count(False)
            assert h.misses == 0, "something worked"
            for later, other in ((500, "Microsoft Teams"), (5, "Safari")):
                app[0] = "Microsoft Teams"
                h.count(True)
                now[0] += later
                app[0] = other
                h.new_request()
                assert h.misses == 0

    run(go())


def test_find(monkeypatch, tmp_path):
    monkeypatch.setenv("HANDSFREE_CUA", str(tmp_path / "no"))
    assert cua.find() is None
    with pytest.raises(ToolError, match="make cua"):
        asyncio.run(cua.Cua(Path(tmp_path)).ask("list_windows"))
