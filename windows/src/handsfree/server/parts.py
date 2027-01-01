"""A long job that a Live model handed over, done one part after the other.

The planner sees its last 40 lines and no more. Asked to talk to ChatGPT and
then to draw what came of it, it read the answer with 60 presses of Page Down,
forgot that it had asked, opened a new chat and asked again; it then failed to
draw 36 times, forgot the chat as well, and began a third one (30 December
2026). So the job is split up first. Each part gets a planner of its own, is
told what the parts before it found out, and once it is done it is not gone
back to. A part ends after PART_TURNS turns that got it no further.
"""

from __future__ import annotations

import asyncio
import re

from ..providers.base import Message

MAX_PARTS = 4
PART_TURNS = 40
SPLIT_S = 30.0
SPLIT = """Split a job on a Mac into its parts, in the order they are done.
- One part for each app or website that is worked in. A whole conversation with one app or bot, with all its questions, is ONE part.
- Opening an app, starting a chat, clicking, waiting and reading are never parts of their own.
- Telling the user the result is not a part. A job in one app is one part.
- Say in each part what to do, in which app, and what must be found out or made. Keep the user's names and wishes.
- If the job says that some of it is done, leave that out.
Write nothing but the parts, at most four, each on a line of its own that begins with PART:

Job: """

_PART = re.compile(r"PART\s*\d*\s*:\s*(.+?)(?=PART\s*\d*\s*:|\n|$)", re.S)


async def split(provider, job: str) -> list[str]:
    """The parts of `job`; [] when it is one, or could not be split."""
    out: list[str] = []
    try:
        async with asyncio.timeout(SPLIT_S):
            async for chunk in provider.stream([Message("user", SPLIT + job[:4000])], images=[], max_tokens=500):
                out.append(chunk)
    except asyncio.CancelledError:
        raise
    except Exception:
        return []
    parts = [" ".join(p.split())[:600] for p in _PART.findall("".join(out))]
    parts = [p for p in parts if len(p) > 8]
    return parts if 2 <= len(parts) <= MAX_PARTS else []


BROKEN_OFF = "\n(This job was broken off"


def broken_off(title: str) -> str:
    """What the job's text says of where it was broken off."""
    at = title.find(BROKEN_OFF)
    return title[at:] if at >= 0 else ""


def told(job: str, parts: list[str], n: int, found: list[str], added: list[str]) -> str:
    """What the planner of part `n` (from 0) is asked to do."""
    lines = [parts[n], f"(This is part {n + 1} of {len(parts)} of a job. Do only this part."]
    if found:
        lines.append(
            "Done already, never to be done again: "
            + " ".join(f"[{i + 1}] {p[:200]} RESULT: {r}" for i, (p, r) in enumerate(zip(parts, found)))
        )
    if n + 1 < len(parts):
        lines.append(
            "Somebody else does the next part and sees only what you write in done: put everything there that was found "
            f"out, in up to ten sentences. The next part is: {parts[n + 1][:200]}"
        )
    if added:
        lines.append("The user added: " + " | ".join(added)[-600:])
    lines.append(f"The whole job, to know what it is for: {job.split(BROKEN_OFF)[0][:1200]})")
    return "\n".join(lines)


def account(parts: list[str], found: list[str]) -> str:
    """What is said of the parts that were done when a later one was not."""
    return "" if not found else " ".join(f"Part {i + 1} is done: {r}" for i, r in enumerate(found))
