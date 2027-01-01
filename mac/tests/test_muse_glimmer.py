"""Muse Glimmer as planner, click finder and turn-based Live: where it points,
and how long it thinks."""

import asyncio
import json

import pytest

from handsfree.commands import NORM1000, PIXELS, model_space
from handsfree.config import Config
from handsfree.live import minicpm
from handsfree.live.local_omni import LocalOmniBackend
from handsfree.live.resolve import ProviderGrounder
from handsfree.providers import openai_compatible as oc
from handsfree.providers.base import Message
from handsfree.types import Frame
from test_brain import make


@pytest.mark.parametrize(
    "name", ["meta-models/Muse-Glimmer-1.5-30B-NVFP4", "muse-glimmer-1.5", "muse_glimmer", "glimmer_1_5"]
)
def test_it_points_on_the_grid_it_was_trained_on(name):
    assert model_space(name) == NORM1000


def test_other_models_point_as_before():
    assert model_space("muse-spark") == model_space("MiniCPM-o-5_5-NVFP4") == model_space("gpt-6-luna") == PIXELS


def provider(model, effort=""):
    return oc.OpenAICompatibleProvider(
        model, None, "http://127.0.0.1:9/v1", vendor="local-planner", reasoning_effort=effort
    )


def test_it_thinks_little_unless_asked_and_has_room_for_it():
    p = provider("muse-glimmer-1.5").payload([Message("user", "x")], (), 800)
    assert p["reasoning_effort"] == "low" and p["max_tokens"] == 800 + oc.THINKING_ROOM
    assert provider("muse-glimmer-1.5", "high").payload([], (), 800)["reasoning_effort"] == "high"
    assert "reasoning_effort" not in provider("qwen3-coder").payload([], (), 800)


def test_a_short_served_name_counts_too():
    assert provider("glimmer_1_5").payload([], (), 800)["reasoning_effort"] == "low"


def test_refusing_to_stop_thinking_leaves_it_on_low():
    p = provider("muse-glimmer-1.5", "none")
    assert p._drop_rejected_effort(oc.ProviderError("400: reasoning_effort none is not supported", status=400))
    assert p.payload([], (), 800)["reasoning_effort"] == "low"


def test_the_click_finder_asks_which_model_it_is_before_it_asks_where(monkeypatch):
    asked = []

    async def served(base_url, headers=None):
        return "muse-glimmer-1.5"

    async def stream(self, messages, *, images=(), tools=(), max_tokens=800):
        asked.append(messages[-1].content)
        yield "click 500 250"

    monkeypatch.setattr(oc, "served_model", served)
    monkeypatch.setattr(oc.OpenAICompatibleProvider, "stream", stream)
    cfg = Config(base_urls={"local-planner": "http://127.0.0.1:18102/v1"})
    spot = asyncio.run(ProviderGrounder("local-planner:auto", cfg).locate("Send", Frame(b"", 1280, 800, 0.0)))
    assert "grid" in asked[0] and abs(spot[0] - 640) <= 1 and abs(spot[1] - 200) <= 1


def test_as_the_fallback_live_it_answers_quickly_too():
    b = LocalOmniBackend("muse-glimmer-1.5", base_url="http://127.0.0.1:9/v1")
    assert b._payload()["reasoning_effort"] == "low"
    assert "reasoning_effort" not in LocalOmniBackend("qwen3-omni", base_url="http://127.0.0.1:9/v1")._payload()


def picked_in_the_app(cfg, monkeypatch, reply="click 500 250"):
    """`minicpm:auto`, what the app's Click finder menu writes for a server of your own."""
    sent = []

    async def served(base_url, headers=None):
        return "muse-glimmer-1.5"

    async def once(self, messages, images, max_tokens, tools=()):
        sent.append(self.payload(messages, images, max_tokens))
        yield reply

    monkeypatch.setattr(minicpm, "served_model", served)
    monkeypatch.setattr(oc.OpenAICompatibleProvider, "_stream_once", once)
    return minicpm.make_grounder("minicpm:auto", cfg), sent


def test_picked_as_click_finder_in_the_app_it_gets_room_to_think(monkeypatch):
    cfg = Config(base_urls={"minicpm": "http://127.0.0.1:18102/v1"})
    g, sent = picked_in_the_app(cfg, monkeypatch)
    spot = asyncio.run(g.locate("Send", Frame(b"", 1280, 800, 0.0)))
    assert abs(spot[0] - 640) <= 1 and abs(spot[1] - 200) <= 1
    assert sent[0]["reasoning_effort"] == "low" and sent[0]["max_tokens"] > oc.THINKING_ROOM
    assert "grammar" not in sent[0] and not g.race  # slow to ask: only for what the app did not name


def test_a_click_finder_on_the_live_server_is_asked_only_when_needed():
    live = "http://127.0.0.1:18100/v1"
    cfg = Config(live_provider="local-realtime:MiniCPM-o-5_5", base_urls={"minicpm": live, "local-realtime": live})
    assert not minicpm.make_grounder("minicpm:MiniCPM-o-5_5", cfg).race
    apart = Config(live_provider="local-realtime:MiniCPM-o-5_5", base_urls={"local-realtime": live})
    assert minicpm.make_grounder("minicpm:MiniCPM-o-5_5", apart).race


def test_a_list_it_writes_as_text_is_read():
    from handsfree.live.repair import normalize_act_args

    seen = {"lines": '["press cmd+a", "press cmd+c"], "done": true'}  # 30 December 2026
    assert normalize_act_args(seen, texts=True) == {"lines": ["press cmd+a", "press cmd+c"], "done": True}
    assert normalize_act_args({"lines": 'open "Safari"\nwait 1'}, texts=True) == {"lines": ['open "Safari"', "wait 1"]}
    assert normalize_act_args({"lines": ["wait 1"]}, texts=True) == {"lines": ["wait 1"]}
    assert normalize_act_args({"lines": "[broken"}, texts=True) == {"lines": "[broken"}


# ------------------------------------------------------------------ as a planner
def glimmer(monkeypatch, turns, *, refuse=False):
    """A provider whose server answers as vLLM does for Muse: the remark is
    text, and what it does comes as a tool call, or not at all when no tool was
    offered. `turns`: (remark, lines) for each reply."""
    sent = []

    async def sse(url, *, payload, timing, **kw):
        sent.append(payload)
        if refuse and "tools" in payload:
            raise oc.ProviderError('400: "auto" tool choice requires --enable-auto-tool-choice', status=400)
        remark, lines = turns[min(len([p for p in sent if not refuse or "tools" not in p]), len(turns)) - 1]
        yield {"choices": [{"delta": {"reasoning": "Let me see."}}]}
        yield {"choices": [{"delta": {"content": remark}}]}
        if "tools" in payload and lines:
            name = payload["tools"][0]["function"]["name"]
            args = json.dumps({"lines": lines})
            yield {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"name": name, "arguments": ""}}]}}]}
            yield {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": args}}]}}]}
        yield {"choices": [{"delta": {}, "finish_reason": "tool_calls" if "tools" in payload else "stop"}]}

    monkeypatch.setattr(oc, "sse_json", sse)
    return provider("glimmer_1_5"), sent


def plan(p, **cfg):
    brain, _, backend, _ = make(
        "", dry_run=False, verify_done=False, early_done_threshold=None, app_response_timeout_s=0.01, **cfg
    )
    brain.provider, brain.space = p, NORM1000
    printed = []
    brain.print = printed.append
    return asyncio.run(brain.run("Ask Grok Bot about Cuba")), backend, printed


REMARK = "Starting the Cuba analysis in Grok Bot — sending the first prompt covering all six dimensions."


def test_the_planner_acts_through_the_tool_it_is_given(monkeypatch):
    p, sent = glimmer(
        monkeypatch, [(REMARK, 'click 500 900\ntype "What is new in Cuba?"\npress enter'), ("Done.", 'done "Said."')]
    )
    result, backend, _ = plan(p)
    assert result.status == "done" and result.summary == "Said." and result.turns == 2
    kinds = [e.kind for e in backend.posted]
    assert "mouse_down" in kinds and "unicode" in kinds
    assert [t["function"]["name"] for t in sent[0]["tools"]] == ["run"] and sent[0]["tool_choice"] == "auto"
    assert "call the tool `run`" in sent[0]["messages"][0]["content"]


def test_a_remark_with_no_call_is_told_how_and_its_make_up_is_logged(monkeypatch):
    p, sent = glimmer(monkeypatch, [(REMARK, ""), ("", 'done "Said."')])
    result, _, printed = plan(p)
    assert result.status == "done" and result.turns == 2
    assert "Call the tool `run` now" in str(sent[1]["messages"])
    assert any("tool calls: none, ended with tool_calls" in line for line in printed)


def test_a_server_without_tool_calling_gets_plain_lines_as_before(monkeypatch):
    p, sent = glimmer(monkeypatch, [('Opening it.open "Grok Bot"', ""), ('done "Said."', "")], refuse=True)
    result, _, _ = plan(p)
    assert result.status == "done" and result.turns == 2
    assert [("tools" in x) for x in sent] == [True, False, False]
    assert "call the tool" not in sent[1]["messages"][0]["content"]


def test_only_the_planner_gets_the_tool_and_only_for_this_model(monkeypatch):
    p, sent = glimmer(monkeypatch, [("click 500 250", "")])

    async def ask(q):
        return "".join([t async for t in q.stream([Message("user", "where?")])])

    assert asyncio.run(ask(p)) == "click 500 250" and "tools" not in sent[0]
    assert not provider("qwen3-coder").acts_by_tool and p.acts_by_tool


@pytest.mark.parametrize(
    ("name", "args", "lines"),
    [
        (
            "run",
            {"lines": 'click 5 9\ntype "a\nb \\"c\\""\npress enter'},
            'click 5 9\ntype "a\\nb \\"c\\""\npress enter',
        ),
        ("run", {"lines": ['open "Grok Bot"', "wait 800"]}, 'open "Grok Bot"\nwait 800'),
        ("open", {"text": "Grok Bot"}, 'open "Grok Bot"'),
        ("run", {}, ""),
    ],
)
def test_the_lines_in_a_call(name, args, lines):
    assert oc.lines_of(name, json.dumps(args)) == lines


def test_half_a_call_is_not_read():
    assert oc.lines_of("run", '{"lines": "open') is None


# ------------------------------------------------------------------ one message at a time
@pytest.mark.parametrize(
    ("wrote", "lines"),
    [
        (r'type "What is new?"\n', 'type "What is new?"\npress return'),  # as it wrote them on 30 December 2026
        (r'type "What is new?\n"', 'type "What is new?"\npress return'),
        (r'type "One\ntwo"', r'type "One\ntwo"'),
        (r'type "say \"hi\""', r'type "say \"hi\""'),
    ],
)
def test_return_after_a_text_is_a_line_of_its_own(wrote, lines):
    assert oc.lines_of("run", json.dumps({"lines": wrote})) == lines


BLIND = """open "Grok Bot"
wait 10
click 500 800
type "What is new in Cuba?"
press return"""
TALK = """click 500 900
type "What is new in Cuba?"
press return
wait 10
type "And what comes next?"
press return
wait 9
wait 8
done "Asked it all." """


def test_a_conversation_is_not_written_blind(monkeypatch):
    p, sent = glimmer(monkeypatch, [("", BLIND), ("", TALK), ("", 'note "Power cuts."\ndone "Power cuts go on."')])
    brain, _, backend, _ = make("", dry_run=False, verify_done=False, app_response_timeout_s=0.01, max_turns=9)
    brain.provider, brain.space, brain.handed_over = p, NORM1000, True
    waits = []

    async def answer():
        waits.append(brain._look_after)

    brain._answer_ends = answer
    result = asyncio.run(brain.run("Ask Grok Bot about Cuba"))
    ran = [t.command for t in result.timings]
    assert ran[:2] == ['open "Grok Bot"', "wait 10"] and ran[2].startswith("click")
    assert ran[3:6] == ['type "What is new in Cuba?"', "press return", "wait 10"]
    assert result.status == "done" and result.summary == "Power cuts go on." and result.turns == 3
    assert waits == ["press return"]  # only what may be answered is waited for
    told = str(sent[2]["messages"])
    assert "did not run" in told and "And what comes next" in told and "keep what it says with note" in told


def test_a_task_the_user_gave_the_planner_runs_as_before(monkeypatch):
    p, _ = glimmer(monkeypatch, [("", TALK)])
    result, _, _ = plan(p)
    first = [t.command.split()[0] for t in result.timings if t.turn == 1]
    assert first.count("type") == 2 and first[-1] == "done"


@pytest.mark.parametrize(
    ("line", "parts"),
    [
        ('click @"Message" type "What now?" press enter', ['click @"Message"', 'type "What now?"', "press enter"]),
        ('type "Is it done?" press enter', ['type "Is it done?"', "press enter"]),
        ("click 640 677 left wait 300 press cmd+a", ["click 640 677 left", "wait 300", "press cmd+a"]),
        ('type "press enter and type \\"x\\" press tab"', None),
        ('click @"Send" right', None),
        ('open "Grok Bot"', None),
        ("type press enter to go on", None),
        ('scroll @"page" 0 600', None),
        ('say "Click here" ', ['say "Click here"']),
        ("I would click 10 10 press enter", None),
        ("press cmd+space", None),
    ],
)
def test_several_commands_on_one_line_are_taken_apart(line, parts):
    from handsfree.commands import split_commands
    from handsfree.live.repair import repair_lines

    assert split_commands(line) == (parts or [line])
    if parts and "@" in line:  # as MiniCPM-o wrote it for `act`, four times
        assert repair_lines([line], apart=True) == parts


def test_the_user_is_told_that_it_waits_for_an_answer():
    brain, *_ = make(
        ['type "Hi"\npress return\n', 'done "ok"\n'], dry_run=False, verify_done=False, app_response_timeout_s=0.01
    )
    brain.handed_over = True
    told = []

    async def sent():
        told.append("sent")

    async def ends():
        told.append("waited")

    brain.on_sent, brain._answer_ends = sent, ends
    assert asyncio.run(brain.run("Say hi")).status == "done"
    assert told == ["sent", "waited"]
