"""A section of an app asked for by name ("go to the Activity tab") opens that
one, whatever its place in the bar and however speech wrote it."""

import asyncio
from types import SimpleNamespace

import pytest

from handsfree.live import quick
from handsfree.live.agent import LiveAgent
from handsfree.live.resolve import match_ax, section, words


def _c(title, x, y, role="AXButton"):
    return {"role": role, "title": title, "x": x, "y": y, "w": 50, "h": 40}


# The bar as this user has it: Calendar first, where Teams puts Activity.
TEAMS = [_c(n, 10, 80 + 50 * i) for i, n in enumerate(["Calendar", "Activity", "Chat 1 unread message", "Calls"])] + [
    _c("Chat", 400, 60, "AXRadioButton"),
    _c("Chats", 240, 100),
    _c("New chat", 260, 20),
    _c("Calendar", 100, 300, "AXCheckBox"),
    _c("Team activity report", 200, 10),
]


@pytest.mark.parametrize(
    ("said", "want"),
    [
        ("Go to the Activities tab.", ("Activities", True)),
        ("Can you go to the activity tab?", ("activity", True)),
        ("go back to chat", ("chat", False)),
        ("switch to the calls tab in Teams", ("calls", True)),
        ("go to the second tab", None),
        ("go to the next tab", None),
        ("go to tab 3", None),
        ("open the chat tab", ("chat", True)),
        ("show the bookmarks bar for me", None),
        ("open notes", None),
        ("go to the top", None),
        ("go to apple.com", None),
        ("go to the chat with Sam and say hello to him", None),
        ("what is on the activity tab", None),
    ],
)
def test_what_reads_as_a_section(said, want):
    assert quick.section_asked(said) == want


@pytest.mark.parametrize(
    ("name", "y"), [("Activities", 130), ("activity", 130), ("calendar", 80), ("calls", 230), ("call", 230)]
)
def test_the_section_of_that_name(name, y):
    c = section(name, TEAMS)
    assert (c["x"], c["y"]) == (10, y)


def test_a_badge_is_not_part_of_the_name_and_a_longer_name_is_another_thing():
    assert section("chat", [t for t in TEAMS if t["x"] == 10])["y"] == 180
    assert section("chat", TEAMS)["x"] == 10
    assert section("report", TEAMS) is None


def test_speech_writes_the_plural():
    assert match_ax("Activities tab", TEAMS)[0]["title"] == "Activity"
    assert match_ax("activity", TEAMS)[0]["title"] == "Activity"
    assert words("movies cookies activities") == ["movie", "cookie", "activity"]


def _agent(asked="", app="Microsoft Teams", controls=TEAMS):
    a = object.__new__(LiveAgent)

    async def ax():
        return controls

    a.s = SimpleNamespace(target_app=app, clock=SimpleNamespace(now=lambda: 0.0), platform="linux")
    a.resolver = SimpleNamespace(ax_query=ax)
    a.refs, a.trace, a._asked, a.user_text = {}, [], "", asked
    return a


def test_it_is_pressed_without_the_model():
    a = _agent()
    steps = asyncio.run(a._section("Go to the Activities tab."))
    assert list(steps) == ["click @t1"]
    assert (a.refs["t1"].x, a.refs["t1"].y) == (35, 150)
    assert asyncio.run(a._section("go to the files tab")) is None
    assert asyncio.run(_agent(app="Google Chrome")._section("go to the activity tab")) is None
    assert asyncio.run(_agent(controls=[])._section("go to the activity tab")) is None


def test_a_numbered_shortcut_is_not_a_name():
    assert 'click @"activity"' in _agent("Go to the activity tab.")._by_number("press cmd+1")
    assert _agent("Go to the activity tab.")._by_number("press cmd+r") is None
    assert _agent("press command 1")._by_number("press cmd+1") is None
    assert _agent("go to the second tab")._by_number("press cmd+2") is None
    assert _agent("go to the mail tab", app="Google Chrome")._by_number("press cmd+1") is None
