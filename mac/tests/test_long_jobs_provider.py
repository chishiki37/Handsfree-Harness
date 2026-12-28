"""Long jobs on a provider of their own: Settings > Models names it as
live_planner at base_urls.local-planner, for every kind of Live."""

from __future__ import annotations

import asyncio
import json
from types import SimpleNamespace

import httpx
import pytest
from test_live_quick import backend

from handsfree.cli import _key_vendor
from handsfree.config import Config
from handsfree.live import local_omni
from handsfree.live.agent import LiveAgent
from handsfree.live.local_omni import LocalOmniBackend
from handsfree.providers import get_provider
from handsfree.providers.base import Message, ProviderError

SERVICE = "https://api.example.com/v1"


def config(**kw) -> Config:
    cfg = Config(live_planner="big", **kw)
    cfg.base_urls["local-planner"] = SERVICE
    return cfg


def test_a_hosted_live_model_hands_long_jobs_to_the_provider_picked_for_them():
    started = []

    async def start(text, *, user, provider):
        started.append((text, provider))
        return {"task_id": 1, "state": "active"}

    async def done(_):
        return None

    async def run(cfg, turn_based=False):
        agent = SimpleNamespace(
            s=SimpleNamespace(cfg=cfg, start=start), delegates=True, own_tasks=set(), tasks=set(), turn_based=turn_based
        )
        agent._long_jobs = lambda: LiveAgent._long_jobs(agent)
        agent._watch_delegate = done
        assert (await LiveAgent.tool_task(agent, "delegate", "tidy my downloads"))["ok"]

    asyncio.run(run(config()))
    asyncio.run(run(Config()))  # none picked: the planner they have
    asyncio.run(run(config(), turn_based=True))  # that backend uses it by itself
    assert [p for _, p in started] == ["local-planner:big", None, None]


def test_the_long_jobs_provider_uses_its_own_address_and_key(monkeypatch):
    monkeypatch.setenv("LOCAL_PLANNER_API_KEY", "theirs")
    monkeypatch.setenv("OPENAI_COMPATIBLE_API_KEY", "another")
    p = get_provider("local-planner:big", config())
    assert p.base_url == SERVICE and p.headers()["authorization"] == "Bearer theirs"
    assert _key_vendor("local-planner:big") is None  # a server may ask for none


def test_lives_key_never_goes_to_the_long_jobs_address():
    def made(**kw):
        return LocalOmniBackend("m", api_key="lives", base_url="https://live.example.com/v1", planner="big", **kw)

    b = made(planner_url=SERVICE)
    b._deep = True
    _, url, key = b._target()
    assert url == SERVICE and "authorization" not in b.headers(key)
    assert b.headers()["authorization"] == "Bearer lives"
    # The same server: the same key.
    same = made(planner_url="https://live.example.com/v1")
    same._deep = True
    assert same.headers(same._target()[2])["authorization"] == "Bearer lives"


NEWER = "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead."
NO_TEMP = "Unsupported value: 'temperature' does not support 0.2 with this model. Only the default (1) value is supported."


def picky(sent):
    """A service that takes only max_completion_tokens and no temperature."""

    def answer(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        sent.append(body)
        for field, why in (("max_tokens", NEWER), ("temperature", NO_TEMP)):
            if field in body:
                return httpx.Response(400, json={"error": {"message": why}})
        chunk = {"choices": [{"delta": {"content": "done"}}]}
        return httpx.Response(200, text=f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n")

    return answer


def test_a_service_with_newer_limits_is_asked_again_and_remembered(monkeypatch):
    sent = []

    async def run():
        from handsfree.providers import _http

        c = httpx.AsyncClient(transport=httpx.MockTransport(picky(sent)))
        monkeypatch.setattr(_http, "client", lambda base_url="": c)
        p = get_provider("local-planner:big", config())
        for _ in range(2):
            assert "".join([t async for t in p.stream([Message("user", "hi")], max_tokens=50)]) == "done"

    asyncio.run(run())
    assert len(sent) == 4  # two refusals, then right the first time
    assert sent[-1]["max_completion_tokens"] == 50 and "max_tokens" not in sent[-1]


def test_live_learns_the_newer_limits_too(monkeypatch):
    b, _ = backend(monkeypatch)
    url = b.base_url
    assert b._learn_limits(url, ProviderError(f"HTTP 400 from x: {NEWER}", status=400))
    assert b._learn_limits(url, ProviderError(f"HTTP 400 from x: {NO_TEMP}", status=400))
    assert not b._learn_limits(url, ProviderError(f"HTTP 400 from x: {NEWER}", status=400))  # once
    assert not b._learn_limits(url, ProviderError("HTTP 400 from x: bad image", status=400))
    p = b._payload()
    assert p["max_completion_tokens"] == b.max_tokens and "max_tokens" not in p and "temperature" not in p


@pytest.mark.parametrize("status, kept", [(401, True), (404, True), (503, False)])
def test_a_named_model_does_not_need_the_services_list(monkeypatch, status, kept):
    async def run():
        async def served(url, key):
            r = httpx.Response(status, request=httpx.Request("GET", url))
            r.raise_for_status()

        async def ok(*a, **k):
            return {}

        b = LocalOmniBackend("m", base_url="http://127.0.0.1:8080/v1", planner="big", planner_url=SERVICE)
        monkeypatch.setattr(b, "_served", served)
        monkeypatch.setattr(local_omni, "post_json", ok)
        await b.connect("", [])
        return b.planner

    assert (asyncio.run(run()) == "big") is kept
