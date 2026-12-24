"""Settings > Models: what the app passes the engine is what runs."""

import asyncio
import http.server
import json
import threading

import pytest

from handsfree.config import CWD_CONFIG_UNTRUSTED, Config, load_config
from handsfree.live.minicpm import make_grounder
from handsfree.providers import get_provider
from handsfree.providers.base import ProviderError
from handsfree.server.session import Session


@pytest.fixture
def server():
    """An OpenAI-compatible server that serves one Qwen3-VL model."""
    seen = []

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            seen.append((self.path, self.headers.get("authorization")))
            body = json.dumps({"data": [{"id": "qwen3-vl:8b"}]}).encode()
            self.send_response(200)
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{s.server_port}/v1", seen
    s.shutdown()


@pytest.mark.parametrize("vendor", ["openai-compatible", "lmstudio", "ollama"])
def test_auto_is_the_model_the_server_serves(server, vendor):
    url, seen = server
    p = get_provider(f"{vendor}:auto", Config(base_urls={vendor: url}))
    asyncio.run(p.resolve_model())
    assert p.model == "qwen3-vl:8b" and p.name == f"{vendor}:qwen3-vl:8b"
    assert p.coordinate_space == "norm1000"  # decided by the real model, not by "auto"
    asyncio.run(p.resolve_model())
    assert len(seen) == 1  # asked once


def test_a_router_keeps_its_own_auto(server):
    p = get_provider("openrouter:auto", Config(base_urls={"openrouter": server[0]}))
    asyncio.run(p.resolve_model())
    assert p.model == "auto" and server[1] == []


def test_auto_with_no_server_says_so():
    p = get_provider("openai-compatible:auto", Config(base_urls={"openai-compatible": "http://127.0.0.1:9/v1"}))
    with pytest.raises(ProviderError, match="which model it serves"):
        asyncio.run(p.resolve_model())


def test_the_click_finder_takes_auto_too(server):
    g = make_grounder("minicpm:auto", Config(base_urls={"minicpm": server[0]}))

    async def post(url, *, headers, payload, base_url, timeout):
        return {"model": payload["model"]}

    g._post = post
    g._lora = False
    from handsfree.types import Frame

    f = Frame(jpeg=b"x", width=100, height=100, t=0.0)
    assert asyncio.run(g._ask(f, "Send"))["model"] == "qwen3-vl:8b"


def test_settings_win_over_the_config_file(tmp_path, monkeypatch):
    path = tmp_path / "config.toml"
    path.write_text(
        'provider = "openai-compatible:old"\nlive_planner = "old"\ngrounder = "minicpm:old"\n'
        'decider = "openai:gpt-6-luna"\n[base_urls]\nlocal-planner = "http://127.0.0.1:1/v1"\n'
    )
    # What ModelSetup.environment (Swift) sends; ModelSetupTests checks the names there.
    for name, value in {
        "PROVIDER": "openai-compatible:new",
        "LIVE_PLANNER": "",
        "GROUNDER": "",
        "DECIDER": "local",
        "LIVE_PLANNER_STEPS": "12",
        "LOCAL_OMNI_HEARS": "both",
        "LIVE_CLOUD_VOICE": "0",
        "LOCAL_PLANNER_BASE_URL": "http://127.0.0.1:2/v1",
        "STT_LOCAL_MODEL": "large",
    }.items():
        monkeypatch.setenv(f"HANDSFREE_{name}", value)
    cfg = load_config(path, app_provider="openai-compatible:new")
    assert cfg.provider == "openai-compatible:new"
    assert (cfg.live_planner, cfg.grounder, cfg.decider) == ("", "", "local")
    assert cfg.live_planner_steps == 12 and cfg.local_omni_hears == "both" and cfg.live_cloud_voice is False
    assert cfg.base_url("local-planner") == "http://127.0.0.1:2/v1" and cfg.stt_local_model == "large"


@pytest.mark.parametrize("owner, allowed, starts", [(True, True, True), (True, False, False), (False, True, False)])
def test_cloud_live_with_local_listening_needs_the_users_yes(monkeypatch, owner, allowed, starts):
    """Only the app that started the engine, and only once the user allowed it."""

    class WS:
        async def send(self, msg):
            pass

    async def run():
        cfg = Config(stt="whisper-local", live_provider="gemini-live:gemini-4-live", live_cloud_voice=allowed)
        s = Session(cfg, ws=WS())
        s.owner = owner
        monkeypatch.setattr(
            "handsfree.live.make_backend", lambda *a, **k: (_ for _ in ()).throw(RuntimeError("reached"))
        )
        with pytest.raises(Exception) as err:
            await s.live_start("gemini-live:gemini-4-live")
        return str(err.value)

    said = asyncio.run(run())
    assert ("voice stays on this Mac" not in said) is starts


def test_a_folder_config_cannot_allow_it():
    assert "live_cloud_voice" in CWD_CONFIG_UNTRUSTED
