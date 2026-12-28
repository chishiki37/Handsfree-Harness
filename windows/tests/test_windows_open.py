"""Opening apps, folders and links on Windows, and what the engine's page says there."""

import asyncio
import importlib.util
import json
import os
import subprocess
from importlib import import_module
from pathlib import Path

import pytest

from handsfree import apps
from handsfree.harness import files
from handsfree.live import agent

brain = "handsfree.brain" if importlib.util.find_spec("handsfree.brain") else "handsfree.engine"
prompt = import_module(f"{brain}.prompt")

START = [
    ("Google Chrome", "chrome"),
    ("Microsoft Edge", "msedge"),
    ("Outlook (new)", "olk"),
    ("Word", "WINWORD"),
    ("Settings", None),
    ("File Explorer", "explorer"),
    ("Remote Desktop Connection", "mstsc"),
    ("Command Prompt", "cmd"),
    ("Visual Studio Code", "Code"),
]


@pytest.fixture
def pc(monkeypatch, tmp_path):
    """The Start menu as the app writes it down."""
    file = tmp_path / "windows-apps.json"
    file.write_text(json.dumps({"apps": [{"name": n, "program": p} for n, p in START]}), encoding="utf-8")
    monkeypatch.setenv("HANDSFREE_APPS_FILE", str(file))
    monkeypatch.setattr(apps.sys, "platform", "win32")
    monkeypatch.setattr(apps, "_cache", None)
    return file


def test_the_names_the_app_wrote_down_are_read_again_when_they_change(pc):
    assert {a.name for a in apps.installed()} == {n for n, _ in START}
    pc.write_text('{"apps": [{"name": "Figma"}]}', encoding="utf-8")
    os.utime(pc, (1, 1))
    assert [a.name for a in apps.installed()] == ["Figma"]
    for broken in ("{", "[]", '{"apps": 3}', '{"apps": [3]}'):
        pc.write_text(broken, encoding="utf-8")
        os.utime(pc, (2, 2))
        assert apps.installed() == []
    pc.unlink()
    assert apps.installed() == []


@pytest.mark.parametrize(
    "said, name",
    [
        ("chrome", "Google Chrome"),
        ("vs code", "Visual Studio Code"),
        ("outlook", "Outlook (new)"),
        ("word", "Word"),
        ("system settings", "Settings"),
        ("explorer", "File Explorer"),
        ("cmd", "Command Prompt"),
        ("desktop", "desktop"),  # the folder, not Remote Desktop Connection
        ("videos", "videos"),
        ("~/Work", "~/Work"),
        ("C:\\Work", "C:\\Work"),
    ],
)
def test_what_people_say_is_what_the_start_menu_calls_it(pc, said, name):
    assert apps.open_name(said, apps.installed()) == (name, None)


def test_an_app_that_is_not_there_is_said_in_windows_words(pc):
    name, why = apps.open_name("figma", apps.installed())
    assert name is None and "on this PC" in why and "Start menu" in why
    assert "Spotlight" not in why and "cmd+space" not in why and "Mac" not in why


def test_the_app_in_front_is_known_by_its_program(pc):
    chrome = apps.find("chrome", apps.installed())
    assert chrome.in_front("chrome") and chrome.in_front("Google Chrome")
    assert not chrome.in_front("msedge") and not chrome.in_front("") and not chrome.in_front(None)


def test_the_planner_is_told_it_can_open_things():
    told = prompt.system_prompt(platform="windows", app_client=True)
    assert 'open "Name"' in told and 'open "Notepad"' in told and "https://example.com" in told
    assert "Press win to open Start" not in told and "copy X Y W H" not in told and "Safari" not in told
    assert told.count("wait MS ") == 1
    for other in (
        prompt.system_prompt(platform="windows"),  # no app to do it
        prompt.system_prompt(platform="windows", app_client=True, guide=True),
    ):
        assert 'open "Name"' not in other
    assert 'open "Chrome"' in agent.live_prompt("windows")


def test_a_file_is_shown_in_explorer_and_never_opened(monkeypatch):
    ran = []
    monkeypatch.setattr(files.sys, "platform", "win32")
    monkeypatch.setenv("SystemRoot", r"C:\Windows")
    monkeypatch.setattr(subprocess, "Popen", lambda cmd: ran.append(cmd))
    asyncio.run(files.show(Path("a b.md")))
    assert ran == [r'"C:\Windows\explorer.exe" /select,"a b.md"']


def test_the_page_speaks_of_a_pc():
    page = (Path(files.__file__).parent / "page.html").read_text(encoding="utf-8")
    for word in ("Mac ", "Mac,", "Mac.", "Finder", "Safari", "make setup", "make cua"):
        assert word not in page, word
