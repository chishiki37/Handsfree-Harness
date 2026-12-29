"""OpenAI-compatible Chat Completions streaming: Ollama, LM Studio, vLLM, any
server that speaks /v1/chat/completions. OpenRouter subclasses this."""

from __future__ import annotations

import re
from typing import AsyncIterator, Sequence
from urllib.parse import urlsplit

from ..commands import model_space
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
# the planner's whole budget thinking and write no command, so every effort
# gets this much more room. The local Qwen still thinks after "none" and the
# template switches, and a vision turn can fill 600 tokens before it writes.
# Only a ceiling: a model that thinks less answers just as fast.
THINKING_ROOM = 2048
# Thinking off for chat templates: "thinking" (DeepSeek V3.1+, Kimi) and
# "enable_thinking" (Qwen3, GLM). Many servers (synthetic.new among them)
# ignore reasoning_effort "none" but honor these; llama.cpp and vLLM pass
# them to the template, where a name the template does not use is ignored.
TEMPLATE_THINK_OFF = {"thinking": False, "enable_thinking": False}
# Config values that mean thinking stays off. "no_think" is the local Qwen
# switch; a server that ignores that word still gets "none" and the template.
THINK_OFF_EFFORTS = frozenset({"none", "no_think", "off"})
SELF_HOSTED_VENDORS = frozenset({"openai-compatible", "lmstudio", "vllm", "ollama", "local-planner", "meetings"})
# Where servers stream a thinking model's reasoning (never shown or run).
REASONING_FIELDS = ("reasoning_content", "reasoning")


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
        elif self.reasoning_effort:
            effort = self.reasoning_effort.lower()
            if effort in THINK_OFF_EFFORTS:
                # "no_think" alone left this Qwen server thinking until the
                # planner wrote no command. "none" plus the template switches
                # ask it to stop; this server still thinks, so the command
                # still needs the extra room below.
                p["reasoning_effort"] = "none"
                p["chat_template_kwargs"] = dict(TEMPLATE_THINK_OFF)
                p["enable_thinking"] = False
                p["thinking"] = False
            else:
                p["reasoning_effort"] = self.reasoning_effort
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
                    async for text in self._stream_once(messages, images, max_tokens):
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
            async for text in self._stream_once(messages, images, max_tokens):
                yield text

    def _drop_rejected_limits(self, exc: ProviderError) -> bool:
        """True for an HTTP 400 or 422 that wants the newer name of the reply
        limit, or takes no temperature (OpenAI's newer models over Chat
        Completions). The refusal comes before any text; each is learned once."""
        if exc.status not in (400, 422):
            return False
        body = str(exc).partition(": ")[2].lower()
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
        self, messages: list[Message], images: Sequence[Frame], max_tokens: int
    ) -> AsyncIterator[str]:
        self.timing = StreamTiming()
        self.empty_reply_note = ""
        wrote = thought = 0
        finish = None
        async for ev in sse_json(
            f"{self.base_url}/chat/completions",
            headers=self.headers(),
            payload=self._fitted(self.payload(messages, images, max_tokens)),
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
                if choice.get("finish_reason") == "length":
                    self.timing.truncated = True
            usage = ev.get("usage")
            if usage:
                self.timing.input_tokens = usage.get("prompt_tokens")
                self.timing.output_tokens = usage.get("completion_tokens")
        self.timing.mark_done()
        if not wrote:
            self.empty_reply_note = empty_reply_note(finish, thought)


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
