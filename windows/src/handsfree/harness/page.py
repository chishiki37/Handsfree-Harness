"""The control page: everything the harness knows, to look through and change.

The app shows it in Settings > Harness. It is served by the engine on
127.0.0.1 only, on a port and with a key that change with every start. The
key is in the address's #fragment, which a browser never sends, and every
request must carry it: another program or a web page cannot read or change
anything here. The address is kept in page.json (owner-only), where the app
finds it.

Adding a tool means letting a program run, and "don't ask" means letting it
run unasked. Both are refused while Handsfree itself is acting on the screen,
so a task cannot click its way to more rights.
"""

from __future__ import annotations

import asyncio
import contextlib
import hmac
import secrets
import socket
import sys
from pathlib import Path

from . import cua, files, move
from .lessons import score
from .store import read_text, write_json, write_text

HTML = Path(__file__).with_name("page.html")
BUSY = "Handsfree is doing something right now. Try again when it has finished."
MAX_BODY = 700_000  # a file of files.MAX_EDIT, escaped
_CSP = (
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; "
    "img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
)


def state(h) -> dict:
    """Everything the page shows."""
    lessons = sorted(h.lessons.all(), key=lambda r: (-float(r.get("t", 0)),))
    config = h.tools.config()
    tools = h.tools.tools(all_=True)
    servers = []
    for name, spec in config["mcpServers"].items():
        s = h.tools.servers.get(name)
        servers.append(
            {
                "name": name,
                "kind": "server",
                "about": str(
                    spec.get("url") or " ".join([str(spec.get("command")), *map(str, spec.get("args") or [])])
                ),
                "on": h.tools.on(spec),
                "state": s.state if s else "off",
                "error": s.error if s else "",
                "tools": [
                    {"name": t.name, "about": t.description[:400], "reads": t.read_only, "allowed": t.allowed}
                    for t in tools
                    if t.server == name
                ],
            }
        )
    for name, spec in config["commands"].items():
        servers.append(
            {
                "name": name,
                "kind": "command",
                "about": " ".join(spec["run"]),
                "on": h.tools.on(spec),
                "state": "ready",
                "error": "",
                "tools": [
                    {"name": name, "about": spec["description"], "reads": False, "allowed": bool(spec.get("allow"))}
                ],
            }
        )
    return {
        "folder": str(h.root),
        "agents": read_text(h.agents),
        "memory": [{"app": a, "text": t} for a, t in h.remembered()],
        "settings": h.settings(),
        "cua": cua.find() or "",
        "problem": h.tools.problem,
        "lessons": [
            {k: r.get(k, "") for k in ("id", "app", "ask", "kind", "text", "source", "state", "wins", "losses", "t")}
            | {"score": round(score(r), 2)}
            for r in lessons
        ],
        "skills": [
            {
                "name": s.name,
                "description": s.description,
                "body": s.body,
                "apps": s.apps,
                "learned": s.learned,
                "shown": s.shown,
                "pinned": s.pinned,
                "on": s.enabled,
                "uses": s.uses,
                "wins": s.wins,
                "losses": s.losses,
                "files": s.files,
                "problem": s.problem,
            }
            for s in h.skills.all()
        ],
        "tools": servers,
        "files": files.listing(h),
        "live": h.thread.state(),
        "suggestions": h.review.waiting(),
        "review": h.review.last(),
        "jobs": [
            {
                "name": j.name,
                "when": j.when.words() if j.when else "",
                "request": j.request,
                "alone": j.alone,
                "on": j.enabled,
                "last": j.last,
                "due": j.due,
                "result": j.result,
                "problem": j.problem,
            }
            for j in h.schedule.all()
        ],
        "recent": [e.__dict__ for e in h.episodes()],
    }


async def change(h, op: str, d: dict, busy=lambda: False) -> str:
    """One change asked for on the page. Returns a line to show."""
    from . import SkillError, ToolError

    def text(key: str, limit: int = 20_000) -> str:
        v = d.get(key, "")
        if not isinstance(v, str) or len(v) > limit:
            raise ToolError(f"{key} is too long or not text")
        return v

    def names(key: str) -> list[str]:
        v = d.get(key) or []
        return [str(a) for a in v][:20] if isinstance(v, list) else []

    guarded = op == "files.save" and files.guarded(str(d.get("name")))
    if (op.startswith(("tools.", "job.")) or guarded) and busy():
        raise ToolError(BUSY)
    match op:
        case "agents.save":
            write_text(h.agents, text("text", 40_000).rstrip() + "\n")
            return "Saved. The next request follows it."
        case "memory.add":
            return "Saved." if h.remember(text("text", 1000), text("app", 80)) else "That is already there."
        case "memory.remove":
            h.unremember(text("app"), text("text"))
            return "Removed."
        case "settings":
            h.set(text("key"), d.get("on") is True)
            return "Saved."
        case "live.notes":
            if d.get("mark") != h.thread.state()["mark"]:
                raise ToolError("not saved: the notes changed since you opened them. Copy your text, then open this again")
            h.thread.save(text("text", 20_000))
            return "Saved."
        case "live.fresh":
            if busy():
                raise ToolError(BUSY)
            await (FRESH[0]() if FRESH[0] is not None else asyncio.to_thread(h.thread.fresh))
            return "New topic started."
        case "live.days":
            days = d.get("days")
            h.set_log_days(days if type(days) is int else 0)
            return "Saved."
        case "live.clear":
            h.thread.clear()
            return "The log is deleted."
        case "lesson.state":
            if d.get("state") not in ("on", "off", "removed") or not h.lessons.set_state(text("id"), d["state"]):
                raise ToolError("that lesson is no longer there")
            return {"on": "In use again.", "off": "Switched off.", "removed": "Removed. It will not be learned again."}[
                d["state"]
            ]
        case "lesson.edit":
            if not h.lessons.edit(text("id"), text("text", 2000)):
                raise ToolError("write something, or remove the lesson")
            return "Saved."
        case "lesson.add":
            if not text("text", 2000).strip():
                raise ToolError("write what it should do")
            h.teach(text("text", 2000), app=text("app", 80), ask=text("ask", 300))
            return "Saved."
        case "episode.judge":
            ep = next((e for e in h.episodes(200) if e.id == d.get("id")), None)
            if ep is None:
                raise ToolError("that request is no longer in the list")
            h.judge(ep, d.get("good") is True, text("said", 1000).strip())
            return "Noted." if d.get("good") is True else "Noted. It will not do it that way again."
        case "skill.save":
            new = d.get("new") is True
            old = h.skills.get(text("name", 200))
            s = h.skills.save(
                text("name", 200),
                text("description", 2000),
                text("body", 60_000),
                names("apps"),
                learned=bool(old and old.learned and not new),
                new=new,
            )
            return f"Saved {s.name}."
        case "skill.import":
            got = h.skills.add_from(text("path", 2000).strip())
            return "Added " + ", ".join(s.name for s in got) + "."
        case "skill.enable":
            h.skills.enable(text("name"), d.get("on") is True)
            return "In use." if d.get("on") is True else "Switched off."
        case "skill.pin":
            h.skills.pin(text("name"), d.get("on") is True)
            return "Kept as it is." if d.get("on") is True else "It may change it again."
        case "suggestion":
            row = h.review.answer(text("id"), d.get("yes") is True)
            return ("Added." if row["kind"] == "fact" else "Saved.") if d.get("yes") is True else "Dismissed."
        case "review":
            if busy():
                raise ToolError(BUSY)
            if REVIEW[0] is None:
                raise ToolError("this only works while Handsfree is running")
            done = await REVIEW[0]()
            if done["problem"]:
                raise ToolError(done["problem"])
            n, m = len(done["applied"]), done["suggested"]
            return f"Done: {n} change{'s' * (n != 1)}, {m} suggestion{'s' * (m != 1)}."
        case "job.save":
            new = d.get("new") is True
            job = h.schedule.save(
                text("name", 200), text("when", 100), text("request", 4000), d.get("alone") is True, new=new
            )
            return f"Saved. {job.when.words().capitalize()}."
        case "job.enable":
            h.schedule.set(text("name", 200), enabled=d.get("on") is True)
            return "Switched on." if d.get("on") is True else "Switched off."
        case "job.remove":
            h.schedule.remove(text("name", 200), h.skills.trash)
            return "Removed. A copy is in the trash folder."
        case "skill.remove":
            h.skills.remove(text("name"))
            return "Removed. A copy is in the trash folder."
        case "files.save":
            name = text("name", 1000)
            files.save(h, name, text("text", MAX_BODY), text("mark", 100))
            if name == "mcp.json":
                await h.tools.sync()
                return "Saved. Connecting..."
            if name == files.SETTINGS:
                return "Saved. Quit and open Handsfree Harness to use it."
            return "Saved."
        case "files.new":
            files.create(h, text("name", 1000).strip())
            return "Created."
        case "files.reveal":
            await files.reveal(h, text("name", 1000))
            return "Shown in Explorer."
        case "pack":
            to = await asyncio.to_thread(move.pack, h.root)
            await files.show(to)
            return "Packed, and shown in Explorer."
        case "cua.check":
            return await h.cua.check()
        case "tools.add":
            got = h.tools.add_json(text("json"))
            await h.tools.sync()
            return "Added " + ", ".join(got) + ". Connecting..."
        case "tools.command":
            import shlex

            try:
                run = shlex.split(text("run", 4000))
            except ValueError as exc:
                raise ToolError(f"that command cannot be read: {exc}") from None
            import re

            params = {k: k.replace("_", " ") for w in run for k in re.findall(r"\{(\w+)\}", w)}
            h.tools.add(
                text("name", 80),
                {"description": text("description", 1000), "run": run, "parameters": params},
                "commands",
            )
            return "Added."
        case "tools.enable":
            await h.tools.enable(text("name"), d.get("on") is True)
            return "Switched on." if d.get("on") is True else "Switched off."
        case "tools.remove":
            await h.tools.remove(text("name"))
            return "Removed."
        case "tools.allow":
            h.tools.allow(text("name"), text("tool"), d.get("on") is True)
            return "It runs without asking." if d.get("on") is True else "It asks first."
        case "tools.retry":
            server = h.tools.servers.pop(text("name"), None)
            if server is not None:
                await server.close()
            await h.tools.sync()
            return "Connecting..."
    raise SkillError(f"unknown change {op!r}")


def app(h, key: str, port: int, busy=lambda: False):
    from starlette.applications import Starlette
    from starlette.requests import Request
    from starlette.responses import HTMLResponse, JSONResponse
    from starlette.routing import Route

    hosts = {f"127.0.0.1:{port}", f"localhost:{port}"}
    headers = {"Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "Referrer-Policy": "no-referrer"}

    def refused(r: Request, keyed: bool = True) -> bool:
        if r.headers.get("host") not in hosts:
            return True  # a web page whose name was pointed at this computer
        origin = r.headers.get("origin")
        if origin and origin.removeprefix("http://") not in hosts:
            return True
        return keyed and not hmac.compare_digest(r.headers.get("x-key", "").encode(), key.encode())

    def no():
        return JSONResponse({"error": "Open this page again from Handsfree: Settings > Harness."}, 403, headers)

    async def page(r: Request):
        if refused(r, keyed=False):
            return no()
        return HTMLResponse(HTML.read_text("utf-8"), headers={**headers, "Content-Security-Policy": _CSP})

    async def get(r: Request):
        return no() if refused(r) else JSONResponse(state(h), headers=headers)

    async def file(r: Request):
        if refused(r):
            return no()
        try:
            return JSONResponse(files.read(h, r.query_params.get("name", "")), headers=headers)
        except (ValueError, OSError) as exc:
            why = str(exc) or type(exc).__name__
            return JSONResponse({"error": why[:1].upper() + why[1:]}, 400, headers)

    async def post(r: Request):
        if refused(r):
            return no()
        try:
            if int(r.headers.get("content-length") or 0) > MAX_BODY:
                raise ValueError("that is too large")
            d = await r.json()
            if not isinstance(d, dict):
                raise ValueError("bad request")
            said = await change(h, str(d.pop("op", "")), d, busy)
            if str(said).endswith("Connecting..."):
                job = asyncio.create_task(h.tools.settle())
                _JOBS.add(job)
                job.add_done_callback(_JOBS.discard)
        except (ValueError, OSError) as exc:  # SkillError and ToolError are ValueErrors
            why = str(exc) or type(exc).__name__
            return JSONResponse({"error": why[:1].upper() + why[1:]}, 400, headers)
        return JSONResponse({"said": said, "state": state(h)}, headers=headers)

    return Starlette(
        routes=[Route("/", page), Route("/state", get), Route("/file", file), Route("/change", post, methods=["POST"])],
    )


REVIEW: list = [None]  # async () -> dict: the engine's own review, so two never run at once
FRESH: list = [None]  # async () -> None: start a new Live topic in the running sessions
_JOBS: set[asyncio.Task] = set()
_RUNNING: list = []  # (uvicorn server, its task, harness)


async def start(cfg, busy=lambda: False, review=None, fresh=None) -> str | None:
    """Serve the page while the engine runs; its address, or None. A page
    that cannot start never keeps the engine from starting."""
    from . import open_harness

    h = open_harness(cfg)
    if h is None or not HTML.exists():
        return None
    import uvicorn

    REVIEW[0], FRESH[0] = review, fresh

    class Quiet(uvicorn.Server):
        @contextlib.contextmanager
        def capture_signals(self):  # the engine handles its own signals
            yield

    try:
        sock = socket.socket()
        sock.bind(("127.0.0.1", 0))
        port, key = sock.getsockname()[1], secrets.token_urlsafe(32)
        server = Quiet(
            uvicorn.Config(app(h, key, port, busy), log_level="critical", access_log=False, lifespan="off", ws="none")
        )
        task = asyncio.create_task(server.serve(sockets=[sock]), name="harness-page")
        _RUNNING.append((server, task, h))
        url = f"http://127.0.0.1:{port}/#{key}"
        write_json(h.root / "page.json", {"url": url})
        return url
    except OSError as exc:
        print(f"harness: no control page ({exc})", file=sys.stderr, flush=True)
        return None


async def stop() -> None:
    """The engine ends: the page, and every tool server it started."""
    while _RUNNING:
        server, task, h = _RUNNING.pop()
        server.should_exit = True
        await asyncio.wait([task], timeout=2)
        task.cancel()
        with contextlib.suppress(OSError):
            (h.root / "page.json").unlink(missing_ok=True)
        await h.tools.close()
        await h.cua.close()
