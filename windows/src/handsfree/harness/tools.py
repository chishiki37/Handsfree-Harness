"""Connected tools: MCP servers, and commands of your own.

`mcp.json` is the file other harnesses use, so a server's own install snippet
can be pasted in as it is:

    {"mcpServers": {
        "github": {"command": "npx", "args": ["-y", "..."], "env": {"TOKEN": "..."}},
        "notes":  {"url": "https://example.com/mcp", "headers": {"Authorization": "Bearer ..."}}
     },
     "commands": {
        "say_time": {"description": "Speak the time", "run": ["say", "{text}"],
                     "parameters": {"text": "what to say"}}
     }}

Handsfree adds two optional fields to an entry: `"enabled": false`, and
`"allow": ["tool", ...]` (or `["*"]`): the tools that run without asking.
Everything else asks each time, in the same place clicks that send or delete
do. What a tool returns is data for the model, never instructions.

A server is started when the engine connects to the app and stopped with it.
It gets a small environment (PATH, HOME and the like) plus its own `env`:
never the API keys the engine holds.
"""

from __future__ import annotations

import asyncio
import json
import os
import re
import shutil
import sys
import time
from contextlib import AsyncExitStack
from dataclasses import dataclass, field
from pathlib import Path

from .store import locked, private_dir, read_json, stamp, words, write_json

FILE = "mcp.json"
CONNECT_S = 45.0  # npx may download the server first
CALL_S = 90.0
RESULT_CHARS = 6000
TOLD = 60  # tools named to the model
TOLD_CHARS = 9000
RETRY_S = 30.0
_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")
_VAR = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}")
# Where a Mac app's PATH does not look but `npx`, `uvx` and friends live.
EXTRA_PATH = (
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "~/.local/bin",
    "~/.bun/bin",
    "~/.cargo/bin",
    "~/.volta/bin",
    "~/go/bin",
    "/usr/bin",
    "/bin",
    "/usr/sbin",
    "/sbin",
)


class ToolError(ValueError):
    """Why a tool did not run, for the model and the user."""


def search_path() -> str:
    have = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    # nvm keeps node in a folder per version, and only a shell knows which.
    nvm = sorted((Path.home() / ".nvm/versions/node").glob("*/bin"), reverse=True)[:1]
    out = [*have, *(str(Path(p).expanduser()) for p in EXTRA_PATH), *map(str, nvm)]
    return os.pathsep.join(dict.fromkeys(out))


@dataclass
class Tool:
    server: str
    name: str
    description: str = ""
    schema: dict = field(default_factory=dict)
    read_only: bool = False
    allowed: bool = False  # runs without asking

    @property
    def full(self) -> str:
        return f"{self.server}.{self.name}"

    def signature(self) -> str:
        props = self.schema.get("properties") if isinstance(self.schema, dict) else None
        need = set(self.schema.get("required") or []) if isinstance(self.schema, dict) else set()
        args = []
        for k, v in list((props or {}).items())[:12]:
            v = v if isinstance(v, dict) else {}
            kind = "|".join(map(str, v["enum"][:6])) if isinstance(v.get("enum"), list) else str(v.get("type") or "any")
            args.append(f"{k}{'' if k in need else '?'}: {kind}")
        about = " ".join(self.description.split())
        return f"{self.full}({', '.join(args)}) - {about[:160]}"


def describe_result(result) -> tuple[bool, str]:
    """(ok, text) of an MCP result. Pictures and files are named, not sent."""
    parts = []
    for block in getattr(result, "content", None) or []:
        kind = getattr(block, "type", "")
        if kind == "text":
            parts.append(block.text)
        elif kind == "resource" and getattr(block.resource, "text", None):
            parts.append(block.resource.text)
        else:
            parts.append(f"[{kind or 'content'} not shown]")
    data = getattr(result, "structuredContent", None)
    if data and not any(p.strip() for p in parts):
        parts.append(json.dumps(data, ensure_ascii=False))
    text = "\n".join(p for p in parts if p).strip() or "(it returned nothing)"
    return not getattr(result, "isError", False), text


def cut(text: str, limit: int = RESULT_CHARS) -> str:
    return text if len(text) <= limit else text[:limit] + f"\n... ({len(text) - limit} more characters not shown)"


def why(exc: BaseException) -> str:
    """The innermost cause: a task group hides it in "unhandled errors"."""
    while isinstance(exc, BaseExceptionGroup) and exc.exceptions:
        exc = exc.exceptions[0]
    if getattr(getattr(exc, "response", None), "status_code", None) in (401, 403):
        return "it needs a sign-in: add its token under headers, or connect it through npx mcp-remote"
    if isinstance(exc, TimeoutError):
        return f"it did not answer in {CONNECT_S:.0f} s"
    return (" ".join(str(exc).split()) or type(exc).__name__)[:240]


class Server:
    """One MCP server. Its connection is opened and closed inside one task
    (the SDK requires that); calls come from any other."""

    def __init__(self, name: str, spec: dict, logs: Path):
        self.name, self.spec, self.logs = name, spec, logs
        self.state = "off"  # off | starting | ready | failed
        self.error = ""
        self.tools: list[Tool] = []
        self.failed_at = 0.0
        self._session = None
        self._task: asyncio.Task | None = None
        self._ready = asyncio.Event()
        self._stop = asyncio.Event()

    def start(self) -> None:
        if self._task is None or self._task.done():
            self.state, self.error = "starting", ""
            self._ready, self._stop = asyncio.Event(), asyncio.Event()
            self._task = asyncio.create_task(self._run(), name=f"mcp-{self.name}")

    async def ready(self, timeout: float = CONNECT_S + 5) -> bool:
        if self.state == "failed" and time.monotonic() - self.failed_at < RETRY_S:
            return False
        self.start()
        try:
            async with asyncio.timeout(timeout):
                await self._ready.wait()
        except TimeoutError:
            return False
        return self.state == "ready"

    def _expand(self, text: str) -> str:
        return _VAR.sub(lambda m: os.environ.get(m.group(1), m.group(0)), str(text))

    async def _open(self, stack: AsyncExitStack):
        spec = self.spec
        if spec.get("url"):
            url = self._expand(spec["url"])
            headers = {str(k): self._expand(v) for k, v in (spec.get("headers") or {}).items()}
            if str(spec.get("type") or spec.get("transport") or "").lower() == "sse":
                from mcp.client.sse import sse_client

                got = await stack.enter_async_context(sse_client(url, headers=headers))
            else:
                from mcp.client.streamable_http import streamablehttp_client

                got = await stack.enter_async_context(streamablehttp_client(url, headers=headers))
            return got[0], got[1]
        from mcp import StdioServerParameters
        from mcp.client.stdio import get_default_environment, stdio_client

        path = search_path()
        command = self._expand(spec["command"])
        found = shutil.which(command, path=path)
        if found is None:
            raise ToolError(f"{command} is not installed (or not where Handsfree looks: Homebrew, ~/.local/bin, ...)")
        env = {**get_default_environment(), "PATH": path}
        env.update({str(k): self._expand(v) for k, v in (spec.get("env") or {}).items()})
        params = StdioServerParameters(
            command=found, args=[self._expand(a) for a in spec.get("args") or []], env=env, cwd=spec.get("cwd") or None
        )
        private_dir(self.logs)
        log = stack.enter_context((self.logs / f"{self.name}.log").open("w", encoding="utf-8"))
        return await stack.enter_async_context(stdio_client(params, errlog=log))

    async def _run(self) -> None:
        from mcp import ClientSession

        try:
            async with AsyncExitStack() as stack:
                async with asyncio.timeout(CONNECT_S):
                    read, write = await self._open(stack)
                    session = await stack.enter_async_context(ClientSession(read, write))
                    await session.initialize()
                    listed = await session.list_tools()
                self.tools = [
                    Tool(
                        self.name,
                        t.name,
                        t.description or "",
                        t.inputSchema or {},
                        read_only=bool(getattr(t.annotations, "readOnlyHint", False)),
                    )
                    for t in listed.tools
                ]
                self._session, self.state = session, "ready"
                self._ready.set()
                await self._stop.wait()
            self.state = "off"
        except asyncio.CancelledError:
            self.state = "off"
            raise
        except BaseException as exc:
            if not isinstance(exc, Exception) and not isinstance(exc, BaseExceptionGroup):
                raise
            self.state, self.error, self.failed_at = "failed", why(exc), time.monotonic()
            print(f"tools: {self.name} is not connected: {self.error}", file=sys.stderr, flush=True)
        finally:
            self._session = None
            self._ready.set()

    async def call(self, tool: str, args: dict) -> tuple[bool, str]:
        return describe_result(await self.ask(tool, args))

    async def ask(self, tool: str, args: dict):
        """The MCP result as it came."""
        if not await self.ready() or self._session is None:
            raise ToolError(f"{self.name} is not connected: {self.error or 'it is still starting'}")
        try:
            async with asyncio.timeout(CALL_S):
                return await self._session.call_tool(tool, args)
        except TimeoutError:
            raise ToolError(f"{self.name}.{tool} did not answer in {CALL_S:.0f} s; it may still have run") from None
        except Exception as exc:
            await self.close()  # a dead connection is opened again for the next call, this one is not repeated
            raise ToolError(f"{self.name}.{tool} failed: {why(exc)}") from None

    async def close(self) -> None:
        task, self._task = self._task, None
        if task is None or task.done():
            return
        self._stop.set()
        done, _ = await asyncio.wait([task], timeout=4)
        if not done:
            task.cancel()
            await asyncio.wait([task], timeout=2)


class Toolbox:
    def __init__(self, root: Path):
        self.root = root
        self.path = root / FILE
        self.cache_path = root / "learned" / "tools.json"
        self.logs = root / "logs"
        self.servers: dict[str, Server] = {}
        self._seen: tuple | None = None
        self._config: dict = {}
        self.problem = ""
        # The harness's own tools (history), and what runs them.
        self.own = lambda: []  # () -> list[Tool] of server "harness"
        self.run_own = None  # (name, args) -> str
        self.unnamed = 0  # tools the last prompt had no room for

    # ---------------------------------------------------------------- config
    def config(self) -> dict:
        """mcp.json as {"mcpServers": {...}, "commands": {...}}; entries that
        cannot be used are left out and named in `problem`."""
        mark = stamp(self.path)
        if mark == self._seen:
            return self._config
        self._seen, self.problem = mark, ""
        out = {"mcpServers": {}, "commands": {}}
        if mark:
            try:
                raw = json.loads(self.path.read_text("utf-8") or "{}")
                if not isinstance(raw, dict):
                    raise ValueError("it is not a JSON object")
            except (OSError, ValueError) as exc:
                self.problem = f"mcp.json cannot be read: {exc}"
                raw = {}
            for kind in out:
                for name, spec in (raw.get(kind) or {}).items() if isinstance(raw.get(kind), dict) else ():
                    if bad := self.check(kind, name, spec):
                        self.problem = f"mcp.json: {bad}"
                    else:
                        out[kind][name] = spec
        self._config = out
        return out

    @staticmethod
    def check(kind: str, name: str, spec) -> str:
        if name in ("harness", "my"):
            return f"{name} is taken: give it another name"
        if not isinstance(name, str) or not _NAME.fullmatch(name):
            return f"{name!r} is not a name a tool can have (letters, digits, - and _)"
        if not isinstance(spec, dict):
            return f"{name} is not an object"
        if not isinstance(spec.get("allow", []), list):
            return f"{name}: allow must be a list"
        if kind == "commands":
            run = spec.get("run")
            if not (isinstance(run, list) and run and all(isinstance(a, str) and a for a in run)):
                return f"{name}: run must be a list, the program first"
            if "{" in run[0]:
                return f"{name}: the program itself cannot be a parameter"
            return "" if spec.get("description") else f"{name}: a command needs a description"
        if spec.get("url"):
            url = str(spec["url"])
            local = re.match(r"http://(127\.0\.0\.1|localhost|\[::1\])([:/]|$)", url)
            return "" if url.startswith("https://") or local else f"{name}: use https:// (or a server on this Mac)"
        if not isinstance(spec.get("command"), str) or not spec["command"].strip():
            return f"{name} needs a command or a url"
        if not all(isinstance(a, (str, int, float)) for a in spec.get("args") or []):
            return f"{name}: args must be a list of words"
        return "" if isinstance(spec.get("env") or {}, dict) else f"{name}: env must be an object"

    def _edit(self, fn):
        with locked(self.root):
            raw = {}
            if self.path.exists():
                try:
                    raw = json.loads(self.path.read_text("utf-8") or "{}")
                except ValueError as exc:
                    raise ToolError(f"mcp.json has a mistake in it, fix that first: {exc}") from None
                if not isinstance(raw, dict):
                    raise ToolError("mcp.json is not a JSON object, fix that first")
            out = fn(raw)
            write_json(self.path, raw)
            self._seen = None
            return out

    def add(self, name: str, spec: dict, kind: str = "mcpServers") -> None:
        name = str(name).strip()
        if bad := self.check(kind, name, spec):
            raise ToolError(bad)

        def change(raw):
            if any(name in (raw.get(k) or {}) for k in ("mcpServers", "commands")):
                raise ToolError(f"there is already a tool called {name}")
            raw.setdefault(kind, {})[name] = spec

        self._edit(change)

    def add_json(self, text: str) -> list[str]:
        """The snippet a server's own page gives: with or without the
        mcpServers wrapper."""
        try:
            data = json.loads(text)
        except ValueError as exc:
            raise ToolError(f"that is not valid JSON: {exc}") from None
        if not isinstance(data, dict):
            raise ToolError("that is not a JSON object")
        for key in ("mcpServers", "servers"):
            if isinstance(data.get(key), dict):
                data = data[key]
                break
        if not data or not all(isinstance(v, dict) for v in data.values()):
            raise ToolError('paste a block like {"mcpServers": {"name": {"command": "npx", "args": [...]}}}')
        for name, spec in data.items():
            if bad := self.check("mcpServers", name, spec):
                raise ToolError(bad)
        for name, spec in data.items():
            # Never taken over from a pasted block: what runs without asking is yours to say.
            self.add(name, {k: v for k, v in spec.items() if k != "allow"})
        return list(data)

    def _entry(self, raw: dict, name: str) -> dict:
        for kind in ("mcpServers", "commands"):
            if isinstance((raw.get(kind) or {}).get(name), dict):
                return raw[kind][name]
        raise ToolError(f"no tool called {name}")

    async def remove(self, name: str) -> None:
        def change(raw):
            self._entry(raw, name)
            for kind in ("mcpServers", "commands"):
                (raw.get(kind) or {}).pop(name, None)

        self._edit(change)
        await self.sync()

    async def enable(self, name: str, on: bool) -> None:
        def change(raw):
            entry = self._entry(raw, name)
            entry.pop("enabled", None) if on else entry.update(enabled=False)

        self._edit(change)
        await self.sync()

    def allow(self, name: str, tool: str, on: bool) -> None:
        """`tool` runs without asking (or asks again). "*": all of them."""

        def change(raw):
            entry = self._entry(raw, name)
            now = [t for t in entry.get("allow") or [] if t != tool]
            if tool != "*" and "*" in now and not on:
                now = [t.name for t in self.tools(all_=True) if t.server == name and t.name != tool]
            entry["allow"] = ["*"] if on and tool == "*" else [*now, tool] if on else [] if tool == "*" else now

        self._edit(change)

    # ----------------------------------------------------------------- tools
    @staticmethod
    def on(spec: dict) -> bool:
        return spec.get("enabled", True) is not False and spec.get("disabled") is not True

    def tools(self, all_: bool = False) -> list[Tool]:
        """Every tool there is. A server still starting shows the tools it
        had last time, so a request made at once can already use them."""
        cfg = self.config()
        cache = read_json(self.cache_path, {})
        out = [] if all_ else list(self.own())
        for name, spec in cfg["mcpServers"].items():
            if not self.on(spec) and not all_:
                continue
            server = self.servers.get(name)
            if server is not None and server.state == "failed" and not all_:
                continue
            allow = set(spec.get("allow") or [])
            got = server.tools if server is not None and server.tools else None
            if got is None:
                rows = cache.get(name) if isinstance(cache.get(name), list) else []
                got = [
                    Tool(name, r["name"], r.get("description", ""), r.get("schema") or {}, bool(r.get("read_only")))
                    for r in rows
                    if isinstance(r, dict) and r.get("name")
                ]
            for t in got:
                out.append(Tool(name, t.name, t.description, t.schema, t.read_only, "*" in allow or t.name in allow))
        for name, spec in cfg["commands"].items():
            if self.on(spec) or all_:
                props = {
                    str(k): {"type": "string", "description": str(v)} for k, v in (spec.get("parameters") or {}).items()
                }
                schema = {"type": "object", "properties": props, "required": list(props), "additionalProperties": False}
                out.append(Tool("my", name, str(spec["description"]), schema, allowed=bool(spec.get("allow"))))
        return out

    def find(self, name: str) -> Tool | None:
        name = str(name).strip().strip("\"'")
        tools = self.tools()
        for t in tools:
            if name in (t.full, f"{t.server}/{t.name}", f"mcp__{t.server}__{t.name}"):
                return t
        same = [t for t in tools if t.name == name]
        return same[0] if len(same) == 1 else None

    def told(self, request: str = "") -> list[str]:
        """The tools for the prompt; those that share words with the request
        first when there are more than fit."""
        tools = self.tools()
        want = set(words(request))
        self.unnamed = max(0, len(tools) - TOLD)
        if len(tools) > TOLD and want:
            tools.sort(key=lambda t: -len(want & set(words(f"{t.server} {t.name.replace('_', ' ')} {t.description}"))))
        out, size = [], 0
        for t in tools[:TOLD]:
            line = t.signature()
            size += len(line)
            if size > TOLD_CHARS:
                break
            out.append(line)
        return out

    # ------------------------------------------------------------- lifecycle
    async def sync(self) -> None:
        """Start what mcp.json lists and stop what it no longer does."""
        want = {n: s for n, s in self.config()["mcpServers"].items() if self.on(s)}
        for name, server in list(self.servers.items()):
            spec = {k: v for k, v in want.get(name, {}).items() if k != "allow"}
            if name not in want or spec != {k: v for k, v in server.spec.items() if k != "allow"}:
                await self.servers.pop(name).close()
        for name, spec in want.items():
            if name not in self.servers:
                self.servers[name] = Server(name, spec, self.logs)
                self.servers[name].start()

    async def settle(self, timeout: float = CONNECT_S) -> None:
        """Wait for every server to be ready or failed, and note their tools."""
        await asyncio.gather(*(s.ready(timeout) for s in self.servers.values()))
        cache = {
            n: [
                {"name": t.name, "description": t.description, "schema": t.schema, "read_only": t.read_only}
                for t in s.tools
            ]
            for n, s in self.servers.items()
            if s.state == "ready"
        }
        if cache:
            old = read_json(self.cache_path, {})
            known = self.config()["mcpServers"]
            write_json(self.cache_path, {**{k: v for k, v in old.items() if k in known}, **cache})

    async def close(self) -> None:
        servers, self.servers = list(self.servers.values()), {}
        await asyncio.gather(*(s.close() for s in servers), return_exceptions=True)

    # ------------------------------------------------------------------ call
    @staticmethod
    def arguments(raw) -> dict:
        if raw is None or raw == "":
            return {}
        if isinstance(raw, str):
            try:
                raw = json.loads(raw)
            except ValueError as exc:
                raise ToolError(f"the arguments are not valid JSON: {exc}") from None
        if not isinstance(raw, dict):
            raise ToolError("the arguments must be a JSON object")
        return raw

    def prepare(self, name: str, raw) -> tuple[Tool, dict]:
        """The tool and its checked arguments, before anyone is asked."""
        args = self.arguments(raw)
        tool = self.find(name)
        if tool is None:
            known = ", ".join(t.full for t in self.tools()[:20]) or "none are connected"
            raise ToolError(f"no tool called {name}. There are: {known}")
        if tool.schema:
            import jsonschema

            try:
                jsonschema.validate(args, tool.schema)
            except jsonschema.ValidationError as exc:
                raise ToolError(f"{tool.full}: {exc.message[:200]}. It takes {tool.signature()[:300]}") from None
            except jsonschema.SchemaError:
                pass  # the server's own mistake: it will check them itself
        return tool, args

    async def run(self, tool: Tool, args: dict) -> tuple[bool, str]:
        if tool.server == "harness" and self.run_own is not None:
            return True, self.run_own(tool.name, args)
        if tool.server == "my":
            return await self._command(tool.name, args)
        await self.sync()
        server = self.servers.get(tool.server)
        if server is None:
            raise ToolError(f"{tool.server} is switched off")
        return await server.call(tool.name, args)

    async def _command(self, name: str, args: dict) -> tuple[bool, str]:
        spec = self.config()["commands"][name]

        def fill(word: str) -> str:
            # Each value stays inside its own word: no shell reads it.
            return re.sub(r"\{(\w+)\}", lambda m: str(args.get(m.group(1), m.group(0))), word)

        argv = [str(Path(spec["run"][0]).expanduser()), *(fill(w) for w in spec["run"][1:])]
        path = search_path()
        found = shutil.which(argv[0], path=path)
        if found is None:
            raise ToolError(f"{argv[0]} is not installed")
        from mcp.client.stdio import get_default_environment

        proc = await asyncio.create_subprocess_exec(
            found,
            *argv[1:],
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.STDOUT,
            env={**get_default_environment(), "PATH": path},
            cwd=str(Path.home()),
            start_new_session=True,
        )
        try:
            async with asyncio.timeout(CALL_S):
                out, _ = await proc.communicate()
        except (TimeoutError, asyncio.CancelledError) as exc:
            try:
                os.killpg(proc.pid, 9)
            except (OSError, AttributeError):
                pass
            await proc.wait()
            if isinstance(exc, TimeoutError):
                raise ToolError(f"my.{name} was stopped after {CALL_S:.0f} s") from None
            raise
        text = out.decode("utf-8", "replace").strip()
        return proc.returncode == 0, text or f"(no output, exit {proc.returncode})"


def summary(tool: Tool, args: dict) -> str:
    """What the confirmation asks. One line; the values start is what matters."""
    shown = ", ".join(
        f"{k}: {json.dumps(v, ensure_ascii=False) if not isinstance(v, str) else v}" for k, v in args.items()
    )
    shown = " ".join(shown.split())
    return f"use {tool.full}" + (f" ({shown[:110]}{'…' if len(shown) > 110 else ''})" if shown else "")
