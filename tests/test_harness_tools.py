"""Connected tools: a real MCP server process, commands, and the control page."""

from __future__ import annotations

import asyncio
import json
import sys
from pathlib import Path

import httpx
import pytest

from handsfree.config import Config
from handsfree.harness import Harness, ToolError
from handsfree.harness import page as control
from handsfree.harness.tools import Tool, summary

ECHO = Path(__file__).parent / "fixtures" / "mcp_echo.py"
SPEC = {"command": sys.executable, "args": [str(ECHO)], "env": {"MINE": "1"}}


@pytest.fixture
def h(tmp_path):
    return Harness(tmp_path / "data")


def test_a_real_server_connects_lists_runs_and_stops(h, monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "not-for-servers")

    async def go():
        h.tools.add("echo", SPEC)
        await h.tools.sync()
        await h.tools.settle()
        try:
            assert h.tools.servers["echo"].state == "ready", h.tools.servers["echo"].error
            told = "\n".join(h.tools.told())
            assert "echo.shout(text: string, times?: integer) - Say it louder." in told
            assert "echo.shout" in h.general()
            tool, args = h.tools.prepare("echo.shout", '{"text": "hi", "times": 2}')
            assert tool.read_only and not tool.allowed  # what a server says of itself is no permission
            assert await h.tools.run(tool, args) == (True, "HI HI")
            assert h.tools.find("mcp__echo__shout") and h.tools.find("shout")
            tool, _ = h.tools.prepare("echo.secrets", "")
            assert await h.tools.run(tool, {}) == (True, "MINE")  # its own env, never the engine's keys
            # A server that dies says so, and is started again for the next call.
            tool, _ = h.tools.prepare("echo.crash", "")
            with pytest.raises(ToolError, match="echo.crash"):
                async with asyncio.timeout(20):
                    await h.tools.run(tool, {})
            tool, args = h.tools.prepare("echo.shout", {"text": "back"})
            assert await h.tools.run(tool, args) == (True, "BACK")
            await h.tools.enable("echo", False)
            assert h.tools.servers == {} and h.tools.tools() == []
        finally:
            await h.tools.close()

    asyncio.run(go())
    # A new run knows the tools before the server is up again.
    again = Harness(h.root)
    again.tools._edit(lambda raw: raw["mcpServers"]["echo"].pop("enabled"))
    assert again.tools.find("echo.shout")


def test_a_server_that_cannot_start_says_why_and_offers_nothing(h):
    async def go():
        h.tools.add("gone", {"command": "no-such-program-here"})
        await h.tools.sync()
        await h.tools.settle()
        s = h.tools.servers["gone"]
        await h.tools.close()
        return s

    s = asyncio.run(go())
    assert s.state == "failed" and "not installed" in s.error


def test_arguments_are_checked_before_anyone_is_asked(h):
    h.tools._edit(
        lambda raw: raw["commands"].update(
            say={"description": "Say", "run": ["echo", "{text}"], "parameters": {"text": "t"}}
        )
    )
    for name, args, why in [
        ("my.say", "{bad", "not valid JSON"),
        ("my.say", "[]", "JSON object"),
        ("my.say", {}, "'text' is a required"),
        ("my.nope", {}, "no tool called"),
    ]:
        with pytest.raises(ToolError, match=why):
            h.tools.prepare(name, args)


def test_a_commands_values_are_never_read_by_a_shell(h, tmp_path):
    h.tools._edit(
        lambda raw: raw["commands"].update(
            say={"description": "Say", "run": ["echo", "{text}"], "parameters": {"text": "t"}}
        )
    )
    evil = f"$(touch {tmp_path}/x); touch {tmp_path}/y"
    tool, args = h.tools.prepare("my.say", {"text": evil})
    assert asyncio.run(h.tools.run(tool, args)) == (True, evil)
    assert not (tmp_path / "x").exists() and not (tmp_path / "y").exists()


def test_a_pasted_block_is_added_and_never_brings_its_own_permission(h):
    block = {"mcpServers": {"a": {**SPEC, "allow": ["*"]}, "b": {"url": "https://example.com/mcp"}}}
    assert h.tools.add_json(json.dumps(block)) == ["a", "b"]
    assert "allow" not in h.tools.config()["mcpServers"]["a"]
    for bad in (
        "{",
        "[]",
        '{"x": 1}',
        '{"a b": {"command": "x"}}',
        '{"c": {"url": "http://example.com"}}',
        '{"c": {}}',
    ):
        with pytest.raises(ToolError):
            h.tools.add_json(bad)
    with pytest.raises(ToolError, match="already"):
        h.tools.add_json(json.dumps(block))


def test_a_broken_mcp_json_is_named_and_not_overwritten(h):
    h.tools.path.write_text("{oops")
    assert h.tools.tools() == [] and "cannot be read" in h.tools.problem
    with pytest.raises(ToolError, match="mistake"):
        h.tools.add("a", SPEC)
    assert h.tools.path.read_text() == "{oops"


def test_the_question_names_the_tool_and_its_values():
    t = Tool("mail", "send")
    assert summary(t, {"to": "ana@example.com", "n": 2}) == "use mail.send (to: ana@example.com, n: 2)"
    assert summary(t, {"body": "x" * 500}).endswith("…)")


# --------------------------------------------------------------- the page
def test_the_page_needs_its_key_and_makes_every_change(h, monkeypatch):
    import handsfree.harness as harness

    monkeypatch.setattr(harness, "ROOT_OVERRIDE", h.root)
    busy = [False]

    async def go():
        url = await control.start(Config(), busy=lambda: busy[0])
        base, key = url.split("/#")
        h = harness.open_harness(Config())
        async with httpx.AsyncClient(base_url=base, trust_env=False) as c:
            assert json.loads((h.root / "page.json").read_text())["url"] == url
            r = await c.get("/")
            assert r.status_code == 200 and "default-src 'none'" in r.headers["content-security-policy"]
            assert (await c.get("/state")).status_code == 403
            assert (await c.get("/state", headers={"x-key": "x" * 43})).status_code == 403
            c.headers["x-key"] = key
            assert (await c.get("/state", headers={"host": "evil.example"})).status_code == 403
            assert (await c.get("/state", headers={"origin": "https://evil.example"})).status_code == 403

            async def do(op, ok=True, **d):
                r = await c.post("/change", json={"op": op, **d})
                assert (r.status_code == 200) is ok, (op, r.text)
                return r.json()

            s = (await do("agents.save", text="- Be brief"))["state"]
            assert s["agents"] == "- Be brief\n" and h.rules() == "- Be brief"
            await do("memory.add", text="I use Zed", app="")
            assert (await do("memory.remove", text="I use Zed", app=""))["state"]["memory"] == []
            s = (await do("lesson.add", text="Archive, never delete", app="Mail"))["state"]
            lesson = s["lessons"][0]["id"]
            await do("lesson.edit", id=lesson, text="Archive it")
            s = (await do("lesson.state", id=lesson, state="removed"))["state"]
            assert s["lessons"][0]["text"] == "Archive it" and s["lessons"][0]["state"] == "removed"
            await do("skill.save", name="x y", description="d", body="b", apps=["Mail"], new=True)
            await do("skill.enable", name="x-y", on=False)
            assert (await do("skill.remove", name="x-y"))["state"]["skills"] == []
            assert "description" in (await do("skill.save", False, name="z", description="", body="b"))["error"]
            ep = h.finish(request="zoom in", app="Chrome", steps=[("press cmd+=", True, "")], ended="done")
            s = (await do("episode.judge", id=ep.id, good=False, said="use the menu"))["state"]
            assert s["recent"][0]["verdict"] == "bad"
            await do("settings", key="learn", on=False)
            assert h.settings()["learn"] is False

            assert (await c.get("/file", params={"name": "mcp.json"}, headers={"x-key": "no"})).status_code == 403
            mcp = (await c.get("/file", params={"name": "mcp.json"})).json()
            assert (await c.get("/file", params={"name": "../x"})).status_code == 400

            busy[0] = True  # a task on the screen cannot give itself more rights here
            await do("files.save", False, name="mcp.json", text="{}", mark=mcp["mark"])
            assert "doing something" in (await do("tools.add", False, json=json.dumps({"echo": SPEC})))["error"]
            busy[0] = False
            await do("tools.add", json=json.dumps({"echo": SPEC}))
            await h.tools.settle()
            await do("tools.allow", name="echo", tool="shout", on=True)
            assert h.tools.find("echo.shout").allowed and not h.tools.find("echo.secrets").allowed
            await do("tools.allow", name="echo", tool="*", on=True)
            await do("tools.allow", name="echo", tool="crash", on=False)
            assert h.tools.find("echo.shout").allowed and not h.tools.find("echo.crash").allowed
            await do("tools.command", name="note", description="Note it", run="echo 'a b' {text}")
            assert h.tools.config()["commands"]["note"]["run"] == ["echo", "a b", "{text}"]
            await do("tools.remove", name="echo")
            assert h.tools.servers == {}
            await do("nonsense", False)
        await control.stop()
        assert not (h.root / "page.json").exists()

    asyncio.run(go())


def test_the_command_line_does_the_same(tmp_path, monkeypatch, capsys):
    import handsfree.harness as harness
    from handsfree.cli import main

    monkeypatch.setattr(harness, "ROOT_OVERRIDE", tmp_path / "cli")

    def run(*a, code=0):
        assert main(["harness", *a]) == code, capsys.readouterr()
        return capsys.readouterr().out

    run("remember", "I use Zed")
    run("teach", "Archive it", "--app", "Mail")
    assert "Lessons: 1 in use" in run() and "Memory (MEMORY.md): 1" in run()
    ident = run("lessons").split()[0]
    run("forget", ident)
    assert "nothing learned" in run("lessons") and "[removed]" in run("lessons", "--all")
    run("tools", "add", "echo", "MINE=1", sys.executable, "-B", str(ECHO))
    assert "connected, 3 tools" in run("tools", "check", "echo")
    run("tools", "allow", "echo.shout")
    assert "runs  echo.shout" in run("tools")
    run("tools", "off", "echo")
    run("tools", "remove", "echo")
    run("tools", "remove", "echo", code=1)


# -------------------------------------------------------------- the files
def test_every_supporting_file_can_be_read_and_changed_and_nothing_else(h, tmp_path, monkeypatch):
    from handsfree.harness import files

    settings = tmp_path / "conf" / "config.toml"
    monkeypatch.setattr(files, "settings_path", lambda: settings)
    h.skills.save("weekly", "How to send it", "1. go")
    h.finish(request="zoom in", app="Chrome", steps=[("press cmd+=", True, "")], ended="done")
    (h.root / "page.json").write_text("the key")
    files.create(h, "skills/weekly/refs/example.md")
    names = {f["name"] for f in files.listing(h)}
    assert {
        "AGENTS.md",
        "MEMORY.md",
        "mcp.json",
        "config.toml",
        "skills/weekly/SKILL.md",
        "skills/weekly/refs/example.md",
    } <= names
    assert {"learned/lessons.json", "learned/journal.jsonl"} <= names
    assert not {n for n in names if "page.json" in n or ".lock" in n}
    assert h.skills.get("weekly").files == ["refs/example.md"]  # seen though SKILL.md did not change

    got = files.read(h, "AGENTS.md")
    files.save(h, "AGENTS.md", "- Be brief", got["mark"])
    assert h.rules() == "- Be brief"
    with pytest.raises(ToolError, match="changed since"):
        files.save(h, "AGENTS.md", "- Older words", got["mark"])
    for name, bad in (("mcp.json", "{oops"), ("learned/journal.jsonl", "{}\nno"), ("config.toml", "a = ")):
        with pytest.raises(ToolError, match="would be broken"):
            files.save(h, name, bad, files.read(h, name)["mark"])
    files.save(h, "config.toml", "live_debug = true\n", files.read(h, "config.toml")["mark"])  # there was none yet
    assert settings.read_text() == "live_debug = true\n" and settings.stat().st_mode & 0o77 == 0

    (tmp_path / "outside.txt").write_text("private")
    (h.root / "skills" / "weekly" / "out").symlink_to(tmp_path)
    for name in ("../outside.txt", "/etc/passwd", "skills/weekly/out/outside.txt", "page.json", "learned/.lock", ""):
        with pytest.raises(ToolError):
            files.read(h, name)
        with pytest.raises(ToolError):
            files.save(h, name, "x", "")
    for name in ("new.md", "skills/none/a.md", "learned/x/y.md", "skills/weekly/SKILL.md"):
        with pytest.raises(ToolError):
            files.create(h, name)


def test_a_large_or_binary_file_is_shown_but_not_edited(h):
    from handsfree.harness import files

    (h.learned / "journal.jsonl").write_text('{"n": 1}\n' * 60_000 + '{"last": 1}\n')
    big = files.read(h, "learned/journal.jsonl")
    assert "Too large" in big["why"] and big["text"].endswith('{"last": 1}\n')
    with pytest.raises(ToolError):
        files.save(h, "learned/journal.jsonl", "", big["mark"])
    h.skills.save("pic", "d", "b")
    (h.skills.folder / "pic" / "a.png").write_bytes(b"\x89PNG\x00\xff")
    assert "Not a text file" in files.read(h, "skills/pic/a.png")["why"]


def test_finder_selects_a_file_and_never_opens_it(h, monkeypatch):
    from handsfree.harness import files

    ran = []

    class Done:
        async def wait(self):
            return 0

    async def start(*argv):
        ran.append(argv)
        return Done()

    monkeypatch.setattr(files.sys, "platform", "darwin")
    monkeypatch.setattr(files.asyncio, "create_subprocess_exec", start)
    asyncio.run(files.reveal(h, "AGENTS.md"))
    asyncio.run(files.reveal(h, ""))
    assert ran == [("/usr/bin/open", "-R", str(h.agents)), ("/usr/bin/open", "-R", str(h.root))]
    with pytest.raises(ToolError):
        asyncio.run(files.reveal(h, "../../x"))
