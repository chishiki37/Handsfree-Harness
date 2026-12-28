"""What is kept of one meeting. Text and pictures of shared slides, never sound.

    data_dir/meetings/2026-12-25 1430 Weekly sync/
        transcript.jsonl   one row per thing said, added as it is said
        transcript.md      the same to read, written when the meeting ends
        notes.md           summary, decisions, actions, open questions
        slides/14-32-05.jpg
        meeting.json       when, where, who was asked for

Owner-only files. A row is never rewritten: a name found later, or an echo
found out, is a second row with the same id, so a crash loses nothing.
"""

from __future__ import annotations

import datetime
import json
import os
import re
from pathlib import Path
from typing import Any

from ..harness.store import private_dir, write_json, write_text
from ..redact import redact

UNKNOWN = "Someone"
THIS_MAC = "This Mac"  # in the room: what the computer played


def _name(title: str) -> str:
    """A title as part of a folder name: nothing a path could be made of."""
    clean = re.sub(r"[^\w .,()\-]+", " ", title, flags=re.UNICODE).strip(" .")
    return " ".join(clean.split())[:60].strip(" .") or "Meeting"


class Record:
    def __init__(self, data_dir: str | Path, title: str, app: str, *, now: float):
        self.title, self.app, self.started = " ".join(title.split())[:120] or "Meeting", app, now
        at = datetime.datetime.fromtimestamp(now)
        base = private_dir(Path(data_dir).expanduser() / "meetings")
        stem = f"{at:%Y-%m-%d %H%M} {_name(title)}"
        self.folder = base / stem
        n = 2
        while self.folder.exists():
            self.folder, n = base / f"{stem} ({n})", n + 1
        private_dir(self.folder)
        self.rows: list[dict[str, Any]] = []
        self.slides = 0
        self._meta(None)

    def _meta(self, ended: float | None) -> None:
        write_json(
            self.folder / "meeting.json",
            {"title": self.title, "app": self.app, "started": self.started, "ended": ended},
        )

    def _append(self, row: dict[str, Any]) -> None:
        path = self.folder / "transcript.jsonl"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False) + "\n")

    # ------------------------------------------------------------ rows
    def say(self, start: float, end: float, side: str, who: str, text: str) -> dict[str, Any]:
        """side: "me" (this Mac's microphone), "them" (the meeting, or what this Mac plays) or "handsfree"."""
        row = {
            "id": len(self.rows) + 1,
            "start": round(start, 2),
            "end": round(end, 2),
            "side": side,
            "who": who,
            "text": redact(text),
        }
        self.rows.append(row)
        self._append(row)
        return row

    def named(self, row: dict[str, Any], who: str) -> None:
        row["who"] = who
        self._append({"id": row["id"], "who": who})

    def drop(self, row: dict[str, Any]) -> None:
        """The same words heard twice (the speakers, through the microphone)."""
        row["dropped"] = True
        self._append({"id": row["id"], "dropped": True})

    def said(self, since: int = 0) -> list[dict[str, Any]]:
        """In the order spoken; `since`: only rows after this id."""
        return sorted(
            (r for r in self.rows if not r.get("dropped") and r["id"] > since), key=lambda r: (r["start"], r["id"])
        )

    @staticmethod
    def line(row: dict[str, Any]) -> str:
        at = datetime.datetime.fromtimestamp(row["start"])
        return f"[{at:%H:%M:%S}] {row['who']}: {row['text']}"

    def slide(self, jpeg: bytes, at: float) -> Path:
        folder = private_dir(self.folder / "slides")
        path = folder / f"{datetime.datetime.fromtimestamp(at):%H-%M-%S}.jpg"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(jpeg)
        self.slides += 1
        return path

    # ------------------------------------------------------------ the end
    def finish(self, notes: str, *, now: float) -> None:
        when = datetime.datetime.fromtimestamp(self.started)
        head = f"# {self.title}\n\n{when:%A, %d %B %Y, %H:%M} to {datetime.datetime.fromtimestamp(now):%H:%M}, {self.app}\n\n"
        lines = "\n\n".join(self.line(r) for r in self.said()) or "Nothing was heard."
        write_text(self.folder / "transcript.md", head + lines + "\n")
        write_text(self.folder / "notes.md", head + (notes.strip() or "No notes were written.") + "\n")
        self._meta(now)
