"""Taking the harness to another Mac.

`make pack` puts everything that is yours in one file inside the project
folder: rules, memory, skills, lessons, tools, the schedule, the config and
the app's settings. Copy the folder to the other Mac and run `make setup`
there: it builds the app, installs Cua and puts the file's contents back.

Not in the file: what was said in Live, API keys kept in the Keychain, macOS's permissions, speech
models (downloaded again). Keys written in mcp.json ARE in it, because the
tools need them, so the file is readable by you alone and never in git.
"""

from __future__ import annotations

import io
import json
import plistlib
import subprocess
import sys
import tarfile
import time
from pathlib import Path

from .store import write_text
from .tools import ToolError

NAME = "handsfree-harness-data.tar.gz"
APP_ID = "ai.handsfree.harness"
SKIP = {"logs", "page.json", "screens", "trash", ".trash", "live"}
# Belong to one Mac: a permission, an address, a place in a first run.
NOT_MOVED = {"driveConsent", "boxAt", "brainURL", "onboardingResumeStep"}
WITH_PATHS = ("data/mcp.json", "config.toml")  # may name programs in your home folder
MAX_FILE = 50_000_000


def project() -> Path | None:
    """The folder this runs from, when it is a checkout and not the packaged app."""
    root = Path(__file__).resolve().parents[3]
    return root if (root / "Makefile").exists() and (root / "scripts").is_dir() else None


def default_file() -> Path:
    root = project()
    return (root / "move" if root else Path.home() / "Downloads") / NAME


def config_file() -> Path:
    return Path.home() / ".config" / "handsfree-harness" / "config.toml"


def _defaults(*args: str, data: bytes | None = None) -> bytes | None:
    if sys.platform != "darwin":
        return None
    p = subprocess.run(["/usr/bin/defaults", *args], input=data, capture_output=True, timeout=20)
    return p.stdout if p.returncode == 0 else None


def pack(root: Path, to: Path | None = None, config: Path | None = None) -> Path:
    to, config = to or default_file(), config or config_file()
    to.parent.mkdir(parents=True, exist_ok=True)
    part = to.with_name(to.name + ".part")
    part.unlink(missing_ok=True)
    part.touch(mode=0o600)

    def add(tar: tarfile.TarFile, name: str, data: bytes) -> None:
        info = tarfile.TarInfo(name)
        info.size, info.mode, info.mtime = len(data), 0o600, int(time.time())
        tar.addfile(info, io.BytesIO(data))

    with tarfile.open(part, "w:gz") as tar:
        add(tar, "about.json", json.dumps({"home": str(Path.home()), "made": time.time(), "version": 1}).encode())
        for p in sorted(root.rglob("*")):
            rel = p.relative_to(root)
            if set(rel.parts) & SKIP or p.name.endswith(".lock") or p.is_symlink() or not p.is_file():
                continue
            if p.stat().st_size <= MAX_FILE:
                add(tar, f"data/{rel.as_posix()}", p.read_bytes())
        if config.is_file():
            add(tar, "config.toml", config.read_bytes())
        if raw := _defaults("export", APP_ID, "-"):
            kept = {k: v for k, v in plistlib.loads(raw).items() if k not in NOT_MOVED}
            add(tar, "app.plist", plistlib.dumps(kept))
    part.replace(to)
    return to


def lived_in(root: Path) -> bool:
    """Something of yours is here already, so nothing is put over it."""
    journal = root / "learned" / "journal.jsonl"
    return (root / "AGENTS.md").exists() or journal.exists() or any((root / "skills").glob("*/SKILL.md"))


def unpack(root: Path, file: Path | None = None, config: Path | None = None, replace: bool = False) -> list[str]:
    """Put a packed file's contents in place. What is replaced is kept beside it."""
    file, config = file or default_file(), config or config_file()
    if not file.is_file():
        raise ToolError(f"there is no {file}. On the other Mac, run make pack")
    if lived_in(root) and not replace:
        raise ToolError("this Mac already has harness data. To use the packed data instead: make unpack")
    items: dict[str, bytes] = {}
    try:
        with tarfile.open(file, "r:gz") as tar:
            for m in tar:
                parts = Path(m.name).parts
                if not m.isfile() or m.name.startswith("/") or ".." in parts or m.size > MAX_FILE:
                    continue
                if m.name in ("about.json", "config.toml", "app.plist") or parts[0] == "data":
                    items[m.name] = tar.extractfile(m).read()
        about = json.loads(items.pop("about.json"))
    except (tarfile.TarError, OSError, KeyError, ValueError, EOFError) as exc:
        raise ToolError(f"{file.name} cannot be read ({type(exc).__name__})") from None
    old, new = str(about.get("home") or ""), str(Path.home())
    if old and old != new:
        for name in WITH_PATHS:
            if name in items:
                items[name] = items[name].replace(f"{old}/".encode(), f"{new}/".encode())
    done = []
    if root.exists() and any(root.iterdir()):
        kept = root.with_name(f"{root.name}.before-{time.strftime('%Y%m%d-%H%M%S')}")
        root.rename(kept)
        done.append(f"what was here is in {kept}")
    root.mkdir(parents=True, mode=0o700, exist_ok=True)
    data = {k.removeprefix("data/"): v for k, v in items.items() if k.startswith("data/")}
    for name, raw in data.items():
        p = root / name
        for folder in reversed(p.parent.relative_to(root).parents):
            (root / folder).mkdir(mode=0o700, exist_ok=True)
        p.parent.mkdir(mode=0o700, exist_ok=True)
        p.touch(mode=0o600)
        p.write_bytes(raw)
    done.append(f"rules, memory, skills and lessons: {len(data)} files")
    if "config.toml" in items:
        if config.exists():
            config.replace(config.with_name(f"config.before-{time.strftime('%Y%m%d-%H%M%S')}.toml"))
        config.parent.mkdir(parents=True, exist_ok=True)
        write_text(config, items["config.toml"].decode("utf-8", "replace"))
        done.append("the config")
    if "app.plist" in items and _defaults("import", APP_ID, "-", data=items["app.plist"]) is not None:
        done.append("the app's settings")
    return done
