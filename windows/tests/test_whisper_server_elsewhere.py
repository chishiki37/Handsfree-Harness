"""A Whisper server of your own on another machine: only the one you allowed,
only over https://, and never called "stays on this Mac"."""

import asyncio

import httpx
import pytest

from handsfree.audio.early import early_enabled
from handsfree.audio.local_speech import LocalSpeechError
from handsfree.audio.stt import (
    LocalURLError,
    LocalWhisper,
    make_stt,
    probe_local,
    server_id,
    voice_stays_local,
    voice_stays_yours,
    whisper_remote,
    whisper_url,
)
from handsfree.cli import serve_notes, voice_check
from handsfree.config import CWD_CONFIG_UNTRUSTED, Config, load_config
from handsfree.live import local_omni
from handsfree.safety import egress

URL = "https://gpu.example.net:8444/v1"
HOST = "gpu.example.net:8444"
SPEC = "whisper-local:whisper-large-v3-turbo"


def config(url=URL, allowed=HOST, **kw):
    cfg = Config(provider="fake:scripted", decider="local", stt=SPEC, stt_remote=allowed, **kw)
    cfg.base_urls["whisper-local"] = url
    return cfg


def test_only_the_allowed_https_server_passes():
    assert whisper_url(URL + "/", HOST) == URL
    assert whisper_url("https://GPU.example.net:8444/v1", HOST.upper()).endswith(":8444/v1")
    assert whisper_url("https://gpu.example.com/v1", "gpu.example.com:443") == "https://gpu.example.com/v1"
    assert whisper_url("http://127.0.0.1:8101/v1") == "http://127.0.0.1:8101/v1"  # a tunnel needs no leave
    for url, allowed in (
        (URL, ""),  # not allowed
        (URL, "gpu.example.net:9000"),  # another port
        (URL, "other.example.net:8444"),  # the address was changed since
        ("http://gpu.example.net:8444/v1", HOST),  # cleartext
        ("https://me:pw" + "@gpu.example.net:8444/v1", HOST),
        ("ftp://gpu.example.net:8444/v1", HOST),
        ("not a url", HOST),
        ("", ""),
    ):
        with pytest.raises(LocalURLError):
            whisper_url(url, allowed)
    assert server_id("https://127.0.0.1:8444/v1") == "" and server_id("https://[fd00::1]:8444/v1") == "[fd00::1]:8444"


def test_the_refusal_says_what_to_allow():
    with pytest.raises(LocalURLError, match='stt_remote = "gpu.example.net:8444"'):
        make_stt(SPEC, config(allowed=""))


def test_it_is_yours_but_does_not_stay_here():
    cfg = config()
    assert whisper_remote(cfg) == HOST
    assert voice_stays_yours(cfg) and not voice_stays_local(cfg)
    assert not egress.stt_is_local(cfg.stt, cfg)
    assert early_enabled(cfg)
    tunnel = config("http://127.0.0.1:8101/v1")
    assert whisper_remote(tunnel) == "" and voice_stays_local(tunnel) and egress.stt_is_local(tunnel.stt, tunnel)
    assert whisper_remote(Config(stt="openai:gpt-4o-mini-transcribe", stt_remote=HOST)) == ""


def test_live_on_your_own_model_takes_its_words(monkeypatch):
    cfg = config(local_omni_hears="stt")
    backend = local_omni.create("m", cfg)
    assert backend._stt.remote == HOST
    with pytest.raises(LocalURLError):
        local_omni.create("m", config(allowed="", local_omni_hears="stt"))


def serve(monkeypatch, handler):
    real = httpx.AsyncClient
    monkeypatch.setattr(
        LocalWhisper, "_client", lambda self: real(transport=httpx.MockTransport(handler), follow_redirects=False)
    )


def test_the_recording_goes_there_with_the_providers_key(monkeypatch):
    seen = []

    def handler(request):
        seen.append(request)
        return httpx.Response(200, json={"text": " open the Claude app "})

    serve(monkeypatch, handler)
    pcm = b"\x01\x00" * 8000
    assert asyncio.run(make_stt(SPEC, config()).transcribe(pcm, 16000)) == "open the Claude app"
    monkeypatch.setenv("WHISPER_SERVER_API_KEY", "sk-mine")
    asyncio.run(make_stt(SPEC, config()).transcribe(pcm, 16000))
    assert [str(r.url) for r in seen] == [URL + "/audio/transcriptions"] * 2
    assert "authorization" not in seen[0].headers and seen[1].headers["authorization"] == "Bearer sk-mine"
    assert b"whisper-large-v3-turbo" in seen[0].read()


@pytest.mark.parametrize(
    "answer, says",
    [
        (httpx.Response(307, headers={"location": "https://evil.example/"}), "redirected"),
        (httpx.Response(401, json={"error": "secret words"}), "refused"),
        (httpx.Response(500, text="secret words"), "HTTP 500"),
        (httpx.ConnectError("no route"), "not reached"),
    ],
)
def test_what_goes_wrong_is_said_briefly(monkeypatch, answer, says):
    calls = []

    def handler(request):
        calls.append(str(request.url))
        if isinstance(answer, Exception):
            raise answer
        return answer

    serve(monkeypatch, handler)
    with pytest.raises(LocalSpeechError) as got:
        asyncio.run(make_stt(SPEC, config()).transcribe(b"\0\0" * 800, 16000))
    assert says in str(got.value) and len(str(got.value)) <= 42 and "secret" not in str(got.value)
    assert calls == [URL + "/audio/transcriptions"]


def test_the_notes_and_the_check_name_the_server(monkeypatch):
    note = next(n for n in serve_notes(config()) if n.startswith("speech-to-text"))
    assert URL in note and "to that server" in note and "stays on this Mac" not in note
    assert any("refused" in n and "stt_remote" in n for n in serve_notes(config(allowed="")))
    line, fix = voice_check(config(), probe=lambda base: asyncio.sleep(0, "answers at " + base))
    assert HOST in line and "stays on this Mac" not in line and fix is None
    line, fix = voice_check(config(allowed=""))
    assert "REFUSED" in line and f"HANDSFREE_STT_REMOTE={HOST}" in fix
    assert asyncio.run(probe_local(URL)).startswith("REFUSED")


def test_the_setting_is_the_users_alone(monkeypatch, tmp_path):
    assert "stt_remote" in CWD_CONFIG_UNTRUSTED
    path = tmp_path / "config.toml"
    path.write_text(f'stt = "{SPEC}"\nstt_remote = "{HOST}"\n[base_urls]\nwhisper-local = "{URL}"\n')
    assert whisper_remote(load_config(path)) == HOST
    monkeypatch.setenv("HANDSFREE_STT_REMOTE", "")  # what the app sends when it is not allowed
    assert whisper_remote(load_config(path)) == ""


def test_the_session_says_so_and_a_company_does_not_get_the_voice():
    from handsfree.server.session import Session

    class WS:
        def __init__(self):
            self.sent = []

        async def send(self, m):
            self.sent.append(m)

    async def run(cfg):
        s = Session(cfg, ws=WS())
        with pytest.raises(Exception, match="voice"):
            await s.live_start()
        return " ".join(str(m) for m in s.ws.sent)

    assert f"only to your Whisper server at {HOST}" in asyncio.run(
        run(config(live_provider="gemini-live:gemini-4-live"))
    )
