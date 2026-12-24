"""`handsfree harness`: the same things as the control page, from a terminal."""

from __future__ import annotations

import argparse
import asyncio
import json
import re
import sys
import time
from pathlib import Path


def add_parser(sub) -> None:
    p = sub.add_parser("harness", help="what it knows and learned: rules, memory, skills, tools, lessons")
    p.add_argument("--config", help="TOML config path")
    c = p.add_subparsers(dest="harness_cmd")
    c.add_parser("show", help="a summary (the default)")
    c.add_parser("open", help="open the control page (Handsfree must be running)")
    c.add_parser("path", help="print the folder with the files")
    m = c.add_parser("remember", help='add a fact: handsfree harness remember "My editor is Zed"')
    m.add_argument("text")
    m.add_argument("--app", default="", help="only in this app")
    t = c.add_parser("teach", help='add a rule: handsfree harness teach "Archive mail, never delete it" --app Mail')
    t.add_argument("text")
    t.add_argument("--app", default="", help="only in this app")
    ls = c.add_parser("lessons", help="list what was learned")
    ls.add_argument("--all", action="store_true", help="also the ones not in use")
    for name, what in (("forget", "remove a lesson for good"), ("restore", "use a lesson again")):
        x = c.add_parser(name, help=what)
        x.add_argument("id")
    s = c.add_parser("skills", help="list, add, switch or remove skills")
    s.add_argument("action", nargs="?", default="list", choices=["list", "add", "on", "off", "remove"])
    s.add_argument("name", nargs="?", help="a skill's name; for add, a SKILL.md, a folder, a .zip or a .skill")
    o = c.add_parser("tools", help="list, add, try, switch or remove tools")
    o.add_argument(
        "action", nargs="?", default="list", choices=["list", "add", "check", "on", "off", "remove", "allow", "ask"]
    )
    o.add_argument("name", nargs="?", help="for add: the name to give it; for allow and ask: server.tool")
    o.add_argument(
        "run",
        nargs=argparse.REMAINDER,
        help="for add: https://address, or the command that starts it, with any NAME=value it needs first",
    )
    c.add_parser("pack", help="save everything of yours in one file, to take to another Mac")
    u = c.add_parser("unpack", help="put a packed file's contents in place on this Mac")
    u.add_argument("--replace", action="store_true", help="also when this Mac has data already (it is kept beside it)")
    c.add_parser("cua", help="check Cua, which takes over when clicks do not reach an app")
    p.set_defaults(func=run)


def run(args) -> int:
    from ..cli import _config_from_args
    from . import SkillError, ToolError, open_harness

    cfg = _config_from_args(args)
    if args.harness_cmd == "unpack":
        # Before the harness opens: opening makes the starting files.
        from .move import unpack

        try:
            for line in unpack(Path(cfg.data_dir).expanduser(), replace=args.replace):
                print(f"    {line}")
            return 0
        except ToolError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1
    h = open_harness(cfg)
    if h is None:
        print("the harness is off (harness = false in the config)", file=sys.stderr)
        return 1
    try:
        return _run(args, h) or 0
    except (SkillError, ToolError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


def _run(args, h) -> int | None:
    match args.harness_cmd or "show":
        case "path":
            print(h.root)
        case "pack":
            from .move import pack

            print(f"packed in {pack(h.root)}")
            print("Copy the whole project folder to the other Mac, then run there: make setup")
            print("API keys and macOS permissions do not travel: add them again there.")
        case "cua":
            import asyncio

            async def check() -> str:
                try:
                    return await h.cua.check()
                finally:
                    await h.cua.close()

            print(asyncio.run(check()))
        case "open":
            try:
                url = json.loads((h.root / "page.json").read_text("utf-8"))["url"]
            except (OSError, ValueError, KeyError):
                print("Handsfree is not running: start it, then try again.", file=sys.stderr)
                return 1
            import webbrowser

            webbrowser.open(url)
        case "remember":
            print("saved" if h.remember(args.text, args.app) else "already there")
        case "teach":
            print("saved" if h.teach(args.text, app=args.app) else "nothing to save")
        case "lessons":
            _lessons(h, args.all)
        case "forget" | "restore" as what:
            if not h.lessons.set_state(args.id, "removed" if what == "forget" else "on"):
                print(f"no lesson {args.id}", file=sys.stderr)
                return 1
            print("removed; it will not be learned again" if what == "forget" else "in use again")
        case "skills":
            return _skills(args, h)
        case "tools":
            return _tools(args, h)
        case _:
            _show(h)
    return 0


def _show(h) -> None:
    on = [r for r in h.lessons.all() if r.get("state") == "on"]
    skills = h.skills.all()
    print(f"Folder: {h.root}")
    print(f"Rules (AGENTS.md): {len([l for l in h.rules().splitlines() if l.strip()])} lines")
    print(f"Memory (MEMORY.md): {len(h.remembered())} facts")
    print(f"Skills: {len(skills)} ({sum(s.learned for s in skills)} learned by itself)")
    print(f"Lessons: {len(on)} in use")
    config = h.tools.config()
    print(f"Tools: {len(config['mcpServers'])} servers, {len(config['commands'])} commands")
    if h.tools.problem:
        print(f"  {h.tools.problem}")
    recent = h.episodes(5)
    if recent:
        print("\nLast requests:")
        for e in recent:
            print(f"  {time.strftime('%d %b %H:%M', time.localtime(e.t))}  {e.verdict or e.ended:<10} {e.request[:80]}")


def _lessons(h, everything: bool) -> None:
    rows = [r for r in h.lessons.all() if everything or r.get("state") == "on"]
    if not rows:
        print("nothing learned yet")
    for r in sorted(rows, key=lambda r: (str(r.get("app")).lower(), -float(r.get("t", 0)))):
        state = "" if r.get("state") == "on" else f" [{r.get('state')}]"
        print(
            f"{r['id']}  {r.get('app') or 'every app'}{state}: {r['text']}  (+{r.get('wins', 0)} -{r.get('losses', 0)})"
        )


def _need(args) -> str:
    from . import ToolError

    if not args.name:
        raise ToolError("which one? give its name")
    return args.name


def _skills(args, h) -> int:
    match args.action:
        case "add":
            print("added", ", ".join(s.name for s in h.skills.add_from(_need(args))))
        case "on" | "off" as to:
            if not h.skills.enable(_need(args), to == "on"):
                print(f"no skill called {args.name}", file=sys.stderr)
                return 1
        case "remove":
            if not h.skills.remove(_need(args)):
                print(f"no skill called {args.name}", file=sys.stderr)
                return 1
            print("removed (a copy is in trash/)")
        case _:
            for s in h.skills.all():
                print(f"{s.name}{'' if s.enabled else ' [off]'}{' [learned]' if s.learned else ''}: {s.description}")
                if s.problem:
                    print(f"  not used: {s.problem}")
    return 0


def _tools(args, h) -> int:
    from . import ToolError

    match args.action:
        case "add":
            name = _need(args)
            words, env = [w for w in args.run if w != "--"], {}
            while words and re.fullmatch(r"[A-Za-z_]\w*=.*", words[0], re.S):
                key, _, value = words.pop(0).partition("=")
                env[key] = value
            if not words:
                raise ToolError("give its https address, or the command that starts it")
            if words[0].startswith(("https://", "http://")):
                spec = {"url": words[0]}
            else:
                spec = {"command": words[0], "args": words[1:], **({"env": env} if env else {})}
            h.tools.add(name, spec)
            print(f"added {name}; try it with: handsfree harness tools check {name}")
        case "check":
            return asyncio.run(_check(h, args.name))
        case "on" | "off" as to:
            asyncio.run(_switch(h, _need(args), to == "on"))
        case "remove":
            asyncio.run(_drop(h, _need(args)))
        case "allow" | "ask" as to:
            server, _, tool = _need(args).partition(".")
            if server == "my":  # a command of your own is its own entry
                server, tool = tool, "*"
            h.tools.allow(server, tool or "*", to == "allow")
            print("runs without asking" if to == "allow" else "asks first")
        case _:
            for t in h.tools.tools(all_=True):
                print(f"{'runs' if t.allowed else 'asks'}  {t.signature()}")
            if h.tools.problem:
                print(h.tools.problem)
    return 0


async def _switch(h, name: str, on: bool) -> None:
    # Only the file: the running engine starts or stops it. Nothing is connected here.
    h.tools.sync = _nothing
    await h.tools.enable(name, on)


async def _drop(h, name: str) -> None:
    h.tools.sync = _nothing
    await h.tools.remove(name)


async def _nothing() -> None:
    pass


async def _check(h, only: str | None) -> int:
    bad = 0
    try:
        await h.tools.sync()
        await h.tools.settle()
        for name, s in h.tools.servers.items():
            if only and name != only:
                continue
            if s.state == "ready":
                print(f"{name}: connected, {len(s.tools)} tools")
                for t in s.tools:
                    print(f"  {t.signature()}")
            else:
                bad += 1
                print(f"{name}: {s.error or s.state}")
                log = Path(h.tools.logs / f"{name}.log")
                tail = log.read_text("utf-8", "replace").strip().splitlines()[-5:] if log.exists() else []
                for line in tail:
                    print(f"  {line[:200]}")
    finally:
        await h.tools.close()
    return 1 if bad else 0
