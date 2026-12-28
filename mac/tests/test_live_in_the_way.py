"""Live finds a control the way people name it, by sight when no name fits."""

import pytest

from handsfree.config import Config
from handsfree.live.resolve import Resolver, grounder_spec, match_ax, without_place

RAIL = [
    {"role": "AXButton", "title": n, "x": 0, "y": 60 * i, "w": 50, "h": 50}
    for i, n in enumerate(["Collapse app bar", "Back", "Activity", "Chat", "Calendar", "Calls"])
]


@pytest.mark.parametrize(
    ("said", "name"),
    [
        ("Calendar icon in the left rail", "Calendar"),
        ("Chat in the left rail", "Chat"),
        ("Chat icon on the left side", "Chat"),
        ("Activity in the app's left sidebar", "Activity"),
        ("Chat under Activity", "Chat"),
        ("Calendar in the left rail under Activity", "Calendar"),
    ],
)
def test_where_a_control_is_does_not_hide_its_name(said, name):
    import asyncio

    async def ax():
        return RAIL

    found = asyncio.run(Resolver(ax, None, lambda: None).find(said, wait_s=0))
    assert found is not None and found.element["title"] == name


def test_a_place_alone_is_kept_and_a_name_is_left_as_it_is():
    assert without_place("Sign in") == "Sign in"
    assert without_place("Move to the left") == "Move to the left"
    assert match_ax("Chat", RAIL)[0]["title"] == "Chat"


def test_the_live_model_looks_when_no_click_model_is_picked(monkeypatch):
    for v in ("HANDSFREE_GROUNDER", "HANDSFREE_LOCAL_OMNI_BASE_URL", "HANDSFREE_OPENAI_COMPATIBLE_BASE_URL"):
        monkeypatch.delenv(v, raising=False)
    here = {"local-omni": "https://gw.example/v1", "openai-compatible": "https://gw.example/v1"}
    cfg = Config(grounder="", base_urls=here)
    assert grounder_spec("local-omni:claude-haiku-5-5", cfg) == "openai-compatible:claude-haiku-5-5"
    assert grounder_spec("local-omni:auto", cfg) == ""
    assert grounder_spec("gemini-live:x", cfg) == ""
    # Never a server Live does not already use.
    away = Config(grounder="", base_urls=here | {"openai-compatible": "https://other.example/v1"})
    assert grounder_spec("local-omni:m", away) == ""
    assert grounder_spec("local-omni:m", Config(grounder="minicpm:auto", base_urls=here)) == "minicpm:auto"


@pytest.mark.parametrize(
    ("line", "mended"),
    [
        ('click @"Chat" in the left rail', 'click @"Chat in the left rail"'),
        ('click @"Chat" icon in the left rail.', 'click @"Chat icon in the left rail"'),
        ('click @"Chat" under Activity', 'click @"Chat under Activity"'),
        ('click @"Chat" right', 'click @"Chat" right'),
        ('drag @"A" @"B"', 'drag @"A" @"B"'),
    ],
)
def test_a_place_written_after_the_name_is_part_of_the_target(line, mended):
    from handsfree.live.repair import repair_line

    assert repair_line(line) == mended
