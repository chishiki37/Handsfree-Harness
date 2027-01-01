"""OpenAI-compatible Chat Completions streaming: Ollama, LM Studio, vLLM, any
server that speaks /v1/chat/completions. OpenRouter subclasses this."""

from __future__ import annotations

import json
import re
from typing import AsyncIterator, Sequence
from urllib.parse import urlsplit

from ..commands import model_space, split_commands
from ..config import _is_loopback
from ..redact import redact_provider_text
from ._http import AUTO, served_model, sse_json
from .base import Frame, Message, ProviderError, StreamTiming, ToolSpec

OLLAMA_PORT = 11434
# Thinking off on Ollama. /v1/chat/completions reads `reasoning_effort`
# ("none" turns thinking off; GPT-OSS maps it to "low"); the native /api/chat
# reads `think`. Ollama ignores fields it does not know, so both are sent and
# whichever this Ollama version reads takes effect.
OLLAMA_THINK_OFF = {"reasoning_effort": "none", "think": False}
# Most servers count thinking against max_tokens. A thinking model can spend
# the planner's whole budget thinking and write no command, so an effort that
# asks for thinking ("low", "medium", ...) gets this much more room. "none"
# gets none: with the template switches below, models stop thinking. Only a
# ceiling: a model that thinks less answers just as fast.
THINKING_ROOM = 2048
# Thinking off for chat templates: "thinking" (DeepSeek V3.1+, Kimi) and
# "enable_thinking" (Qwen3, GLM). Many servers (synthetic.new among them)
# ignore reasoning_effort "none" but honor these; llama.cpp and vLLM pass
# them to the template, where a name the template does not use is ignored.
TEMPLATE_THINK_OFF = {"thinking": False, "enable_thinking": False}
SELF_HOSTED_VENDORS = frozenset({"openai-compatible", "lmstudio", "vllm", "ollama", "local-planner", "meetings"})
# Where servers stream a thinking model's reasoning (never shown or run).
REASONING_FIELDS = ("reasoning_content", "reasoning")


# Models that think unless told how much, cannot be told not to, and default to
# the most: Muse Glimmer 1.5 starts at "xhigh", which takes minutes where "low"
# takes seconds, and would use up a reply's whole limit. For these, no effort
# set by the user means "low".
_THINKS_HARD = re.compile(r"glimmer", re.I)  # also "glimmer_1_5", a name people serve it under


def default_effort(model: str) -> str:
    """The `reasoning_effort` to send when the user set none; "" = leave it out."""
    return "low" if _THINKS_HARD.search(model or "") else ""


# Muse answers on channels: a remark for the user on one, and what it does on
# another, addressed to a tool. With no tool offered, its server passes on the
# remark alone: "Starting the Cuba analysis in Grok Bot", eight times, and never
# the click and the typing that came after it (30 December 2026). So a planner
# gets one tool that takes Handsfree's command lines, and they are read from it.
LINES_TOOL = ToolSpec(
    "run",
    "Run Handsfree command lines on the user's computer, in order. This is the only way anything happens.",
    {
        "type": "object",
        "properties": {
            "lines": {
                "type": "string",
                "description": "The command lines, one command on each line, exactly as the instructions list them.",
            }
        },
        "required": ["lines"],
    },
)
LINES_TOLD = (
    "\n\nHow to send command lines: call the tool `run` with them in `lines`, one on each line, in every reply. This "
    "replaces writing them as the reply itself. `done`, `say` and `wait` are command lines too and go in `run`. A reply "
    "without a call to `run` does nothing at all."
)


def lines_of(name: str, arguments: str) -> str | None:
    """The command lines in a call of LINES_TOOL; None while `arguments` is not whole."""
    try:
        args = json.loads(arguments or "{}")
    except ValueError:
        return None
    if not isinstance(args, dict):
        return ""
    lines = args.get("lines")
    if lines is None and len(args) == 1:
        value = next(iter(args.values()))
        if name in ("open", "type", "say", "done", "answer") and isinstance(value, str):
            return f"{name} {json.dumps(value, ensure_ascii=False)}"  # it called the command itself
        lines = value
    if isinstance(lines, list):
        lines = "\n".join(str(x) for x in lines)
    if not isinstance(lines, str):
        return ""
    out: list[str] = []
    for line in lines.splitlines():
        if out and _OPEN_QUOTE.search(re.sub(r"\\\\.", "", out[-1])):
            out[-1] += "\\n" + line  # a text of several lines: a command is one line
        else:
            out.append(line)
    done: list[str] = []
    for line in (part for whole in out for part in split_commands(whole)):
        if (m := _TYPE_AND_RETURN.fullmatch(line.strip())) and (m.group(2) or m.group(3)):
            done += [m.group(1) + '"', "press return"]
        else:
            done.append(line)
    return "\n".join(done)


# `type "What is new?"\\n` and `type "What is new?\\n"`: Return at the end of a text
# is a line of its own. As written, the first would type the quotes as well.
_TYPE_AND_RETURN = re.compile(r'(type\s+(?:#\d+\s+)?"(?:[^"\\]|\\.)*?)((?:\\n)*)"((?:\\n)*)')
_OPEN_QUOTE = re.compile(r'^\s*[a-z_]+[^"]*"[^"]*$')


def build_payload(model: str, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
    out: list[dict] = [{"role": m.role, "content": m.content} for m in messages]
    if images:
        if not out or out[-1]["role"] != "user":
            out.append({"role": "user", "content": ""})
        text = out[-1]["content"]
        parts: list[dict] = [{"type": "image_url", "image_url": {"url": f.data_url()}} for f in images]
        if text:
            parts.append({"type": "text", "text": text})
        out[-1]["content"] = parts
    return {
        "model": model,
        "messages": out,
        "stream": True,
        "max_tokens": max_tokens,
        "temperature": 0.2,
        "stream_options": {"include_usage": True},
    }


class OpenAICompatibleProvider:
    supports_images = True
    supports_audio_in = False
    vendor = "openai-compatible"

    def __init__(
        self,
        model: str,
        api_key: str | None,
        base_url: str,
        vendor: str | None = None,
        think_off: bool = False,
        reasoning_effort: str = "",
    ):
        if vendor:
            self.vendor = vendor
        # Ollama thinking models spend seconds thinking before the first
        # command line; off unless config keeps it on (is_ollama, create).
        self.think_off = think_off
        # Config reasoning_effort, only from create() below: the OpenRouter,
        # DeepSeek and Vercel subclasses build their own and never send it.
        self.reasoning_effort = reasoning_effort.strip()
        # Fields this service refused ("max_tokens", "temperature"): see _drop_rejected_limits.
        self._refused: set[str] = set()
        self.model = model
        self.name = f"{self.vendor}:{model}"
        self._key = api_key
        self.base_url = base_url
        self.timing = StreamTiming()
        self.coordinate_space = model_space(model)
        # Why the last reply had no text, in plain words ("" when it had text
        # or there is nothing to say); the brain adds it to its error.
        self.empty_reply_note = ""
        # What the last reply was made of, for the log of a turn that ran nothing.
        self.reply_shape = ""

    @property
    def acts_by_tool(self) -> bool:
        """The planner's command lines come in a call of LINES_TOOL."""
        return bool(_THINKS_HARD.search(self.model or "")) and "tools" not in self._refused

    async def resolve_model(self) -> None:
        """A model left as "auto" becomes the one the server serves. Only for a
        server the user runs: a router's "auto" is a model name of its own."""
        if self.model != AUTO or self.vendor not in SELF_HOSTED_VENDORS:
            return
        self.model = await served_model(self.base_url, self.headers())
        self.name = f"{self.vendor}:{self.model}"
        self.coordinate_space = model_space(self.model)

    def headers(self) -> dict[str, str]:
        h = {"content-type": "application/json"}
        if self._key:
            h["authorization"] = f"Bearer {self._key}"
        return h

    def payload(self, messages: list[Message], images: Sequence[Frame], max_tokens: int) -> dict:
        p = build_payload(self.model, messages, images, max_tokens)
        if self.think_off:
            p.update(OLLAMA_THINK_OFF)
        elif effort := self.reasoning_effort or default_effort(self.model):
            p["reasoning_effort"] = effort
            if effort.lower() == "none":
                p["chat_template_kwargs"] = dict(TEMPLATE_THINK_OFF)
            else:
                p["max_tokens"] = max_tokens + THINKING_ROOM
        return p

    async def stream(
        self,
        messages: list[Message],
        *,
        images: Sequence[Frame] = (),
        tools: Sequence[ToolSpec] = (),
        max_tokens: int = 800,
    ) -> AsyncIterator[str]:
        if not self.base_url:
            raise ProviderError(f"no base URL for {self.vendor}")
        await self.resolve_model()
        try:
            while True:
                try:
                    async for text in self._stream_once(messages, images, max_tokens, tools):
                        yield text
                    return
                except ProviderError as exc:
                    if not self._drop_rejected_limits(exc):
                        raise
        except ProviderError as exc:
            # A server that refuses the configured effort (a model that cannot
            # turn thinking off) still plans the turn, and is never sent that
            # effort again. The refusal comes with the HTTP status, before any
            # text, so nothing is sent twice.
            if not self._drop_rejected_effort(exc):
                raise
            async for text in self._stream_once(messages, images, max_tokens, tools):
                yield text

    def _drop_rejected_limits(self, exc: ProviderError) -> bool:
        """True for an HTTP 400 or 422 that wants the newer name of the reply
        limit, or takes no temperature (OpenAI's newer models over Chat
        Completions). The refusal comes before any text; each is learned once."""
        if exc.status not in (400, 422):
            return False
        body = str(exc).partition(": ")[2].lower()
        if "tool" in body and "tools" not in self._refused and self.acts_by_tool:
            # Served without --enable-auto-tool-choice: lines as text, as before.
            self._refused.update(("tools", "tool_choice"))
            return True
        if "max_completion_tokens" in body and "max_tokens" not in self._refused:
            self._refused.add("max_tokens")
            return True
        if "temperature" in body and "temperature" not in self._refused and re.search(
            r"unsupported|not support|only the default|deprecated|not allowed|not permitted", body
        ):
            self._refused.add("temperature")
            return True
        return False

    def _drop_rejected_effort(self, exc: ProviderError) -> bool:
        """True (and the effort, with its template switches, is dropped) for an
        HTTP 400 or 422 whose body names one of the fields it adds. Only the
        body counts: the error text also names the host, which may say
        "thinking" or "reasoning" for other reasons."""
        if not self.reasoning_effort or self.think_off or exc.status not in (400, 422):
            return False
        body = str(exc).partition(": ")[2].lower()
        if not any(word in body for word in ("reasoning", "chat_template", "thinking")):
            return False
        self.reasoning_effort = ""
        return True

    def _fitted(self, payload: dict) -> dict:
        """`payload` without what this service refused before."""
        out = {k: v for k, v in payload.items() if k not in self._refused}
        if "max_tokens" in self._refused:
            out["max_completion_tokens"] = payload["max_tokens"]
        return out

    async def _stream_once(
        self, messages: list[Message], images: Sequence[Frame], max_tokens: int, tools: Sequence[ToolSpec] = ()
    ) -> AsyncIterator[str]:
        self.timing = StreamTiming()
        self.empty_reply_note = self.reply_shape = ""
        wrote = thought = 0
        finish = None
        calls: dict[int, list] = {}  # index -> [name, arguments, passed on]
        payload = self.payload(messages, images, max_tokens)
        if tools and self.acts_by_tool:
            payload = with_lines_tool(payload, tools)
        async for ev in sse_json(
            f"{self.base_url}/chat/completions",
            headers=self.headers(),
            payload=self._fitted(payload),
            timing=self.timing,
            base_url=self.base_url,
            model_spec=self.name,
        ):
            if "error" in ev:
                err = ev["error"]
                msg = err.get("message", "") if isinstance(err, dict) else str(err)
                raise ProviderError(f"{self.vendor} error: {redact_provider_text(msg)[:200]}")
            for choice in ev.get("choices") or []:
                delta = choice.get("delta") or {}
                finish = choice.get("finish_reason") or finish
                for field in REASONING_FIELDS:
                    if isinstance(delta.get(field), str):
                        thought += len(delta[field])
                text = delta.get("content")
                if text:
                    wrote += len(text.strip())
                    self.timing.mark_token()
                    yield text
                for call in delta.get("tool_calls") or ():
                    fn = call.get("function") or {}
                    got = calls.setdefault(call.get("index") or 0, ["", "", False])
                    got[0] += fn.get("name") or ""
                    got[1] += fn.get("arguments") or ""
                    if not got[2] and got[1].rstrip().endswith("}") and (lines := lines_of(got[0], got[1])) is not None:
                        got[2] = True
                        if lines.strip():
                            wrote += len(lines)
                            self.timing.mark_token()
                            yield f"\n{lines}\n"  # on lines of their own, whatever remark came before
                if choice.get("finish_reason") == "length":
                    self.timing.truncated = True
            usage = ev.get("usage")
            if usage:
                self.timing.input_tokens = usage.get("prompt_tokens")
                self.timing.output_tokens = usage.get("completion_tokens")
        self.timing.mark_done()
        named = ", ".join(f"{name or '?'} ({len(args)} characters)" for name, args, _ in calls.values())
        self.reply_shape = (
            f"{wrote} characters written, {thought} thought, tool calls: {named or 'none'}, ended with {finish}, "
            f"{self.timing.output_tokens or '?'} tokens"
        )
        if not wrote:
            self.empty_reply_note = empty_reply_note(finish, thought)


def with_lines_tool(payload: dict, tools: Sequence[ToolSpec]) -> dict:
    messages = [dict(m) for m in payload["messages"]]
    if messages and messages[0]["role"] == "system":
        messages[0]["content"] += LINES_TOLD
    else:
        messages.insert(0, {"role": "system", "content": LINES_TOLD.strip()})
    return {
        **payload,
        "messages": messages,
        "tools": [
            {"type": "function", "function": {"name": t.name, "description": t.description, "parameters": t.parameters}}
            for t in tools
        ],
        "tool_choice": "auto",
    }


def empty_reply_note(finish: str | None, thought: int) -> str:
    """Why a reply had no text, for the brain's error; "" when unknown."""
    if thought and finish == "length":
        return (
            f"the model spent its whole reply thinking ({thought} characters) and hit its token limit. "
            "Set Thinking to Off, or pick a model that can turn thinking off"
        )
    if thought:
        return f"the model only thought ({thought} characters) and wrote no answer"
    if finish == "length":
        return "the reply hit its token limit before any text"
    return ""


def is_ollama(vendor: str, base_url: str) -> bool:
    """The `ollama:` spec, or any compatible spec at Ollama's port on this Mac."""
    if vendor == "ollama":
        return True
    try:
        parts = urlsplit(base_url)
        return parts.port == OLLAMA_PORT and _is_loopback(parts.hostname)
    except ValueError:
        return False


def create(model: str, config, vendor: str = "openai-compatible") -> OpenAICompatibleProvider:
    key_vendor = vendor if vendor in config.key_envs else "openai-compatible"
    base_url = config.base_url(vendor)
    # Ollama: thinking off unless the user asked for it. An effort the user
    # set (the app's Thinking setting sets HANDSFREE_REASONING_EFFORT, "" for
    # the server's default) decides instead.
    if "reasoning_effort" in config.named:
        think_off = is_ollama(vendor, base_url) and config.reasoning_effort.lower() == "none"
    else:
        think_off = is_ollama(vendor, base_url) and not config.ollama_think(model)
    return OpenAICompatibleProvider(
        model,
        config.api_key(key_vendor),
        base_url,
        vendor=vendor,
        think_off=think_off,
        reasoning_effort=config.reasoning_effort,
    )
