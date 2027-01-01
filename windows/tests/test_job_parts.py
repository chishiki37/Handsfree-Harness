"""A long job done one part after the other, and never the same part twice."""

import asyncio

import pytest

from handsfree.brain import RunResult
from handsfree.brain.prompt import folded
from handsfree.config import Config
from handsfree.server import parts
from handsfree.server.session import Session
from test_brain import make
from test_muse_glimmer import glimmer

JOB = "Ask ChatGPT in a new chat about the controversy, then open a drawing app and draw out what you got."
TWO = (
    "Sure.PART: In ChatGPT, start a new chat, ask about the controversy and its details.\n"
    "PART: In a drawing app such as Freeform, draw the main findings.\n"
)


class Says:
    name = "local-planner:glimmer_1_5"

    def __init__(self, text):
        self.text = text

    async def stream(self, messages, *, images=(), tools=(), max_tokens=0):
        for i in range(0, len(self.text), 9):
            yield self.text[i : i + 9]


@pytest.mark.parametrize(
    ("reply", "count"),
    [
        (TWO, 2),
        ("PART: Only the one thing, in Grok Bot.", 0),
        ("I will do that.", 0),
        ("PART: " + "\nPART: ".join(["abcdefghijk"] * 9), 0),
    ],
)
def test_a_job_is_split(reply, count):
    out = asyncio.run(parts.split(Says(reply), JOB))
    assert len(out) == count and (not count or out[0].startswith("In ChatGPT") and "Freeform" in out[1])


def test_a_model_that_cannot_be_asked_splits_nothing():
    class Broken:
        async def stream(self, *a, **k):
            raise RuntimeError("off")
            yield ""

    assert asyncio.run(parts.split(Broken(), JOB)) == []


def run_job(monkeypatch, results, *, split=TWO):
    """The session's side: each part has a planner of its own. -> (asked, session, task, said)"""
    asked, said = [], []

    class Planner:
        def __init__(self, hint):
            self.handed_over, self.provider, self.hints = hint, Says(split), []
            self.cfg = type("C", (), {"guide": False, "max_turns": 0})()
            self.print, self.on_sent, self.on_wait, self.on_turn = (lambda line: None), None, None, None
            self.sent_texts, self.transcript, self.said, self.confirmed = [], [], [], ["press enter (ok)"]

        async def run(self, task):
            asked.append(task)
            return results[len(asked) - 1]

    async def run():
        s = Session(Config())

        async def emit(event, **data):
            if event == "say":
                said.append(data["text"])

        s.emit, s.harness = emit, None
        s.brain = lambda **kw: Planner("")
        t = s.tasks.add(JOB, activate=True)
        s.current = t.id
        await s.plan(Planner("report"), t)
        out = s.ended[t.id], s.found.get(t.id), s.tasks.notes(t.id)
        await s.close()
        return out

    return asked, said, asyncio.run(run())


def test_each_part_is_done_once_and_hears_what_came_before(monkeypatch):
    asked, said, (ended, found, notes) = run_job(
        monkeypatch, [RunResult("done", "Scanning code was found."), RunResult("done", "Drew five boxes.")]
    )
    assert len(asked) == 2
    assert (
        asked[0].startswith("In ChatGPT") and "part 1 of 2" in asked[0] and "next part is: In a drawing app" in asked[0]
    )
    assert asked[1].startswith("In a drawing app") and "never to be done again" in asked[1]
    assert "RESULT: Scanning code was found." in asked[1]
    assert ended[:2] == ("done", "Drew five boxes.") and found == "Part 1 is done: Scanning code was found."
    assert said == ["Part 1 is done. Now part 2 of 2."] and "Part 1 is done" in notes[0]


def test_a_part_that_fails_does_not_begin_the_job_again_and_the_rest_is_told(monkeypatch):
    asked, _, (ended, _, _) = run_job(
        monkeypatch, [RunResult("done", "Scanning code was found."), RunResult("max_turns", turns=40)]
    )
    assert len(asked) == 2 and ended[0] == "max_turns"
    assert "40 turns" in ended[1] and "Part 1 is done: Scanning code was found." in ended[1]


def test_a_job_of_one_part_runs_as_it_was_given(monkeypatch):
    asked, said, _ = run_job(monkeypatch, [RunResult("done", "ok")], split="PART: Ask ChatGPT about it.")
    assert asked == [JOB] and not said


# ------------------------------------------------------------------ what the planner remembers
def test_sixty_presses_of_page_down_are_one_line():
    read = ["press pagedown (ok)", "wait 1000 (ok)"] * 60
    lines = ['open "ChatGPT" (ok)', 'type "What is new?" (ok)', *read, "press pagedown (ok)", "click 1 1 (ok)"]
    out = folded(lines)
    assert out[:2] == lines[:2] and out[2] == "60 times: press pagedown (ok), wait 1000 (ok)" and len(out) == 5
    assert folded(["a", "b", "a", "c", "c", "c"]) == ["a", "b", "a", "3 times: c"]


ASK = "What is the latest controversy with Anthropic and spyware? Tell me the details."


def test_the_same_question_is_never_sent_twice(monkeypatch):
    again = f'click 50 150\nclick 500 500\ntype "{ASK.replace("latest", "newest")}"\npress return'
    p, sent = _glimmer(monkeypatch, [again, 'done "It was answered."'])
    brain, _, backend, _ = make("", dry_run=False, verify_done=False, app_response_timeout_s=0.01, max_turns=9)
    brain.provider, brain.handed_over, brain.sent_texts = p, "x", [ASK]
    result = asyncio.run(brain.run("part"))
    assert result.status == "done" and not any(e.kind == "unicode" for e in backend.posted)
    told = str(sent[1]["messages"])
    assert "was answered: it was not typed again" in told and "never send one again" in told


def _glimmer(monkeypatch, lines):
    return glimmer(monkeypatch, [("", x) for x in lines])


def test_a_list_typed_line_by_line_is_not_cut_up(monkeypatch):
    text = (
        'click 500 500\ntype "Scanning code"\npress return\ntype "No keylogging"\npress return\ntype "Removal planned"'
    )
    p, _ = _glimmer(monkeypatch, [text, 'done "Drew it."'])
    brain, *_ = make("", dry_run=False, verify_done=False, app_response_timeout_s=0.01, max_turns=9)
    brain.provider, brain.handed_over = p, "x"

    async def ends():
        pass

    brain._answer_ends = ends
    result = asyncio.run(brain.run("part"))
    first = [t.command.split()[0] for t in result.timings if t.turn == 1]
    assert first == ["click", "type", "press", "type", "press", "type"]


def test_scrolling_at_the_end_of_a_page_is_told(monkeypatch):
    p, sent = _glimmer(monkeypatch, ["press pagedown\nwait 10", 'done "Read it."'])
    brain, *_ = make("", dry_run=False, verify_done=False, app_response_timeout_s=0.01, max_turns=9)
    brain.provider, brain.handed_over = p, "x"
    asyncio.run(brain.run("part"))
    assert "The page did not move" in str(sent[1]["messages"])


def test_carry_on_goes_on_with_the_part_it_was_in(monkeypatch):
    """It was split anew, came out as one job, and went back to ChatGPT (31 December 2026)."""
    asked, splits = [], []
    results = [RunResult("done", "Code was found."), RunResult("max_turns", turns=40), RunResult("done", "Drew it.")]

    async def split(provider, job):
        splits.append(job)
        return ["In ChatGPT, ask about it.", "In Freeform, draw it."]

    monkeypatch.setattr(parts, "split", split)

    class Planner:
        def __init__(self):
            self.handed_over, self.provider, self.hints, self.confirmed = "report", None, [], ["click 1 1 (ok)"]
            self.cfg = type("C", (), {"guide": False, "max_turns": 0})()
            self.print, self.on_sent, self.on_wait, self.on_turn = (lambda line: None), None, None, None
            self.sent_texts, self.transcript, self.said = [], [], []

        async def run(self, task):
            asked.append((task, list(self.sent_texts)))
            self.sent_texts.append(f"message {len(asked)}")
            return results[len(asked) - 1]

    async def run():
        s = Session(Config())

        async def emit(event, **data):
            pass

        s.emit, s.harness, s.brain = emit, None, lambda **kw: Planner()
        again = JOB + "\n(This job was broken off and goes on now. Done so far: click 1 1 (ok). Notes: none.)"
        for title in (JOB, again):
            t = s.tasks.add(title, activate=True)
            s.current = t.id
            await s.plan(Planner(), t)
            s.going_on, kept = s.left_off.pop(t.id, None), s.steps_done.get(t.id)
        await s.close()
        return s, kept

    s, kept = asyncio.run(run())
    assert splits == [JOB] and len(asked) == 3 and s.going_on is None
    task, sent = asked[2]
    assert task.startswith("In Freeform") and "RESULT: Code was found." in task and "Done so far: click 1 1" in task
    assert task.count("broken off") == 1 and "message 1" in sent
