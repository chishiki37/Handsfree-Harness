#!/usr/bin/env python3
"""Can your server run Live in full duplex? Speed, "no second skipped", and tool calls.

From the project folder, with the SSH tunnel to the server open:

    .venv/bin/python scripts/probe_duplex.py --live http://127.0.0.1:18100/v1 --model MiniCPM-o-5_5-NVFP4 --minutes 2
    .venv/bin/python scripts/probe_duplex.py --live ... --model ... --minutes 20      # the real test

It uses Handsfree's own duplex connection (src/handsfree/live/duplex.py), a
made-up mail window as the screen, and on a Mac the voice of `say` as the
microphone. Nothing of your screen or your voice is sent, and nothing it calls
is run. A key, if the server wants one: LOCAL_REALTIME_API_KEY.
"""

from __future__ import annotations

import argparse
import asyncio
import os
import subprocess
import sys
import tempfile
import time
import wave
from io import BytesIO
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from PIL import Image, ImageDraw, ImageFont  # noqa: E402

from handsfree.live.agent import live_prompt, live_tools  # noqa: E402
from handsfree.live.composite import View  # noqa: E402
from handsfree.live import duplex, quick  # noqa: E402
from handsfree.live.duplex import MAX_BEHIND, MiniCPMDuplexBackend  # noqa: E402
from handsfree.providers.base import ProviderError  # noqa: E402
from handsfree.types import Frame  # noqa: E402

RATE = 24000
# In this order, over and over: each makes sense on the screen that the ones before it left.
ASKS = [
    ("Scroll down a bit.", "act"),
    ("Click the Acme Billing message.", "act"),
    ("Open Safari.", "act"),
    ("Press command T.", "act"),
    ("Type hello world.", "act"),
    ("Compare every invoice in my mail with the ones in my spreadsheet and write me a summary.", "task"),
    ("Open Mail.", "act"),
    ("Click the message from Sam Carter.", "act"),
    ("Scroll back up.", "act"),
    ("Open Calculator.", "act"),
    ("Open Notes.", "act"),
    ("Type buy milk and eggs.", "act"),
    ("Find the three cheapest flights to Tokyo next month and put them in a note.", "task"),
    ("Open Mail.", "act"),
    ("Click the Team News message.", "act"),
    ("Press escape.", "act"),
]
EVERY_S = 18  # a request this often
WITHIN_S = 12  # and its tool call this soon
SAY_S = 20  # `say` takes a second; at times the Mac's speech service hangs instead
WHO = ("Sam Carter", "Priya N.", "Team News", "Acme Billing")


class Desk:
    """A made-up computer: what is called shows on its screen, and nothing else happens."""

    def __init__(self) -> None:
        self.app, self.top, self.picked, self.typed, self.last = "Mail", 0, "", "", ""

    def run(self, lines) -> None:
        for line in lines if isinstance(lines, list) else [str(lines)]:
            line = str(line).strip()
            verb = line.split(None, 1)[0].lower() if line else ""
            named = line.split('"')[1] if line.count('"') >= 2 else line.partition(" ")[2]
            self.last = line[:80]
            if verb == "open":
                self.app, self.typed, self.picked, self.top = named, "", "", 0
            elif verb == "scroll":
                self.top = max(0, self.top + (-4 if "up" in line.lower() else 4))
            elif verb in ("click", "double_click", "doubleclick"):
                self.picked = next((w for w in WHO if w.split()[0].lower() in named.lower()), named)
            elif verb == "type":
                self.typed += named

    def screen(self, n: int) -> Frame:
        im = Image.new("RGB", (1280, 800), (70, 90, 120))
        d = ImageDraw.Draw(im)
        big, small = ImageFont.load_default(26), ImageFont.load_default(18)
        d.rectangle((0, 0, 1280, 26), fill=(235, 235, 235))
        d.text((20, 3), self.app, fill=(0, 0, 0), font=small)
        d.rectangle((120, 60, 1180, 740), fill=(250, 250, 250))
        d.text((150, 68), self.app, fill=(0, 0, 0), font=big)
        if self.app.lower().startswith("mail"):
            for i in range(15):
                who = WHO[(i + self.top) % 4]
                y = 112 + i * 40
                if self.picked == who and i < 4:
                    d.rectangle((140, y - 6, 1160, y + 28), fill=(190, 215, 250))
                d.text((150, y), f"{who}      message {i + self.top + 1}", fill=(20, 20, 20), font=small)
        else:
            d.text((150, 120), self.typed or f"A new {self.app} window", fill=(20, 20, 20), font=small)
        d.text((1040, 80), f"second {n}", fill=(120, 120, 120))
        buf = BytesIO()
        im.save(buf, "JPEG", quality=85)
        return Frame(buf.getvalue(), 1280, 800, float(n), seq=n, meta={})


def spoken(text: str) -> bytes:
    """`text` as 24 kHz PCM16 with the Mac's own voice."""
    with tempfile.TemporaryDirectory() as d:
        path = Path(d) / "ask.wav"
        subprocess.run(["say", "-o", str(path), f"--data-format=LEI16@{RATE}", text], check=True, timeout=SAY_S)
        with wave.open(str(path)) as w:
            return w.readframes(w.getnframes())


async def run(args) -> int:
    b = MiniCPMDuplexBackend(
        args.model,
        base_url=args.live,
        api_key=os.environ.get("LOCAL_REALTIME_API_KEY"),
        detail=args.detail,
        server=args.server,
    )
    speaks = sys.platform == "darwin" and not args.silent
    sounds = []
    if speaks:  # before connecting: nothing else can go on meanwhile
        print("recording the requests with this Mac's voice...", flush=True)
        try:
            sounds = [(spoken(t), t, tool) for t, tool in ASKS]
        except (OSError, subprocess.SubprocessError) as exc:
            print(f"FAIL  this Mac's voice does not answer ({type(exc).__name__}). Restart its speech service with")
            print("          pkill -f speechsynthesisd")
            print("      and see if `say hello` speaks. Or test the speed only, with --silent")
            return 2
    if args.fresh:
        duplex.RENEW_BEATS, duplex.RENEW_LATEST = args.fresh, args.fresh + 120
    began = time.monotonic()
    desk = Desk()
    asked: list[tuple[float, str, str, int]] = []  # when, what, the tool for it, how old the session was

    async def view():
        n = int(time.monotonic() - began)
        return View(await asyncio.to_thread(desk.screen, n), [[120, 60, 1060, 680]], (300 + 10 * (n % 40), 300))

    b.view = view

    class Heard:
        """In place of your speech-to-text: what was asked is known here."""

        async def transcribe(self, sound, rate) -> str:
            return asked[-1][1] if asked else ""

    async def plain(words):
        got = quick.plan(words, platform="macos", app=desk.app, width=1280, height=800)
        return list(got.lines) if got is not None and not got.stop and not got.targets else None

    if args.forget:
        b.carried = lambda: ""
    if not args.alone:
        b._stt, b.quick = Heard(), plain
    try:
        await b.connect(live_prompt("macos"), live_tools())
    except ProviderError as exc:
        print(f"FAIL  {exc}")
        return 2
    print(f"connected to {b.server} (picture detail {b.detail})")
    if b.only_writes:
        print("this server only writes: Handsfree reads its replies out")

    if not speaks:
        print("no voice here: speed only, no tool calls")
    calls: list[tuple[float, str, bool]] = []  # when, the tool, whether Handsfree stepped in for the model
    replies: list[tuple[float, str]] = []
    failed: list[str] = []

    async def listen():
        async for ev in b.events():
            if ev.kind == "tool_call":
                calls.append((time.monotonic(), ev.name, ev.call_id.startswith(duplex.OWN)))
                lines = ev.args.get("lines") or []
                if ev.name == "act":
                    desk.run(lines)
                    result = {"ok": True, "done": lines}
                elif ev.name == "task":
                    result = {"ok": True, "started": True}
                elif ev.name == "find":
                    result = {"ok": True, "found": True, "ref": "t1"}
                else:
                    result = {"ok": True}
                await b.send_tool_result(ev.call_id, ev.name, result)
            elif ev.kind == "transcript_out":
                replies.append((time.monotonic(), ev.text))
            elif ev.kind == "error":
                failed.append(ev.text)

    async def talk():
        """The microphone: 20 ms at a time, in real time, silence between requests."""
        piece, due, pending, k, next_ask = RATE * 2 // 50, time.monotonic(), b"", 0, 5.0
        while True:
            if sounds and not pending and time.monotonic() - began > next_ask:
                pending, text, tool = sounds[k % len(sounds)]
                asked.append((time.monotonic() + len(pending) / 2 / RATE, text, tool, b._session_beats))
                k, next_ask = k + 1, next_ask + EVERY_S
            now, pending = pending[:piece], pending[piece:]
            await b.send_audio(now + bytes(piece - len(now)), RATE)
            due += 0.02
            await asyncio.sleep(max(0.0, due - time.monotonic()))

    tasks = [asyncio.create_task(listen()), asyncio.create_task(talk())]
    try:
        while time.monotonic() - began < args.minutes * 60 and not b.lost:
            await asyncio.sleep(10)
            r = b.report()
            print(
                f"{time.monotonic() - began:6.0f} s  done {r['beats']}  waiting {b.waiting}  "
                f"p95 {r['beat_ms_p95']} ms  worst wait {r['most_behind']}",
                flush=True,
            )
        r, waiting = b.report(), b.waiting
    finally:
        for t in tasks:
            t.cancel()
        await b.close()

    lost = r["beats_made"] - r["beats"] - waiting - 1
    checks = [
        (
            "the connection held",
            not b.lost and r["reconnects"] == 0,
            f"{r['reconnects']} reconnects, {r['renewals']} planned new sessions",
        ),
        (
            "no second was skipped",
            lost <= 0 and r["gaps"] == 0,
            f"{r['beats']} of {r['beats_made']} confirmed, {r['gaps']} gaps",
        ),
        (
            "95% of seconds done within 0.8 s",
            (r["beat_ms_p95"] or 9e9) <= 800,
            f"p50 {r['beat_ms_p50']} ms, p95 {r['beat_ms_p95']} ms",
        ),
        (f"never more than {MAX_BEHIND} seconds behind", r["most_behind"] <= MAX_BEHIND, f"worst {r['most_behind']}"),
    ]
    end = time.monotonic()
    answerable = [a for a in asked if end - a[0] > WITHIN_S]
    if answerable:
        ages: dict[int, list[bool]] = {}
        saved = 0
        print("\nrequests (the number is how many seconds old the session was):")
        for at, text, tool, age in answerable:
            here = [(name, own) for t, name, own in calls if -3 <= t - at <= WITHIN_S]
            ok = any(name == tool and not own for name, own in here)
            helped = not ok and any(own for _, own in here)
            saved += helped
            ages.setdefault(age // 120, []).append(ok)
            said = " ".join("".join(t for when, t in replies if -3 <= when - at <= WITHIN_S).split())[:90]
            did = (
                f"called {', '.join(name for name, own in here if not own) or 'nothing'}" if here else "called nothing"
            )
            print(
                f"  {'ok  ' if ok else 'help' if helped else 'MISS'} {age:4d}  {text[:44]:44}  {did}{f'; said: {said}' if said else ''}"
            )
        hits = sum(map(sum, ages.values()))
        n = len(answerable)
        checks.append(("requests were carried out", hits + saved >= 0.9 * n, f"{hits + saved} of {n}"))
        checks.append(
            ("the model made the call itself", hits >= 0.8 * n, f"{hits} of {n}; Handsfree stepped in {saved} times")
        )
        print("\nthe model's own calls, by age of the session:")
        for k in sorted(ages):
            print(f"  {k * 2:2d} to {k * 2 + 2:2d} minutes: {sum(ages[k])} of {len(ages[k])}")
    print()
    for name, ok, detail in checks:
        print(f"{'PASS' if ok else 'FAIL'}  {name}  ({detail})")
    print(f"all seconds: {r['beat_ms_mean']} ms on average")
    if r["beats_with_words"]:
        print(f"seconds in which it wrote something: {r['beats_with_words']}, {r['beat_ms_with_words']} ms on average")
    slow = [(n, ms, what) for n, ms, what in b.beat_log if ms > 1000]
    if slow:
        print(f"seconds that took more than 1000 ms: {len(slow)}, the slowest first")
        slow.sort(key=lambda s: -s[1])
        for n, ms, what in slow[:15]:
            print(f"      second {n}: {ms:.0f} ms  {what or 'nothing written'}")
    if r["unreadable_calls"]:
        print(f"tool calls that the server could not read: {r['unreadable_calls']}")
    if failed:
        print("the server said:", "; ".join(sorted(set(failed))[:5]))
    if (r["beat_ms_p95"] or 0) > 800 or r["most_behind"] > MAX_BEHIND:
        if b.server == "sglang":
            print("\nToo slow. In this order: --detail 2, then --detail 1; stop other models on that Spark.")
        else:
            print("\nSlow seconds are caught up with when the average stays well under 1000 ms.")
            print("If it falls behind, stop other models on that Spark.")
    return 0 if all(ok for _, ok, _ in checks) else 1


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--live", required=True, help="the server's address, e.g. http://127.0.0.1:18100/v1")
    p.add_argument("--model", required=True, help="the name it serves the model under")
    p.add_argument("--minutes", type=float, default=2.0)
    p.add_argument("--detail", type=int, default=4, help="picture detail, 1 to 9 (SGLang-Omni only)")
    p.add_argument("--server", choices=("auto", "sglang", "vllm"), default="auto")
    p.add_argument("--fresh", type=int, default=0, help="vLLM-Omni: a new session after this many seconds")
    p.add_argument("--forget", action="store_true", help="a new session is told nothing of the one before it")
    p.add_argument("--alone", action="store_true", help="the model alone: Handsfree does not step in")
    p.add_argument("--silent", action="store_true", help="speed only")
    return asyncio.run(run(p.parse_args()))


if __name__ == "__main__":
    raise SystemExit(main())
