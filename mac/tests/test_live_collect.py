"""Labelled screens for the click model (live/collect.py)."""

from __future__ import annotations

import asyncio
import json

from test_live_session_fixes import AX, CHROME, H, W, live, run

from handsfree.live import collect, learn
from handsfree.types import Frame

SCREEN = [
    dict(role="AXButton", title="Reload this page", x=90, y=60, w=24, h=24),
    dict(role="AXTextField", placeholder="Search", value="my private query", x=300, y=58, w=400, h=22),
    dict(role="AXButton", label="Close", x=10, y=10, w=14, h=14),
    dict(role="AXButton", label="Close", x=900, y=10, w=14, h=14),  # two of a name: no label for either
    dict(role="AXLink", title="Sign in", x=1100, y=60, w=60, h=20),
    dict(role="AXLink", title="Off screen", x=-200, y=300, w=220, h=20),
    dict(role="AXGroup", title="A container", x=0, y=0, w=600, h=400),
    dict(role="AXButton", x=50, y=50, w=20, h=20),  # no name: nothing to ask for it by
]


def frame(seq=1):
    return Frame(jpeg=b"\xff\xd8jpeg", width=1280, height=800, t=1.0, seq=seq)


def test_a_screen_is_saved_with_its_named_controls_and_never_what_is_in_them(tmp_path):
    c = collect.Collector(tmp_path)
    image = c.sample("Safari", frame(), SCREEN, [1280, 800], now=1_800_000_000)
    meta = json.loads(image.with_suffix(".json").read_text())
    assert image.read_bytes() == b"\xff\xd8jpeg" and oct(image.stat().st_mode & 0o777) == "0o600"
    assert [k["name"] for k in meta["controls"]] == ["Reload this page", "Search", "Close", "Close", "Sign in"]
    assert "private" not in image.with_suffix(".json").read_text()
    assert c.sample("Safari", frame(2), SCREEN, [1280, 800]) is None and c.skipped == {"the same screen as before": 1}


def test_screens_that_must_not_be_kept_are_not(tmp_path):
    c = collect.Collector(tmp_path, skip=["Messages"])
    login = [*SCREEN, dict(role="AXSecureTextField", title="Password", x=300, y=300, w=200, h=22)]
    named = [*SCREEN, dict(role="AXTextField", placeholder="Enter your password", x=300, y=300, w=200, h=22)]
    assert c.sample("Safari", frame(), login, [1280, 800]) is None
    assert c.sample("Safari", frame(), named, [1280, 800]) is None
    assert c.sample("Messages", frame(), SCREEN, [1280, 800]) is None
    assert c.sample("1Password", frame(), SCREEN, [1280, 800]) is None
    assert c.sample("Safari", frame(), SCREEN, [1440, 900]) is None  # the controls are for another frame size
    assert c.sample("Safari", frame(), SCREEN[:2], [1280, 800]) is None
    assert c.sample("Safari", None, SCREEN, [1280, 800]) is None
    assert not list(tmp_path.glob("*.jpg")) and sum(c.skipped.values()) == 7


def test_the_oldest_screens_go_when_the_folder_is_full(tmp_path):
    c = collect.Collector(tmp_path, max_bytes=20)
    for i in range(30):
        moved = [dict(e, x=e["x"] + 20 * i) if e.get("title") == "Reload this page" else e for e in SCREEN]
        c.sample("Safari", frame(i), moved, [1280, 800], now=1_800_000_000 + i)
    left = list(tmp_path.glob("*.jpg"))
    assert 0 < len(left) < 30 and all(p.with_suffix(".json").exists() for p in left)


def test_live_saves_screens_only_when_asked_to_and_not_while_acting(monkeypatch):
    async def go(on):
        s, heard, model = await live(monkeypatch, live_collect=on, live_collect_every_s=3600.0)
        named = [dict(e) for e in SCREEN]

        async def ax_query(menus=False):
            s.ax_windows, s.ax_frame = [list(CHROME)], [W, H]
            return named

        s.ax_query = ax_query
        try:
            agent = s.live
            if not on:
                return agent.collector, None, learn.root(s.cfg.data_dir)
            s.acting = True
            busy = await agent.collect_once()
            s.acting = False
            saved = await agent.collect_once()
            return busy, saved, learn.root(s.cfg.data_dir)
        finally:
            await s.live_stop()

    collector, _, folder = run(go(False))
    assert collector is None and not (folder / "screens").exists()
    busy, saved, folder = run(go(True))
    assert busy is None and saved is not None and saved.parent == folder / "screens"
    assert AX is not None
