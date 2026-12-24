"""Private files the harness keeps: whole-file atomic writes, one writer at a
time (the app's engine and a terminal can both change them), owner-only."""

from __future__ import annotations

import json
import os
import re
import tempfile
from contextlib import contextmanager
from pathlib import Path

try:
    import fcntl
except ImportError:  # Windows: the atomic replace alone keeps a file whole
    fcntl = None

_WORD = re.compile(r"[a-z0-9]+")
_STOP = frozenset(
    "a an the to of in on at for and or my me this that it is please can you could would i with from into your "
    "handsfree just now then so up".split()
)


def words(text: str) -> list[str]:
    return [w for w in _WORD.findall(str(text).lower()) if w not in _STOP]


def app_key(app: str | None) -> str:
    key = " ".join(str(app or "").lower().split())
    return key.removesuffix(".app").strip()[:80]


def private_dir(path: Path) -> Path:
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    return path


def write_text(path: Path, text: str) -> None:
    private_dir(path.parent)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:  # mkstemp makes it 0600
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def write_json(path: Path, data) -> None:
    write_text(path, json.dumps(data, ensure_ascii=False, indent=1) + "\n")


def read_text(path: Path, limit: int = 200_000) -> str:
    try:
        with path.open(encoding="utf-8", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return ""


def read_json(path: Path, default):
    try:
        data = json.loads(path.read_text("utf-8"))
    except (OSError, ValueError):
        return default
    return data if isinstance(data, type(default)) else default


def stamp(path: Path) -> tuple:
    try:
        s = path.stat()
    except OSError:
        return ()
    return (s.st_mtime_ns, s.st_size, s.st_ino)


@contextmanager
def locked(folder: Path):
    """Exclusive for the whole read, change, write."""
    private_dir(folder)
    fd = os.open(folder / ".lock", os.O_CREAT | os.O_RDWR, 0o600)
    try:
        if fcntl is not None:
            fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)  # closing releases it


def fenced(text: str, limit: int) -> str:
    """Text that rides in a prompt between markers: capped, and unable to
    close its own fence."""
    return text[:limit].replace("<<<", "").replace(">>>", "").strip()
