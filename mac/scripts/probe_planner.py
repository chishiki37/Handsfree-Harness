#!/usr/bin/env python3
"""Ask your planner's model for its first steps, on made-up pictures.

    .venv/bin/python scripts/probe_planner.py

Nothing is opened, clicked or typed: the lines are read and printed, in dry run.
It shows an empty desktop, a chat app with an empty message box, and the same
app with an answer in it, and checks that each brings command lines that make
sense. The result is also kept in .scratch/probe_planner.txt.
"""

from __future__ import annotations

import argparse
import asyncio
import io
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))

from PIL import Image, ImageDraw, ImageFont  # noqa: E402

from handsfree.act.executor import Executor  # noqa: E402
from handsfree.act.quartz import DryRunBackend  # noqa: E402
from handsfree.brain import Brain, BrainConfig  # noqa: E402
from handsfree.capture.ring import FrameRing  # noqa: E402
from handsfree.clock import SessionClock  # noqa: E402
from handsfree.config import Config  # noqa: E402
from handsfree.live import pointing  # noqa: E402
from handsfree.live.agent import PLANNER_REPORTS  # noqa: E402
from handsfree.providers.openai_compatible import create  # noqa: E402
from handsfree.safety.gate import SafetyGate  # noqa: E402
from handsfree.server import parts  # noqa: E402
from handsfree.safety.killswitch import KillSwitch  # noqa: E402
from handsfree.types import DisplayGeometry, Frame  # noqa: E402

W, H = 1280, 831
BOX = (330, 750, 1240, 805)  # the message box in the made-up chat app
JOB = (
    "Use Grok Bot for a back-and-forth with several prompts about the current situation in Cuba, then say what could "
    "happen in the next three months."
)
ANSWER = [
    "You: What are the main political and economic developments in Cuba now?",
    "",
    "Grok Bot: The main points are power cuts, shortages of fuel and food,",
    "emigration, and slow reform. Shall I go into one of these?",
]


def picture(kind: str) -> bytes:
    im = Image.new("RGB", (W, H), (46, 86, 122) if kind == "desktop" else (250, 250, 250))
    d = ImageDraw.Draw(im)
    font = ImageFont.load_default(20)
    d.rectangle((0, 0, W, 26), fill=(235, 235, 235))
    d.text(
        (40, 2),
        "Finder   File   Edit   View" if kind == "desktop" else "Grok Bot   File   Edit   View",
        fill="black",
        font=font,
    )
    if kind != "desktop":
        d.rectangle((0, 27, 300, H), fill=(236, 238, 242))
        for i, name in enumerate(("New Bot", "Chief of Staff", "Research")):
            d.text((30, 60 + 50 * i), name, fill="black", font=font)
        d.text((340, 50), "Grok Bot", fill="black", font=font)
        for i, line in enumerate(ANSWER if kind == "answer" else ()):
            d.text((340, 120 + 34 * i), line, fill="black", font=font)
        d.rounded_rectangle(BOX, 14, outline=(120, 120, 120), width=2, fill="white")
        d.text((350, 765), "Message Grok Bot", fill=(140, 140, 140), font=font)
    out = io.BytesIO()
    im.save(out, "JPEG", quality=85)
    return out.getvalue()


async def step(provider, kind: str, printed: list[str]):
    clock, ring, ks = SessionClock(), FrameRing(), KillSwitch()
    ring.push(Frame(picture(kind), W, H, clock.now(), display=DisplayGeometry(1, 0, 0, W, H, 1.0)))
    brain = Brain(
        provider=provider,
        decider=None,
        ring=ring,
        executor=Executor(DryRunBackend(), clock, ks),
        gate=SafetyGate(None, platform="macos"),
        clock=clock,
        killswitch=ks,
        config=BrainConfig(max_turns=1, dry_run=True, verify_done=False, platform="macos"),
        printer=lambda line: printed.append(str(line)),
    )
    brain.handed_over = True
    brain.hints.append(
        PLANNER_REPORTS + ' "Grok Bot" is an app on this Mac, not a website: start with open "Grok Bot".'
    )
    if kind != "desktop":
        brain.confirmed.append('open "Grok Bot"')
    result = await brain.run(JOB)
    return [t.command for t in result.timings], result


def judge(kind: str, lines: list[str]) -> str:
    """ "" when the lines make sense for that picture, else what is missing."""
    verbs = [line.split()[0] for line in lines]
    if kind == "desktop":
        opened = any("Grok Bot" in line and v in ("open", "type") for v, line in zip(verbs, lines))  # or by Spotlight
        return "" if opened else "Grok Bot was not opened"
    if verbs.count("type") > 1:
        return "more than one message without a look at the answer"
    return "" if "type" in verbs or "click" in verbs else "nothing was clicked or typed"


async def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--url", default="http://127.0.0.1:18102/v1")
    ap.add_argument("--model", default="glimmer_1_5")
    ap.add_argument("--rounds", type=int, default=2)
    args = ap.parse_args()
    cfg = Config()
    cfg.base_urls["local-planner"] = args.url
    out: list[str] = [f"{args.model} at {args.url}"]
    good = asked = 0
    for _ in range(args.rounds):
        for kind in ("desktop", "empty chat", "answer"):
            provider = create(args.model, cfg, vendor="local-planner")
            printed: list[str] = []
            asked += 1
            try:
                lines, result = await step(provider, kind.replace("empty chat", "chat"), printed)
                wrong = judge(kind, lines) or ""
                if result.status == "error":
                    wrong = f"error: {result.error}"
            except Exception as exc:
                lines, wrong = [], f"{type(exc).__name__}: {exc}"
            good += not wrong
            out.append(f"\n[{'ok' if not wrong else 'NO'}] {kind}{': ' + wrong if wrong else ''}")
            out += [f"     {line}" for line in lines]
            out.append(f"     ({provider.reply_shape or 'no reply'})")
            if wrong:
                out += [f"     | {line[:300]}" for line in printed]
            print("\n".join(out[-(len(lines) + 2 + (len(printed) if wrong else 0)) :]), flush=True)
    frame = Frame(picture("answer"), W, H, 0.0)
    font = ImageFont.load_default(20)
    line = ANSWER[2]
    for words, there in (("power cuts", True), ("shortages of fuel", True), ("solar panels", False)):
        look = pointing.Look(create(args.model, cfg, vendor="local-planner"), frame)
        try:
            got = await look.find(f"Where is {words} written on this page?")
        except Exception as exc:
            got = []
            out.append(f"     {type(exc).__name__}: {str(exc)[:200]}")
            print(out[-1], flush=True)
            there = True
        x = 340 + font.getlength(line[: line.find(words)]) if there else 0
        want = (x, 120 + 34 * 2 + 5, font.getlength(words), 19)
        off = max(abs(a - b) for a, b in zip(got[0][1], want)) if got and there else None
        right = (off is not None and off <= 14) if there else not got
        asked, good = asked + 1, good + right
        out.append(
            f"\n[{'ok' if right else 'NO'}] where is {words!r}: {got or 'not there'}{f', {off:.0f} px off at most' if off is not None else ''}"
        )
        print(out[-1], flush=True)
        out += [f"     | {r[:200]}" for r in look.replies]
    two = "Ask ChatGPT in a new chat about the situation in Cuba and its details, then open a drawing app and draw out what you got."
    for job, want in ((two, 2), (JOB, 0)):
        got = await parts.split(create(args.model, cfg, vendor="local-planner"), job)
        asked, good = asked + 1, good + (len(got) == want)
        out.append(f"\n[{'ok' if len(got) == want else 'NO'}] split into {len(got) or 1}: {job[:70]}...")
        out += [f"     {i + 1}. {part}" for i, part in enumerate(got)]
        print("\n".join(out[-(len(got) + 1) :]), flush=True)
    out.append(f"\n{good} of {asked} checks passed.")
    print(out[-1])
    try:
        (ROOT / ".scratch").mkdir(exist_ok=True)
        (ROOT / ".scratch" / "probe_planner.txt").write_text("\n".join(out) + "\n", "utf-8")
        print("Kept in .scratch/probe_planner.txt")
    except OSError:
        pass
    return 0 if good == asked else 1


if __name__ == "__main__":
    raise SystemExit(asyncio.run(main()))
