"""What the harness learned by doing: short lessons, each with a record of how
often following it went well.

A lesson is told to the model only for a request it fits, best record first.
Every request that ends updates the record of the lessons it was told, so a
lesson that keeps going wrong is retired by itself, and one you remove stays
removed: the same thing is not learned a second time.

    kind   way    these steps worked for this request
           fix    these worked after others did not
           miss   these did not work
           rule   something you said ("next time ..."): never retired
    state  on | off (you switched it off) | retired (its record is bad)
           | skill (it became a skill) | removed (kept only to not learn it again)
"""

from __future__ import annotations

import hashlib
import re
import time
from pathlib import Path

from .store import app_key, locked, read_json, stamp, words, write_json

MAX_LESSONS = 600
TEXT_MAX = 320
TOLD = 5
RULES_TOLD = 12
NEAR = 0.34


def _norm(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", str(text).lower()).strip()


def key_of(app: str, kind: str, ask: str, what: str) -> str:
    """The same lesson learned again has the same key, however often it was
    counted and whatever the exact wording around it."""
    kind = "way" if kind == "fix" else kind
    raw = "|".join((app_key(app), kind, " ".join(sorted(set(words(ask)))), _norm(what)))
    return hashlib.sha256(raw.encode()).hexdigest()[:12]


def score(n: dict) -> float:
    won, lost = float(n.get("wins", 0)), float(n.get("losses", 0))
    return (won + 1) / (won + lost + 2)


def near(a: str, b: str) -> float:
    x, y = set(words(a)), set(words(b))
    return len(x & y) / len(x | y) if x and y else 0.0


class Lessons:
    def __init__(self, folder: Path):
        self.folder = folder
        self.path = folder / "lessons.json"
        self._seen: tuple | None = None
        self._rows: list[dict] = []

    # ------------------------------------------------------------------ read
    def all(self) -> list[dict]:
        mark = stamp(self.path)
        if mark != self._seen:
            rows = read_json(self.path, {}).get("lessons")
            self._rows = [
                r
                for r in (rows if isinstance(rows, list) else [])
                if isinstance(r, dict) and r.get("id") and r.get("text")
            ]
            self._seen = mark
        return self._rows

    def get(self, id_: str) -> dict | None:
        return next((r for r in self.all() if r["id"] == id_), None)

    def told(self, app: str | None, request: str) -> list[dict]:
        """The lessons for this request: your rules for this app or any app,
        then what was learned here for a request like it, best record first."""
        here = app_key(app)
        rules, learned = [], []
        for r in self.all():
            if r.get("state", "on") != "on" or app_key(r.get("app")) not in ("", here):
                continue
            if r.get("kind") == "rule":
                fits = near(r.get("ask", ""), request) if r.get("ask") else 1.0
                if fits >= NEAR:
                    rules.append((fits, float(r.get("t", 0)), r))
            elif (fits := near(r.get("ask", ""), request)) >= NEAR:
                learned.append((fits * score(r), float(r.get("t", 0)), r))
        rules.sort(key=lambda x: x[:2], reverse=True)
        learned.sort(key=lambda x: x[:2], reverse=True)
        return [r for *_, r in rules[:RULES_TOLD]] + [r for *_, r in learned[:TOLD]]

    # ----------------------------------------------------------------- write
    def _change(self, fn):
        with locked(self.folder):
            self._seen = None
            rows = [dict(r) for r in self.all()]
            out = fn(rows)
            if len(rows) > MAX_LESSONS:
                # The least useful go first: never yours, never a removal.
                keep = {"rule"}
                rows.sort(
                    key=lambda r: (
                        r.get("kind") in keep or r.get("state") in ("removed", "off"),
                        score(r),
                        float(r.get("t", 0)),
                    ),
                    reverse=True,
                )
                del rows[MAX_LESSONS:]
            write_json(self.path, {"version": 1, "lessons": rows})
            self._seen = None
            return out

    def learn(
        self,
        *,
        app: str,
        ask: str,
        kind: str,
        text: str,
        what: str = "",
        source: str = "auto",
        now: float | None = None,
    ) -> dict | None:
        """Keep a lesson, or count it once more. None when you removed or
        switched off this very lesson before."""
        text = " ".join(str(text).split())[:TEXT_MAX]
        if not text:
            return None
        ident = key_of(app, kind, ask, what or text)
        t = time.time() if now is None else now

        def change(rows):
            old = next((r for r in rows if r["id"] == ident), None)
            if old is not None:
                if old.get("state") in ("removed", "off") and source != "you":
                    return None
                if old.get("state") == "skill":
                    return dict(old)
                if source == "you":
                    old["state"] = "on"
                if old.get("state") == "retired" and kind in ("way", "fix"):
                    old.update(state="on", losses=0)  # it works again
                old["t"] = t
                if kind in ("way", "fix"):
                    old["wins"] = int(old.get("wins", 0)) + 1
                return dict(old)
            row = {
                "id": ident,
                "app": " ".join(str(app or "").split())[:80],
                "ask": " ".join(str(ask).split())[:160],
                "kind": kind,
                "text": text,
                "what": what[:600],
                "source": source,
                "state": "on",
                "wins": 1 if kind in ("way", "fix") and source != "model" else 0,
                "losses": 0,
                "t": t,
            }
            if kind in ("way", "fix") and source != "model":
                # It works now: that the same request failed before is out of date.
                rows[:] = [
                    r
                    for r in rows
                    if not (
                        r.get("kind") == "miss"
                        and r.get("source") == "auto"
                        and r.get("state") == "on"
                        and app_key(r.get("app")) == app_key(app)
                        and _norm(r.get("ask", "")) == _norm(ask)
                    )
                ]
            rows.append(row)
            return dict(row)

        return self._change(change)

    def credit(self, ids, good: bool, *, undo: bool = False) -> list[str]:
        """The request these lessons were told for ended well or not. Returns
        the ids retired for it."""
        ids = set(ids)
        if not ids:
            return []
        step = -1 if undo else 1

        def change(rows):
            out = []
            for r in rows:
                if r["id"] not in ids or r.get("state") in ("removed", "off"):
                    continue
                if not good and r.get("kind") in ("miss", "rule"):
                    continue  # a warning is not wrong because the request failed anyway
                k = "wins" if good else "losses"
                r[k] = max(0, int(r.get(k, 0)) + step)
                if not good and undo and r.get("state") == "retired":
                    r["state"] = "on"
                elif not good and not undo and int(r["losses"]) >= 2 and score(r) < 0.45 and r.get("state") == "on":
                    r["state"] = "retired"
                    out.append(r["id"])
            return out

        return self._change(change)

    def set_state(self, id_: str, state: str) -> bool:
        def change(rows):
            for r in rows:
                if r["id"] == id_:
                    r["state"] = state
                    if state == "on" and int(r.get("losses", 0)) > int(r.get("wins", 0)):
                        r["losses"] = 0  # you brought it back: it starts over
                    return True
            return False

        return self._change(change)

    def edit(self, id_: str, text: str) -> bool:
        text = " ".join(str(text).split())[:TEXT_MAX]
        if not text:
            return False

        def change(rows):
            for r in rows:
                if r["id"] == id_:
                    r.update(text=text, source="you")
                    return True
            return False

        return self._change(change)

    def undo_new(self, id_: str) -> None:
        """Take back what one request taught: gone if only that request said it."""

        def change(rows):
            for i, r in enumerate(rows):
                if r["id"] == id_ and r.get("source") != "you":
                    r["wins"] = max(0, int(r.get("wins", 0)) - 1)
                    r["losses"] = int(r.get("losses", 0)) + 1
                    if r["wins"] == 0 and r.get("state") == "on":
                        del rows[i]
                    return

        self._change(change)

    def forget(self, app: str | None = None) -> int:
        """Remove what was learned by itself about `app`, or everything it
        learned by itself. Rules you gave go only with their app."""

        def change(rows):
            n = 0
            for r in rows:
                if r.get("state") == "removed":
                    continue
                if (app is None and r.get("kind") != "rule") or (
                    app is not None and app_key(r.get("app")) == app_key(app)
                ):
                    r["state"] = "removed"
                    n += 1
            return n

        return self._change(change)
