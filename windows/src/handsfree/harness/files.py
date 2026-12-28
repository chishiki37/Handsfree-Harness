"""The supporting files, to look at, change and find in Explorer from the
control page. Only what is in the harness folder, and the settings file.

A path from the page is a name in the harness folder, never a place: one that
leads anywhere else (`..`, a link out of it) is refused. A file that has to
be readable to a program (JSON, TOML) is checked before it is saved, and one
that changed since it was opened is not written over.
"""

from __future__ import annotations

import asyncio
import hashlib
import json
import os
import subprocess
import sys
import tomllib
from pathlib import Path

from .store import locked, write_text
from .tools import ToolError

SETTINGS = "config.toml"  # kept in ~/.config, listed with the rest
MAX_FILES = 600
MAX_EDIT = 300_000
# Made and read by the running engine: nothing in them for a person, and
# page.json holds the key to this page.
HIDDEN = {"page.json", ".DS_Store"}
# What saving can allow: a program to run, or a check to be skipped.
GUARDED = {"mcp.json", SETTINGS}


def guarded(name: str) -> bool:
    return name in GUARDED or name.startswith("schedule/")


ABOUT = {
    "AGENTS.md": "Your standing rules, read with every request",
    "SOUL.md": "How it talks and behaves with you",
    "USER.md": "Who you are",
    "MEMORY.md": "Facts and preferences",
    "learned/suggestions.json": "What it suggested, and what you said",
    "learned/review.json": "What came of its last look back",
    "learned/schedule.json": "When each job runs next",
    "mcp.json": "Connected servers and commands, with any keys you gave them",
    SETTINGS: "Handsfree's own settings. Read when the engine starts",
    "app-notes.json": "Notes for one app, from Settings > Privacy",
    "memory.json": "Recent tasks and preferences the app keeps",
    "live/notes.md": "Running notes on the Live conversation",
    "live/topic.json": "When the topic now began",
    "learned/lessons.json": "Every lesson and its record",
    "learned/skills.json": "Which skills are on, and how they did",
    "learned/settings.json": "The switches under Learned",
    "learned/journal.jsonl": "One line per request",
    "learned/tools.json": "The tools each server had last time",
    "learned/menus.json": "Menu commands and shortcuts of your apps",
    "learned/notebook.json": "Notes from the original Handsfree, already brought over",
    "learned/examples.jsonl": "Requests kept for testing and training",
}


def settings_path() -> Path:
    from ..config import CONFIG_PATHS

    return CONFIG_PATHS[0]


def locate(h, name: str) -> Path:
    """Where `name` is. ToolError when it is not one of the harness's files."""
    if name == SETTINGS:
        return settings_path()
    parts = Path(name).parts
    if not name or "\x00" in name or Path(name).is_absolute() or ".." in parts:
        raise ToolError("that is not a file of the harness")
    path = h.root / name
    if not path.resolve().is_relative_to(h.root.resolve()):
        raise ToolError("that is a link to a file outside the harness folder: open it in Explorer")
    if any(p.startswith(".") for p in parts) or parts[-1] in HIDDEN or path.suffix == ".sock":
        raise ToolError("that file belongs to the running engine")
    return path


def _group(name: str) -> str:
    top = name.split("/", 1)[0]
    return {
        "skills": "Skills",
        "schedule": "Schedule",
        "log": "Daily log",
        "learned": "What it learned",
        "logs": "Tool logs",
        "live": "Live conversation",
        "trash": "Trash",
    }.get(top, "Main files")


def listing(h) -> list[dict]:
    out = [{"name": SETTINGS, "group": "Main files", "size": _size(settings_path()), "about": ABOUT[SETTINGS]}]
    for path in sorted(h.root.rglob("*")):
        if len(out) >= MAX_FILES:
            break
        name = path.relative_to(h.root).as_posix()
        try:
            if path.is_file() and locate(h, name):
                out.append({"name": name, "group": _group(name), "size": _size(path), "about": ABOUT.get(name, "")})
        except (ToolError, OSError):
            continue
    return out


def _size(path: Path) -> int:
    try:
        return path.stat().st_size
    except OSError:
        return 0


def _mark(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()[:16]


def read(h, name: str) -> dict:
    """Its text, or why it cannot be edited here. `mark` goes back with a save."""
    path = locate(h, name)
    try:
        size = path.stat().st_size
        data = path.read_bytes() if size <= MAX_EDIT else b""
    except FileNotFoundError:
        if name != SETTINGS:
            raise ToolError("that file is no longer there") from None
        size, data = 0, b""
    out = {"name": name, "path": str(path), "about": ABOUT.get(name, ""), "text": "", "why": "", "mark": _mark(data)}
    if size > MAX_EDIT:
        # The end is what is new in a journal or a log.
        with path.open("rb") as f:
            f.seek(size - MAX_EDIT // 3)
            out["text"] = f.read().decode("utf-8", "replace").split("\n", 1)[-1]
        out["why"] = "Too large to edit here. This is the end of it."
        return out
    try:
        out["text"] = data.decode("utf-8")
        if "\x00" in out["text"]:
            raise ValueError
    except ValueError:
        out.update(text="", why="Not a text file. Open it from Explorer.")
    return out


def check(name: str, text: str) -> None:
    """ToolError when a program could no longer read the file."""
    try:
        if name.endswith(".json"):
            json.loads(text)
        elif name.endswith(".jsonl"):
            for line in text.splitlines():
                if line.strip():
                    json.loads(line)
        elif name.endswith(".toml"):
            tomllib.loads(text)
    except ValueError as exc:
        raise ToolError(f"not saved, {name} would be broken: {exc}") from None


def save(h, name: str, text: str, mark: str) -> None:
    path = locate(h, name)
    if len(text.encode()) > MAX_EDIT:
        raise ToolError("that is too large to save here")
    check(name, text)
    learned = name.startswith("learned/")
    with locked(h.learned if learned else h.root):
        now = read(h, name)
        if now["why"]:
            raise ToolError(now["why"])
        if now["mark"] != mark:
            raise ToolError("not saved: this file changed since you opened it. Copy your text, then open it again")
        write_text(path, text)


def create(h, name: str) -> None:
    """A new empty file beside a skill's SKILL.md."""
    path, parts = locate(h, name), Path(name).parts
    if len(parts) < 3 or parts[0] != "skills" or not (h.skills.folder / parts[1]).is_dir():
        raise ToolError("a new file goes in a skill's folder")
    if path.exists():
        raise ToolError(f"there is already a {name}")
    write_text(path, "{}\n" if path.suffix == ".json" else "")


async def reveal(h, name: str) -> None:
    """Show it in Explorer; "" is the folder itself."""
    path = locate(h, name) if name else h.root
    await show(path if path.exists() else path.parent)


async def show(path: Path) -> None:
    if sys.platform == "win32":
        # Selected in its folder, never opened. No path on Windows has a quote
        # in it. Explorer answers 1 when it worked, so its answer says nothing.
        windows = os.environ.get("SystemRoot", r"C:\Windows")
        subprocess.Popen(f'"{windows}\\explorer.exe" /select,"{path}"')
        return
    if sys.platform != "darwin":
        raise ToolError(f"there is no window to show it in here. It is at {path}")
    # Selected in its folder, never opened: `open` alone would run some files.
    proc = await asyncio.create_subprocess_exec("/usr/bin/open", "-R", str(path))
    if await proc.wait() != 0:
        raise ToolError(f"Finder did not open. It is at {path}")
