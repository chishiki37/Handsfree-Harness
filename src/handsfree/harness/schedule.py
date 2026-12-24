"""Jobs at set times: one file each in schedule/, like a skill's.

    ---
    name: morning-report
    when: weekdays 09:00
    start: ask            (or: alone)
    ---
    open Numbers and read me yesterday's total

`when` is `daily 18:30`, `weekdays 09:00`, `mon, thu 10:00` or `every 2
hours`, in this Mac's own time. A job starts only while the engine runs, the
app is connected and nothing else is being done. One that could not start
within LATE_S is missed, not made up for later: it would act on a screen its
time has nothing to do with. `start: ask` shows the usual question first.
"""

from __future__ import annotations

import re
import time
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path

from .skills import SkillError, parse, slug
from .store import locked, private_dir, read_json, read_text, write_json, write_text

DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
LATE_S = 3600
MIN_EVERY_H = 1
_TIME = r"(\d{1,2})(?::(\d{2}))?\s*(am|pm)?"
_EVERY = re.compile(r"^every\s+(?:(\d{1,3})\s+)?hours?$", re.I)
_AT = re.compile(rf"^(.+?)\s+(?:at\s+)?{_TIME}$", re.I)
_DAY = re.compile(r"\b(mon|tue|wed|thu|fri|sat|sun)[a-z]*\b", re.I)
SPOKEN = re.compile(
    r"^(?:(?:hey\s+)?handsfree[,:]?\s+)?(?:please\s+)?every\s+((?:\d{1,3}\s+)?hours?|(?:day|weekday|weekend|"
    rf"(?:mon|tues|wednes|thurs|fri|satur|sun)day)(?:\s*(?:,|and)\s*(?:mon|tues|wednes|thurs|fri|satur|sun)day)*\s+at\s+{_TIME})\s*,?\s+(.{{4,}})$",
    re.I | re.S,
)
# "Every Monday at 9 I have a stand-up" tells something, it asks for nothing.
_TELLS = re.compile(r"^(?:i|i'm|i've|my|we|there|it|he|she|they|the)\b", re.I)


@dataclass(frozen=True)
class When:
    days: tuple[int, ...] = ()
    hour: int = 0
    minute: int = 0
    every: int = 0  # hours; 0: at a time of day

    def after(self, t: float) -> float:
        """The first time later than `t`."""
        if self.every:
            return t + self.every * 3600
        day = datetime.fromtimestamp(t)
        for n in range(9):
            d = (day + timedelta(days=n)).replace(hour=self.hour, minute=self.minute, second=0, microsecond=0)
            if d.weekday() in self.days and d.timestamp() > t:
                return d.timestamp()
        raise AssertionError("a week has every day")

    def words(self) -> str:
        if self.every:
            return "every hour" if self.every == 1 else f"every {self.every} hours"
        which = {tuple(range(7)): "daily", tuple(range(5)): "weekdays", (5, 6): "weekends"}.get(
            self.days, ", ".join(DAYS[d] for d in self.days)
        )
        return f"{which} {self.hour:02d}:{self.minute:02d}"


def read_when(text: str) -> When:
    text = " ".join(str(text).split())
    if m := _EVERY.match(text):
        n = int(m.group(1) or 1)
        if not MIN_EVERY_H <= n <= 168:
            raise SkillError("every how many hours? from 1 to 168")
        return When(every=n)
    m = _AT.match(text)
    if m is None:
        raise SkillError(f"{text!r} is not a time I can read: write it like weekdays 09:00, or every 2 hours")
    which, hour, minute, half = m.group(1).lower(), int(m.group(2)), int(m.group(3) or 0), (m.group(4) or "").lower()
    if half:
        if not 1 <= hour <= 12:
            raise SkillError(f"there is no {hour} {half}")
        hour = hour % 12 + (12 if half == "pm" else 0)
    if hour > 23 or minute > 59:
        raise SkillError(f"there is no such time as {hour}:{minute:02d}")
    if re.search(r"\bweekdays?\b", which):
        days = tuple(range(5))
    elif re.search(r"\bweekends?\b", which):
        days = (5, 6)
    elif re.search(r"\b(?:daily|day)\b", which):
        days = tuple(range(7))
    else:
        days = tuple(sorted({DAYS.index(d.lower()) for d in _DAY.findall(which)}))
    if not days:
        raise SkillError(f"which days? {which!r} names none")
    return When(days, hour, minute)


@dataclass
class Job:
    name: str
    when: When | None
    request: str
    alone: bool = False
    enabled: bool = True
    last: float = 0.0
    result: str = ""
    due: float = 0.0
    problem: str = ""


class Schedule:
    def __init__(self, root: Path):
        self.folder = root / "schedule"
        self.state_path = root / "learned" / "schedule.json"

    def _state(self) -> dict:
        return read_json(self.state_path, {})

    def set(self, name: str, **to) -> None:
        with locked(self.state_path.parent):
            state = self._state()
            state[name] = {**(state.get(name) or {}), **to}
            write_json(self.state_path, state)

    def all(self, now: float | None = None) -> list[Job]:
        now = time.time() if now is None else now
        state, out = self._state(), []
        try:
            paths = sorted(p for p in self.folder.glob("*.md") if not p.name.startswith("."))
        except OSError:
            paths = []
        for path in paths:
            meta, body = parse(read_text(path))
            s = state.get(path.stem) if isinstance(state.get(path.stem), dict) else {}
            job = Job(path.stem, None, body[:2000], alone=str(meta.get("start", "")).lower() == "alone")
            job.enabled = s.get("enabled", True) is not False
            job.last, job.result = float(s.get("last", 0) or 0), str(s.get("result", ""))
            try:
                job.when = read_when(str(meta.get("when", "")))
                if not body:
                    raise SkillError("it does not say what to do")
            except SkillError as exc:
                job.problem = str(exc)
            else:
                words = job.when.words()
                if s.get("when") != words or not s.get("due"):
                    # New, or its time was edited: it counts from now.
                    job.due = job.when.after(now)
                    self.set(path.stem, when=words, due=job.due)
                else:
                    job.due = float(s["due"])
            out.append(job)
        return out

    def save(self, name: str, when: str, request: str, alone: bool = False, *, new: bool = False) -> Job:
        name = slug(name or request)[:48].strip("-")
        if not name:
            raise SkillError("a job needs a name with letters or numbers in it")
        request = str(request).strip()
        if not request or len(request) > 2000:
            raise SkillError("write what it should do, in at most 2000 characters")
        words = read_when(when).words()
        path = self.folder / f"{name}.md"
        if new and path.exists():
            raise SkillError(f"there is already a job called {name}")
        write_text(path, f"---\nname: {name}\nwhen: {words}\nstart: {'alone' if alone else 'ask'}\n---\n\n{request}\n")
        return next(j for j in self.all() if j.name == name)

    def remove(self, name: str, trash: Path) -> bool:
        path = self.folder / f"{slug(name)}.md"
        if not path.is_file():
            return False
        private_dir(trash)
        path.replace(trash / f"{path.stem}-{time.time_ns()}.md")
        with locked(self.state_path.parent):
            state = self._state()
            state.pop(path.stem, None)
            write_json(self.state_path, state)
        return True

    def ready(self, now: float | None = None) -> Job | None:
        """The job to start now. Ones too late to start are marked missed."""
        now = time.time() if now is None else now
        found = None
        for job in sorted(self.all(now), key=lambda j: j.due):
            if job.problem or job.due > now:
                continue
            if not job.enabled or now - job.due > LATE_S:
                self.set(job.name, due=job.when.after(now), **({"result": "missed"} if job.enabled else {}))
            elif found is None:
                found = job
        return found

    def started(self, job: Job, result: str, now: float | None = None) -> None:
        now = time.time() if now is None else now
        self.set(job.name, last=now, result=result, due=job.when.after(now))


def spoken(text: str) -> tuple[str, str] | None:
    """("weekdays 9:00", "open my calendar") for "every weekday at 9, open my calendar"."""
    m = SPOKEN.match(" ".join(str(text).split()))
    if m is None or _TELLS.match(m.group(5)):
        return None
    which = m.group(1)
    return (f"every {which}" if "hour" in which.lower() else which), m.group(5).strip().rstrip(".")
