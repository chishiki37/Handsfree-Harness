"""Skills: folders with a SKILL.md, the format other harnesses use, so a skill
written for one of them can be dropped in here.

    skills/<name>/SKILL.md
        ---
        name: send-weekly-update
        description: How to send the Friday update. Use when asked for the weekly update.
        apps: [Mail, Numbers]     (optional: told when one of them is in front)
        ---
        1. open "Numbers" ...

Every skill's name and description are told to the model; the text itself only
when the request fits it, or when the model asks for it. Skills are
instructions, never programs: a script in the folder is not run (connect a
tool for that, tools.py).

`source: learned` marks a skill the harness wrote itself from a way that kept
working. Those can be edited, switched off or removed like any other.
`source: shown` marks one the user showed by doing it once (watch.py): it is
theirs, so it is never rewritten, tidied away or switched off by itself.
"""

from __future__ import annotations

import re
import shutil
import tempfile
import time
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

from .store import app_key, locked, private_dir, read_json, read_text, stamp, words, write_json, write_text

FILE = "SKILL.md"
MAX_BODY = 12_000
MAX_DESCRIPTION = 1024
MAX_IMPORT_FILES = 200
MAX_IMPORT_BYTES = 10_000_000
_NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
_KEY = re.compile(r"^([A-Za-z][\w-]*):(?:\s+(.*)|\s*)$")


class SkillError(ValueError):
    """A skill that cannot be saved or read, said in plain words."""


def slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", str(text).lower()).strip("-")[:64].strip("-")


def _scalar(text: str) -> str:
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
        text = text[1:-1].replace('\\"', '"').replace("''", "'")
    return text


def _items(text: str) -> list[str]:
    text = text.strip()
    if text.startswith("[") and text.endswith("]"):
        text = text[1:-1]
    return [s for s in (_scalar(p) for p in text.split(",")) if s]


def parse(text: str) -> tuple[dict, str]:
    """(front matter, body). The part of YAML skills use: `key: value`, quoted
    values, [a, b] and dashed lists, and folded or literal blocks."""
    lines = text.replace("\r\n", "\n").lstrip("\ufeff").split("\n")
    if not lines or lines[0].strip() != "---":
        return {}, text.strip()
    try:
        end = next(i for i, l in enumerate(lines[1:], 1) if l.strip() == "---")
    except StopIteration:
        return {}, text.strip()
    meta: dict = {}
    key = None
    for line in lines[1:end]:
        m = _KEY.match(line)
        if m:
            key, value = m.group(1).lower(), (m.group(2) or "").strip()
            meta[key] = "" if re.fullmatch(r"[|>][+-]?", value) else value
        elif key and line.strip().startswith("- "):
            got = meta.get(key)
            meta[key] = [*(got if isinstance(got, list) else []), _scalar(line.strip()[2:])]
        elif key and line.strip() and isinstance(meta.get(key), str):
            meta[key] = f"{meta[key]} {line.strip()}".strip()
    return {k: _scalar(v) if isinstance(v, str) else v for k, v in meta.items()}, "\n".join(lines[end + 1 :]).strip()


@dataclass
class Skill:
    name: str
    description: str
    body: str
    apps: list[str] = field(default_factory=list)
    learned: bool = False
    shown: bool = False  # the user did it once, and this is what was seen
    enabled: bool = True
    uses: int = 0
    wins: int = 0
    losses: int = 0
    used: float = 0.0  # when it was last told
    pinned: bool = False  # you keep it: never tidied away or rewritten
    files: list[str] = field(default_factory=list)
    problem: str = ""

    def fits(self, app: str | None, request: str) -> float:
        """How sure it is that this request is what the skill is for, 0 to 1."""
        want = set(words(request))
        if not want:
            return 0.0
        name = set(words(self.name.replace("-", " ")))
        about = name | set(words(self.description))
        here = bool(self.apps) and app_key(app) in {app_key(a) for a in self.apps}
        if self.apps and not here and not want & {w for a in self.apps for w in words(a)}:
            return 0.0  # for other apps, and the request does not name one
        if name and name <= want:
            return 1.0
        share = len(want & about) / len(want)
        if len(want & about) < 2 and not (here and want & name):
            return 0.0
        return share + (0.2 if here else 0.0)


FIT = 0.6


class Skills:
    def __init__(self, root: Path):
        self.folder = root / "skills"
        self.trash = root / "trash"
        self.state_path = root / "learned" / "skills.json"
        self._cache: dict[str, tuple[tuple, Skill]] = {}

    # ------------------------------------------------------------------ read
    def _state(self) -> dict:
        return read_json(self.state_path, {})

    def all(self) -> list[Skill]:
        state = self._state()
        out = []
        try:
            folders = sorted(p for p in self.folder.iterdir() if p.is_dir() and not p.name.startswith("."))
        except OSError:
            folders = []
        for folder in folders:
            path = folder / FILE
            mark = stamp(path)
            if not mark:
                continue
            kept = self._cache.get(folder.name)
            if kept is None or kept[0] != mark:
                kept = self._cache[folder.name] = (mark, self._load(folder))
            skill = kept[1]
            skill.files = sorted(
                p.relative_to(folder).as_posix()
                for p in folder.rglob("*")
                if p.is_file() and p != path and not p.name.startswith(".")
            )[:50]
            s = state.get(folder.name) if isinstance(state.get(folder.name), dict) else {}
            skill.enabled = s.get("enabled", True) is not False and not skill.problem
            skill.uses, skill.wins, skill.losses = (int(s.get(k, 0) or 0) for k in ("uses", "wins", "losses"))
            skill.used, skill.pinned = float(s.get("used", 0) or 0), s.get("pinned") is True
            out.append(skill)
        return out

    def file(self, name: str) -> tuple[Skill, str]:
        """The skill, and the text of its SKILL.md ("weekly") or of another
        file in its folder ("weekly/refs/tone.md")."""
        first, _, rest = name.strip().strip("/").partition("/")
        skill = self.get(first)
        if skill is None or not skill.enabled:
            names = ", ".join(s.name for s in self.all() if s.enabled) or "there are none"
            raise SkillError(f"no skill called {first}. There are: {names}")
        if not rest or rest == FILE:
            more = f"\n\nOther files, read as {skill.name}/NAME: {', '.join(skill.files)}" if skill.files else ""
            return skill, skill.body + more
        if rest not in skill.files:
            raise SkillError(f"{skill.name} has no file {rest}. It has: {', '.join(skill.files) or 'only ' + FILE}")
        path = (self.folder / skill.name / rest).resolve()
        if not path.is_relative_to((self.folder / skill.name).resolve()):
            raise SkillError(f"{rest} is outside the skill's folder")
        text = read_text(path, MAX_BODY)
        if "\x00" in text or "\ufffd" in text:
            raise SkillError(f"{rest} is not a text file")
        return skill, text

    @staticmethod
    def _load(folder: Path) -> Skill:
        meta, body = parse(read_text(folder / FILE))
        about = meta.get("description", "")
        about = " ".join((about if isinstance(about, str) else " ".join(about)).split())[:MAX_DESCRIPTION]
        apps = meta.get("apps", [])
        problem = "" if about else "it has no description, so the model cannot tell when to use it"
        return Skill(
            folder.name,
            about,
            body[:MAX_BODY],
            apps=apps if isinstance(apps, list) else _items(apps),
            learned=meta.get("source") == "learned",
            shown=meta.get("source") == "shown",
            problem=problem if body else "it has no instructions",
        )

    def get(self, name: str) -> Skill | None:
        want = slug(name)
        return next((s for s in self.all() if s.name == want), None)

    def fitting(self, app: str | None, request: str, limit: int = 2) -> list[Skill]:
        got = [(s.fits(app, request), s) for s in self.all() if s.enabled]
        got = [(f, s) for f, s in got if f >= FIT]
        got.sort(key=lambda p: (-p[0], p[1].learned, p[1].name))
        return [s for _, s in got[:limit]]

    # ----------------------------------------------------------------- write
    def save(
        self,
        name: str,
        description: str,
        body: str,
        apps=(),
        *,
        learned: bool = False,
        shown: bool = False,
        new: bool = False,
    ) -> Skill:
        name = slug(name)
        if not _NAME.fullmatch(name):
            raise SkillError("a skill needs a name with letters or numbers in it")
        description = " ".join(str(description).split())
        if not description:
            raise SkillError("a skill needs a description: it is how the model knows when to use it")
        if len(description) > MAX_DESCRIPTION:
            raise SkillError(f"the description is over {MAX_DESCRIPTION} characters")
        body = str(body).strip()
        if not body:
            raise SkillError("a skill needs instructions")
        if len(body) > MAX_BODY:
            raise SkillError(f"the instructions are over {MAX_BODY} characters")
        apps = [" ".join(str(a).replace(",", " ").split()) for a in apps]
        quoted = '"' + description.replace('"', '\\"') + '"'
        head = [f"name: {name}", f"description: {quoted}"]
        if any(apps):
            head.append("apps: [" + ", ".join(a for a in apps if a) + "]")
        if learned:
            head.append("source: learned")
        elif shown:
            head.append("source: shown")
        path = self.folder / name / FILE
        if new and path.exists():
            raise SkillError(f"there is already a skill called {name}")
        write_text(path, "---\n" + "\n".join(head) + f"\n---\n\n{body}\n")
        return self.get(name)

    def add_from(self, source: str | Path) -> list[Skill]:
        """Copy skills in: a SKILL.md or other .md file, a skill's folder, a
        folder of skills, or a .zip / .skill package."""
        src = Path(source).expanduser()
        if not src.exists():
            raise SkillError(f"nothing found at {src}")
        if src.suffix.lower() in (".zip", ".skill"):
            with tempfile.TemporaryDirectory() as tmp:
                self._unpack(src, Path(tmp))
                return self._add_folder(Path(tmp), src.stem)
        if src.is_file():
            meta, body = parse(read_text(src))
            name = meta.get("name") or (src.parent.name if src.name == FILE else src.stem)
            apps = meta.get("apps", [])
            return [
                self.save(
                    str(name),
                    str(meta.get("description") or ""),
                    body,
                    apps if isinstance(apps, list) else _items(apps),
                    new=True,
                )
            ]
        return self._add_folder(src, src.name)

    @staticmethod
    def _unpack(src: Path, into: Path) -> None:
        try:
            with zipfile.ZipFile(src) as z:
                infos = [i for i in z.infolist() if not i.is_dir()]
                if len(infos) > MAX_IMPORT_FILES or sum(i.file_size for i in infos) > MAX_IMPORT_BYTES:
                    raise SkillError("that package is too large for a skill")
                for i in infos:
                    out = (into / i.filename).resolve()
                    if not out.is_relative_to(into.resolve()):
                        raise SkillError("that package has a file that would land outside its folder")
                    out.parent.mkdir(parents=True, exist_ok=True)
                    out.write_bytes(z.read(i))
        except zipfile.BadZipFile:
            raise SkillError("that is not a readable .zip or .skill file") from None

    def _add_folder(self, src: Path, name: str) -> list[Skill]:
        if (src / FILE).is_file():
            found = [(src, name)]
        else:
            found = [(p.parent, p.parent.name) for p in sorted(src.glob(f"*/{FILE}"))]
        if not found:
            raise SkillError(f"no {FILE} in {src}")
        out = []
        for folder, fallback in found:
            meta, body = parse(read_text(folder / FILE))
            key = slug(str(meta.get("name") or fallback))
            if not _NAME.fullmatch(key) or not meta.get("description") or not body:
                raise SkillError(f"{folder.name}: a {FILE} needs a name, a description and instructions")
            if (self.folder / key).exists():
                raise SkillError(f"there is already a skill called {key}")
            files = [p for p in folder.rglob("*") if p.is_file() and not p.is_symlink()]
            if len(files) > MAX_IMPORT_FILES or sum(p.stat().st_size for p in files) > MAX_IMPORT_BYTES:
                raise SkillError(f"{folder.name} is too large for a skill")
            out.append((key, folder, files))
        for key, folder, files in out:
            for p in files:
                to = self.folder / key / p.relative_to(folder)
                private_dir(to.parent)
                shutil.copyfile(p, to)
        return [s for s in self.all() if s.name in {k for k, _, _ in out}]

    def remove(self, name: str) -> bool:
        """Into trash/, so a slip can be undone by hand."""
        folder = self.folder / slug(name)
        if not slug(name) or not folder.is_dir():
            return False
        private_dir(self.trash)
        shutil.move(
            str(folder), str(self.trash / f"{folder.name}-{time.strftime('%Y%m%d-%H%M%S')}-{time.time_ns() % 1000}")
        )
        self._change(folder.name, None)
        return True

    def enable(self, name: str, on: bool) -> bool:
        if self.get(name) is None:
            return False
        self._change(slug(name), {"enabled": bool(on)})
        return True

    def pin(self, name: str, on: bool) -> bool:
        if self.get(name) is None:
            return False
        self._change(slug(name), {"pinned": bool(on), **({"enabled": True} if on else {})})
        return True

    def _change(self, name: str, to: dict | None) -> None:
        with locked(self.state_path.parent):
            state = self._state()
            if to is None:
                state.pop(name, None)
            else:
                state[name] = {**(state.get(name) or {}), **to}
            write_json(self.state_path, state)

    def credit(self, names, good: bool | None, *, undo: bool = False) -> list[str]:
        """A request these skills were told for ended well (True), badly
        (False) or neither (None: only a use). Returns learned skills that
        were switched off because they keep failing; yours are never touched."""
        names = [n for n in names if (self.folder / n).is_dir()]
        if not names:
            return []
        learned = {s.name for s in self.all() if s.learned}
        off, step = [], -1 if undo else 1
        with locked(self.state_path.parent):
            state = self._state()
            for n in names:
                s = state.setdefault(n, {})
                key = {True: "wins", False: "losses", None: "uses"}[good]
                s[key] = max(0, int(s.get(key, 0) or 0) + step)
                if key == "uses" and not undo:
                    s["used"] = time.time()
                lost, won = int(s.get("losses", 0) or 0), int(s.get("wins", 0) or 0)
                if good is False and not undo and n in learned and lost >= 2 and lost > won:
                    if s.get("enabled", True) is not False:
                        off.append(n)
                    s["enabled"] = False
            write_json(self.state_path, state)
        return off

    def failing(self, names) -> list[str]:
        """Skills the user showed that go wrong more than right, each told
        once. They are not switched off: showing it again replaces it."""
        shown = {s.name for s in self.all() if s.shown and s.losses >= 2 and s.losses > s.wins}
        out = []
        if not shown & set(names):
            return out
        with locked(self.state_path.parent):
            state = self._state()
            for n in names:
                if n in shown and state.get(n, {}).get("said_failing") is not True:
                    state.setdefault(n, {})["said_failing"] = True
                    out.append(n)
            write_json(self.state_path, state)
        return out
