"""Packing the harness on one Mac and unpacking it on another (harness/move.py)."""

from __future__ import annotations

import io
import json
import plistlib
import tarfile
from pathlib import Path

import pytest

from handsfree.harness import Harness, move
from handsfree.harness.tools import ToolError


@pytest.fixture
def home(monkeypatch, tmp_path):
    def at(name):
        folder = tmp_path / name
        folder.mkdir(exist_ok=True)
        monkeypatch.setattr(Path, "home", lambda: folder)
        return folder

    return at


def test_everything_yours_comes_along(home, monkeypatch, tmp_path):
    prefs = {}
    old = home("Users-ana")
    h = Harness(old / ".handsfree-harness")
    h.remember("My editor is Zed")
    h.teach("Archive mail, never delete it", app="Mail")
    h.skills.save("weekly", "The Friday update", "1. open Numbers", [])
    h.tools.add("notes", {"command": f"{old}/bin/notes", "args": []})
    (h.root / "logs").mkdir()
    (h.root / "logs/x.log").write_text("private")
    (h.root / "page.json").write_text("{}")
    config = move.config_file()
    config.parent.mkdir(parents=True)
    config.write_text(f'data = "{old}/x"\n')
    monkeypatch.setattr(
        move,
        "_defaults",
        lambda verb, _id, _dash, data=None: plistlib.dumps({"model": "m", "driveConsent": True, "brainURL": "ws://x"})
        if verb == "export"
        else prefs.update(plistlib.loads(data)) or b"",
    )
    file = move.pack(h.root, tmp_path / "p" / move.NAME)
    assert file.stat().st_mode & 0o77 == 0
    with tarfile.open(file) as t:
        names = t.getnames()
    assert "data/AGENTS.md" in names and not [n for n in names if "logs" in n or "page.json" in n or n.endswith(".lock")]

    new = home("Users-ben")
    done = move.unpack(new / ".handsfree-harness", file)
    assert any("lessons" in d for d in done)
    g = Harness(new / ".handsfree-harness")
    assert ("", "My editor is Zed") in g.remembered()
    assert any("Archive mail" in r["text"] for r in g.lessons.all())
    assert g.skills.get("weekly").body.strip() == "1. open Numbers"
    assert g.tools.config()["mcpServers"]["notes"]["command"] == f"{new}/bin/notes"
    assert str(new) in move.config_file().read_text()
    assert prefs == {"model": "m"}, "permissions and addresses stay behind"
    assert (g.root / "MEMORY.md").stat().st_mode & 0o77 == 0 and g.root.stat().st_mode & 0o77 == 0


def test_nothing_is_put_over_what_is_there(home, tmp_path):
    folder = home("a")
    h = Harness(folder / "h")
    h.remember("old")
    file = move.pack(h.root, tmp_path / move.NAME)
    h.remember("new")
    with pytest.raises(ToolError, match="already has"):
        move.unpack(h.root, file)
    done = move.unpack(h.root, file, replace=True)
    assert [t for _, t in Harness(folder / "h").remembered()] == ["old"]
    kept = next(folder.glob("h.before-*"))
    assert "new" in (kept / "MEMORY.md").read_text() and str(kept) in done[0]


def test_a_file_that_reaches_outside_or_is_broken(home, tmp_path):
    folder = home("a")
    bad = tmp_path / "bad.tar.gz"
    with tarfile.open(bad, "w:gz") as t:
        for name, data in (("about.json", json.dumps({"home": "/x"})), ("data/../../evil", "x"), ("data/ok.md", "y")):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            t.addfile(info, io.BytesIO(data.encode()))
    move.unpack(folder / "h", bad)
    assert (folder / "h/ok.md").read_text() == "y" and not list(tmp_path.rglob("evil"))
    (tmp_path / "junk").write_text("no")
    with pytest.raises(ToolError, match="cannot be read"):
        move.unpack(folder / "h2", tmp_path / "junk")
    assert not (folder / "h2").exists()
