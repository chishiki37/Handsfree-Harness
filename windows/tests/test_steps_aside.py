"""A job that was handed over goes on when the user moves the mouse or types,
does not go back and forth between two apps, and ends only when it is stuck."""

import asyncio
import json

import pytest

import handsfree.server.session as session_module
from handsfree.brain.prompt import build_context
from handsfree.commands import Command, LineParser
from handsfree.config import NO_TURN_LIMIT
from handsfree.live.agent import _new_pages
from handsfree.providers.fake import FakeProvider
from handsfree.server import parts
from test_brain import make
from test_server import client, frame, send


class Mac:
    """What the app does with labels, commands and the user's hands
    (ClientSession.swift: handle, halt, pump)."""

    def __init__(self, ws, takes=0.02):
        self.ws, self.takes = ws, takes
        self.planning = self.pending = False
        self.running = None
        self.ran, self.labels, self.said, self.nacks, self.dropped = [], [], [], 0, []
        self.states = []

    async def listen(self):
        while True:
            e = json.loads(await self.ws.recv())
            d = e["data"]
            if e["type"] == "computer.label.updated":
                self.labels.append(d["label"])
                self.planning = d["label"] in ("Thinking", "Working")
                if d["label"] in ("Paused", "Listening"):
                    self.pending, self.running = False, None
            elif e["type"] == "computer.commands":
                for c in d["cmds"]:
                    if self.pending:
                        self.dropped.append(c["line"])
                        continue
                    self.running = c["cmd_id"]
                    asyncio.create_task(self.run(c))
            elif e["type"] == "confirm.request":
                await send(self.ws, "confirm.reply", confirm_id=d["confirm_id"], approved=True)
                asyncio.create_task(self.wave(6))  # the mouse that clicked it goes back
            elif e["type"] == "say":
                self.said.append(d["text"])
            elif e["type"] == "task.updated":
                self.states.append(d["state"])

    async def run(self, c):
        await asyncio.sleep(self.takes)
        if self.running == c["cmd_id"]:
            self.running = None
            self.ran.append(c["line"])
            await send(self.ws, "computer.command.results", results=[dict(cmd_id=c["cmd_id"], at=1, ok=True, error="")])

    async def wave(self, times):
        for _ in range(times):
            await self.hand()
            await asyncio.sleep(0.02)

    async def hand(self):
        """One move of the mouse, or one key."""
        if self.pending or not (self.planning or self.running):
            return
        self.pending, self.planning, self.running = True, False, None
        self.nacks += 1
        await send(self.ws, "computer.input.nack", scope="user-input", cmd_ids=[], released=[])


def job(monkeypatch, replies, during, *, takes=0.02, thinks=0.05, handed=True):
    """A job in Drive over the wire, while `during(mac, session)` runs. -> (mac, prompts, session)"""
    monkeypatch.setattr(session_module, "QUIET_LOOK_S", 0.08)
    monkeypatch.setattr(session_module, "QUIET_AGAIN_S", 0.05)
    prompts = []

    class Planner(FakeProvider):
        async def stream(self, messages, **kw):
            text = str(messages[-1].content)
            if text.startswith("Split a job"):
                yield "PART: only one thing"
                return
            prompts.append(text)
            await asyncio.sleep(thinks)
            yield replies[min(len(prompts), len(replies)) - 1]

    monkeypatch.setattr(session_module, "get_provider", lambda *a, **k: Planner())

    async def run():
        async with client("drive", drive_consent=True) as (ws, s):
            mac = Mac(ws, takes)
            listening = asyncio.create_task(mac.listen())
            s.scripted_ok = lambda mode: True
            s.harness = None
            await ws.send(frame(18))
            await s.start("Look it up", user=False, hint="told" if handed else "")
            work = s.job
            hands = asyncio.create_task(during(mac, s))
            async with asyncio.timeout(20):
                await asyncio.gather(work, return_exceptions=True)
            hands.cancel()
            await asyncio.sleep(0.05)
            listening.cancel()
            return mac, prompts, s

    return asyncio.run(run())


async def nothing(mac, s):
    pass


def test_the_mouse_while_it_thinks_or_waits_changes_nothing(monkeypatch):
    async def hands(mac, s):
        await asyncio.sleep(0.03)
        await mac.hand()  # it is thinking
        while not mac.ran:
            await asyncio.sleep(0.01)
        for _ in range(12):  # and now it waits
            await mac.hand()
            await asyncio.sleep(0.02)

    mac, prompts, s = job(monkeypatch, ["press cmd+n\nwait 1500\npress cmd+t\n", 'done "All of it."'], hands)
    assert mac.ran[:2] == ["press cmd+n", "press cmd+t"] and mac.nacks >= 2 and not mac.dropped
    assert "done" in mac.states and "stopped" not in mac.states and len(prompts) == 2


def test_a_line_that_was_broken_off_is_looked_at_and_done_again(monkeypatch):
    async def hands(mac, s):
        while mac.running is None:
            await asyncio.sleep(0.005)
        await asyncio.sleep(0.15)
        await mac.hand()

    mac, prompts, s = job(monkeypatch, ['type "hello there"\n', 'type "there"\n', 'done "Typed."'], hands, takes=0.3)
    assert mac.ran[0] == 'type "there"' and "done" in mac.states and "stopped" not in mac.states
    assert "The user used the mouse or keyboard" in prompts[1] and "type only what is missing" in prompts[1]


def test_a_line_that_was_allowed_with_a_click_is_sent_once_the_mouse_is_still(monkeypatch):
    mac, prompts, s = job(monkeypatch, ['type "hello there"\n', 'done "Typed."'], nothing)
    assert mac.ran == ['type "hello there"', 'done "Typed."'] and mac.nacks and len(prompts) == 2


def test_it_never_acts_while_the_user_types_and_then_looks_again(monkeypatch):
    monkeypatch.setattr(session_module, "TELL_BUSY_S", 0.3)
    typed_until = []

    async def hands(mac, s):
        for _ in range(60):
            await mac.hand()
            await asyncio.sleep(0.02)
        typed_until.append(len(mac.ran))

    mac, prompts, s = job(monkeypatch, ["press cmd+n\n", "press cmd+n\n", 'done "Good."'], hands)
    assert typed_until == [0] and mac.ran[0] == "press cmd+n" and "done" in mac.states
    assert mac.said.count("I'll go on as soon as you're not using the mouse or keyboard.") == 1


def test_esc_twice_still_ends_it(monkeypatch):
    async def hands(mac, s):
        await asyncio.sleep(0.1)
        await send(mac.ws, "computer.input.nack", scope="escape", cmd_ids=[], released=[])

    mac, prompts, s = job(monkeypatch, ["wait 5000\n"], hands)
    assert "stopped" in mac.states and s.stopped_by.startswith("Esc")


def test_a_job_that_was_not_handed_over_stops_as_before(monkeypatch):
    async def hands(mac, s):
        await asyncio.sleep(0.03)
        await mac.hand()

    mac, prompts, s = job(monkeypatch, ["press cmd+n\n"], hands, thinks=0.3, handed=False)
    assert "stopped" in mac.states and not mac.ran


# ------------------------------------------------------------------ going on for as long as it gets somewhere
def handed(replies, front="ChatGPT", **cfg):
    brain, provider, backend, _ = make(replies, verify_done=False, **cfg)
    brain.handed_over = "told"
    brain.frontmost_app = lambda: front if isinstance(front, str) else front[min(len(provider.calls), len(front)) - 1]
    return brain, provider


def said(provider, i):
    return "\n".join(str(m.content) for m in provider.calls[i]["messages"])


def test_a_job_that_gets_somewhere_is_not_cut_off(monkeypatch):
    brain, provider = handed([f"click {10 + i} 10\n" for i in range(12)] + ['done "ok"\n'], max_turns=4)
    brain.renew_turns = 4
    result = asyncio.run(brain.run("test"))
    assert result.status == "done" and result.turns == 13 and " of " not in said(provider, 5).rsplit("Turn", 1)[1]


def test_one_that_goes_round_ends():
    brain, provider = handed(["click 10 10\n", *[f"scroll 10 10 0 {100 + i}\n" for i in range(20)]], max_turns=6)
    brain.renew_turns = 6
    result = asyncio.run(brain.run("test"))
    assert result.status == "max_turns" and result.turns == 7 and result.renewed
    assert session_module.failure_message(result) == "I got no further in the last 40 steps"


def test_no_limit_is_shown_when_there_is_none():
    f = type("F", (), {"width": 10, "height": 10, "t": 0.0, "display": None})()
    text = build_context(task="t", frame=f, turn=3, max_turns=NO_TURN_LIMIT, held="none", confirmed=[], feedback=[])
    assert text.endswith("Turn 3. Reply with command lines only.")


# ------------------------------------------------------------------ back and forth
def opens(brain, *lines):
    return [bool(brain._goes_round(Command("open", {"text": x}, f'open "{x}"'))) for x in lines]


def note(brain, text):
    return brain._goes_round(Command("note", {"text": text}, f'note "{text}"'))


def test_two_apps_are_not_opened_in_turns():
    brain, _ = handed(['done "ok"\n'])
    assert opens(brain, "Google Chrome", "ChatGPT", "Google Chrome", "Google Chrome") == [False, False, True, True]
    note(brain, "The FBI found no proof.")
    assert opens(brain, "Google Chrome", "ChatGPT") == [False, False]
    note(brain, "The FBI found no proof.")  # nothing new
    assert opens(brain, "Google Chrome") == [True]
    assert opens(brain, "https://docs.new", "Google Chrome") == [False, False]


def test_it_makes_a_note_before_it_leaves_what_it_read():
    brain, _ = handed(['done "ok"\n'])
    brain._read_here = True
    why = brain._goes_round(Command("open", {"text": "https://docs.new"}, 'open "https://docs.new"'))
    assert "leaving ChatGPT" in why and "note" in why
    assert opens(brain, "Google Chrome") == [False]  # asked once
    other, _ = handed(['done "ok"\n'])
    other._read_here = True
    note(other, "What it said.")
    assert opens(other, "Google Chrome") == [False]


def test_the_browser_and_its_page_are_opened_together():
    brain, provider = handed(['open "Google Chrome"\nwait 1\nopen "https://docs.new"\nclick 5 5\n', 'done "ok"\n'])
    result = asyncio.run(brain.run("test"))
    ran = [t.command for t in result.timings]
    assert ran[:3] == ['open "Google Chrome"', "wait 1", 'open "https://docs.new"'] and "click 5 5" not in ran


# ------------------------------------------------------------------ a long text
@pytest.mark.parametrize("sep", [" ", "\\n\\n"])
def test_a_long_text_is_typed_in_pieces(sep):
    text = sep.join(f'Sentence {i} of the summary, \\"quoted\\".' for i in range(150))
    got = LineParser(width=100, height=100, in_pieces=True).feed(f'type "{text}"\n')
    assert len(got) >= 3 and all(c.verb == "type" and len(c.args["text"]) <= 2000 for c in got)
    assert "".join(c.args["text"] for c in got) == text.replace("\\n", "\n").replace('\\"', '"')
    assert not any(c.args["text"].endswith("\n") for c in got[:-1])


def test_a_new_google_doc_has_an_address():
    assert "https://docs.new" in _new_pages("then go to Google Docs and write it down") and not _new_pages(
        "Ask ChatGPT"
    )


# ------------------------------------------------------------------ carry on, from the part it was in
def test_carry_on_keeps_the_parts():
    title = "Do A, then B.\n(This job was broken off and goes on now. Done so far: x.)"
    assert parts.broken_off(title).startswith("\n(This job was broken off") and not parts.broken_off("Do A.")
    assert "broken off" not in parts.told(title, ["A", "B"], 0, [], [])


# ------------------------------------------------------------------ a page that is still being written
def test_a_scroll_is_sent_with_the_newest_picture(monkeypatch):
    """The client refuses a line for a place that changed since its frame: seven scrolls of ChatGPT's answer."""
    seqs = []

    class Watching(Mac):
        async def run(self, c):
            seqs.append((c["line"].split()[0], c["frame_seq"]))
            await super().run(c)

    monkeypatch.setitem(globals(), "Mac", Watching)

    async def hands(mac, s):
        await asyncio.sleep(0.1)
        await mac.ws.send(frame(19, "black"))

    mac, prompts, s = job(monkeypatch, ["scroll 60 40 0 300\n", 'done "Read."'], hands, thinks=0.4)
    assert seqs[0] == ("scroll", 19) and mac.ran[0].startswith("scroll")


def test_a_scroll_of_any_other_job_is_checked_as_before(monkeypatch):
    seqs = []

    class Watching(Mac):
        async def run(self, c):
            seqs.append((c["line"].split()[0], c["frame_seq"]))
            await super().run(c)

    monkeypatch.setitem(globals(), "Mac", Watching)

    async def hands(mac, s):
        await asyncio.sleep(0.1)
        await mac.ws.send(frame(19))  # the same picture: not stale, and sent with the frame it was planned on

    mac, prompts, s = job(monkeypatch, ["scroll 60 40 0 300\n", 'done "Read."'], hands, thinks=0.4, handed=False)
    assert seqs[0][0] == "scroll" and seqs[0][1] < 19
