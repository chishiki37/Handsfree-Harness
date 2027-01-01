"""Full-duplex Live on MiniCPM-o (live/duplex.py, live/composite.py).

Offline, but over a real WebSocket: `Server` below stands in for SGLang-Omni and
vLLM-Omni and is strict about what their docs ask for (order of sound, one
picture per second, results only for calls it made). Beats are shortened
(`beat_s`) so a session of many seconds takes a moment."""

import array
import asyncio
import base64
import json
import math
from io import BytesIO
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

import pytest
from PIL import Image, ImageDraw
from websockets.asyncio.server import serve
from websockets.datastructures import Headers
from websockets.http11 import Response

from handsfree.config import Config, ConfigError, load_config
from handsfree.live import agent as agent_module
from handsfree.live import composite, duplex, make_backend
from handsfree.live.agent import CATCHING_UP, STILL_TALKING, LiveAgent
from handsfree.live.base import LiveEvent
from handsfree.live.composite import HEIGHT, WIDTH, WINDOW_W, Composer, View
from handsfree.live.local import LocalRealtimeBackend
from handsfree.providers.base import ProviderError
from handsfree.server.session import Session
from handsfree.types import Frame, ToolSpec

TOOL = ToolSpec("act", "Do it.", {"type": "object", "properties": {"lines": {"type": "array"}}, "required": ["lines"]})
MODEL = "MiniCPM-o-5_5-NVFP4"


def jpeg(size=(1280, 800), color=(200, 200, 200), dot=None) -> bytes:
    im = Image.new("RGB", size, color)
    if dot:
        ImageDraw.Draw(im).rectangle(dot, fill=(0, 0, 255))
    buf = BytesIO()
    im.save(buf, "JPEG", quality=95)
    return buf.getvalue()


def frame(**kw) -> Frame:
    return Frame(jpeg(**kw), 1280, 800, 0.0, seq=1, meta={})


def tone(ms: int, level: float = 0.3, rate: int = 24000) -> bytes:
    n = rate * ms // 1000
    return array.array("h", (int(level * 32767 * math.sin(i / 7)) for i in range(n))).tobytes()


class Server:
    """One real-time server on loopback. `slow`: seconds it works on each beat."""

    def __init__(self, kind="sglang", *, slow=0.0, script=None):
        self.kind, self.slow, self.script = kind, slow, script or {}
        self.sound: list[bytes] = []  # each second it finished, across sessions
        self.pictures: list[bytes] = []
        self.sessions: list[dict] = []
        self.results: list[dict] = []
        self.texts: list[str] = []
        self.cancels = 0
        self.closes = 0
        self.problems: list[str] = []
        self.hang_up_after: set[int] = set()  # total beats after which the connection breaks
        self.skip_receipt_at: set[int] = set()
        self.refuse = False
        self.mute = False  # a deployment without speech stages
        self.live = 0

    async def __aenter__(self):
        self._srv = await serve(self._talk, "127.0.0.1", 0, process_request=self._http, max_size=None)
        self.port = self._srv.sockets[0].getsockname()[1]
        self.base = f"http://127.0.0.1:{self.port}/v1"
        return self

    async def __aexit__(self, *a):
        self._srv.close()
        await self._srv.wait_closed()

    def _http(self, conn, request):
        path = urlsplit(request.path).path
        if path.endswith("/capabilities"):
            if self.kind == "sglang":
                body = {"native_full_duplex": True, "input_image_format": {"max_slice_nums": 9}}
            elif self.kind == "turns":
                body = {"native_full_duplex": False}
            else:
                return conn.respond(404, "no")
            raw = json.dumps(body).encode()
            return Response(200, "OK", Headers({"Content-Length": str(len(raw)), "Connection": "close"}), raw)
        if self.kind == "chat" or self.refuse:
            return conn.respond(404, "no")
        return None

    async def _talk(self, ws):
        self.live += 1
        try:
            await (self._sglang if self.kind == "sglang" else self._vllm)(ws)
        except Exception as exc:
            if "ConnectionClosed" not in type(exc).__name__ and str(exc) != "gone":
                self.problems.append(repr(exc))
        finally:
            self.live -= 1

    async def _say(self, ws, n):
        for ev in self.script.get(n, ()):
            if ev.get("type") == "response.function_call_arguments.done":
                self.calls.add(ev["call_id"])
            await ws.send(json.dumps(ev))

    def _item(self, item):
        if item["type"] == "message":
            if self.kind != "sglang":
                self.problems.append("vLLM-Omni takes no text")
            self.texts.append(item["content"][0]["text"])
            return
        if item["call_id"] not in self.calls:
            self.problems.append(f"a result for {item['call_id']}, which this session did not call")
        self.calls.discard(item["call_id"])
        if not item["output"].strip() or len(item["output"]) > 3000:
            self.problems.append("result size")
        self.results.append({"call_id": item["call_id"], "output": item["output"]})

    async def _done(self, ws, n, sound, picture):
        await asyncio.sleep(self.slow)
        self.sound.append(sound)
        self.pictures.append(picture)
        total = len(self.sound)
        await self._say(ws, total)
        if total in self.hang_up_after:
            self.hang_up_after.discard(total)
            self.sound.pop(), self.pictures.pop()  # it never said that it was done with this one
            ws.transport.abort()
            await asyncio.sleep(0)
            raise ConnectionError("gone")
        if total in self.skip_receipt_at:
            self.skip_receipt_at.discard(total)
            n += 1
        if self.kind == "sglang":
            await ws.send(json.dumps({"type": "sglang.unit.done", "unit_id": f"unit_{n - 1}"}))
        else:
            await ws.send(json.dumps({"type": "input_audio_buffer.processed", "input_index": n, "units": []}))

    async def _sglang(self, ws):
        self.calls = set()
        await ws.send(json.dumps({"type": "session.created", "session": {"sglang": {}}}))
        first = json.loads(await ws.recv())
        assert first["type"] == "session.update"
        self.sessions.append(first["session"])
        await ws.send(json.dumps({"type": "session.updated"}))
        seq, n, buf, images = 0, 0, b"", {}
        async for raw in ws:
            ev = json.loads(raw)
            assert ev["event_id"]
            kind = ev["type"]
            if kind == "sglang.input_image.append":
                images[int(ev["sglang"]["t_ms"] // 1000)] = base64.b64decode(ev["image"])
            elif kind == "input_audio_buffer.append":
                if ev["sglang"]["seq"] != seq:
                    self.problems.append(f"sound {ev['sglang']['seq']} where {seq} was due")
                seq += 1
                buf += base64.b64decode(ev["audio"])
                while len(buf) >= 32000:
                    if n not in images:
                        self.problems.append(f"no picture for second {n}")
                    sound, buf = buf[:32000], buf[32000:]
                    n += 1
                    await self._done(ws, n, sound, images.pop(n - 1, b""))
            elif kind == "conversation.item.create":
                self._item(ev["item"])
            elif kind == "response.cancel":
                self.cancels += 1
            elif kind == "session.close":
                self.closes += 1
                return
            else:
                self.problems.append(kind)

    async def _vllm(self, ws):
        self.calls = set()
        q = parse_qs(urlsplit(ws.request.path).query)
        assert q["duplex"] == ["1"] and q["autostart"] == ["0"]
        first = json.loads(await ws.recv())
        self.sessions.append(first["session"])
        assert first["session"]["extra_body"]["clock"] == "input"
        if self.mute and "audio" in first["session"]["modalities"]:
            why = "Deployment does not support output modalities: audio"
            await ws.send(json.dumps({"type": "error", "error": {"code": "invalid_session_config", "message": why}}))
            return
        await ws.send(json.dumps({"type": "session.created"}))
        n = 0
        async for raw in ws:
            ev = json.loads(raw)
            kind = ev["type"]
            if kind == "input_audio_buffer.append":
                n += 1
                sound = base64.b64decode(ev["audio"])
                if len(sound) != 32000 or len(ev["video_frames"]) != 1 or ev["audio_end_ms"] != n * 1000:
                    self.problems.append(f"second {n} is malformed")
                await self._done(ws, n, sound, base64.b64decode(ev["video_frames"][0]))
            elif kind == "conversation.item.create":
                self._item(ev["item"])
            elif kind == "response.cancel":
                self.cancels += 1
            elif kind == "session.close":
                self.closes += 1
                return
            else:
                self.problems.append(kind)


def backend(server, **kw) -> duplex.MiniCPMDuplexBackend:
    kw.setdefault("beat_s", 0.04)
    b = duplex.MiniCPMDuplexBackend(MODEL, base_url=server.base, **kw)
    shown = frame()

    async def view():
        return View(shown)

    b.view = view
    return b


async def until(true, timeout=8.0):
    async with asyncio.timeout(timeout):
        while not true():
            await asyncio.sleep(0.01)


async def drain(b) -> list[LiveEvent]:
    out = []
    while not b._q.empty():
        out.append(b._q.get_nowait())
    return out


def numbered(b, count):
    """Puts `count` seconds of sound in, each holding its own number."""
    for i in range(1, count + 1):
        b._mic += array.array("h", [i] * 16000).tobytes()


def numbers(server) -> list[int]:
    return [n for s in server.sound if (n := array.array("h", s)[0])]


# ---------------------------------------------------------------- which backend


def test_a_minicpm_o_model_is_full_duplex_and_any_other_is_not():
    cfg = Config(base_urls={"local-realtime": "http://127.0.0.1:9/v1"}, stt="off")
    assert isinstance(make_backend(f"local-realtime:{MODEL}", cfg), duplex.MiniCPMDuplexBackend)
    assert isinstance(make_backend("local-realtime:qwen3-omni", cfg), LocalRealtimeBackend)
    cfg.live_duplex = "on"
    assert isinstance(make_backend("local-realtime:my-model", cfg), duplex.MiniCPMDuplexBackend)
    cfg.live_duplex = "off"
    assert isinstance(make_backend(f"local-realtime:{MODEL}", cfg), LocalRealtimeBackend)


def test_the_voice_is_written_down_only_by_the_users_own_speech_model():
    cfg = Config(base_urls={"local-realtime": "http://127.0.0.1:9/v1"}, stt="openai:gpt-4o-mini-transcribe")
    assert make_backend(f"local-realtime:{MODEL}", cfg)._stt is None
    cfg.stt = "whisper-local"
    cfg.base_urls["whisper-local"] = "http://127.0.0.1:18081/v1"
    assert make_backend(f"local-realtime:{MODEL}", cfg)._stt is not None


@pytest.mark.parametrize(
    "line",
    [
        'live_duplex = "maybe"',
        'live_duplex_server = "ollama"',
        "live_duplex_detail = 12",
        'live_fallback = "gemini-live:x"',
    ],
)
def test_settings_are_checked(tmp_path, line):
    p = tmp_path / "c.toml"
    p.write_text(line + "\n")
    with pytest.raises(ConfigError):
        load_config(p)


# ---------------------------------------------------------------- beats


@pytest.mark.parametrize("kind", ["sglang", "vllm"])
def test_every_second_arrives_once_in_order_with_a_picture(kind):
    async def run():
        async with Server(kind) as s:
            b = backend(s)
            numbered(b, 30)
            await b.connect("Be Handsfree.", [TOOL])
            assert b.server == kind
            await until(lambda: b.beats >= 40)  # 30 with sound, then silence with pictures
            await b.close()
            return s, b

    s, b = asyncio.run(run())
    assert s.problems == []
    assert numbers(s) == list(range(1, 31))
    assert all(p[:2] == b"\xff\xd8" for p in s.pictures)
    assert b.gaps == b.resent_beats == b.repeated_frames == 0
    assert "act" in json.dumps(s.sessions[0]["tools"]) and len(s.sessions) == 1


def test_a_slow_server_gets_every_second_late_and_nothing_acts_meanwhile():
    async def run():
        async with Server("sglang", slow=0.09) as s:
            b = backend(s)
            numbered(b, 12)
            await b.connect("x", [TOOL])
            await until(lambda: b.waiting > duplex.MAX_BEHIND)
            assert b.behind
            s.slow = 0.0
            await until(lambda: len(numbers(s)) == 12 and not b.behind)
            await b.close()
            return s, b

    s, b = asyncio.run(run())
    assert numbers(s) == list(range(1, 13)) and s.problems == []
    assert b.most_behind > duplex.MAX_BEHIND


@pytest.mark.parametrize("kind", ["sglang", "vllm"])
def test_seconds_that_were_not_confirmed_are_sent_again_after_a_break(kind):
    async def run():
        async with Server(kind) as s:
            s.hang_up_after = {5, 11}
            b = backend(s)
            numbered(b, 20)
            await b.connect("x", [TOOL])
            await until(lambda: len(numbers(s)) == 20)
            await b.close()
            return s, b

    s, b = asyncio.run(run())
    assert numbers(s) == list(range(1, 21)) and s.problems == []
    assert b.reconnects == 2 and b.resent_beats == 2


def test_a_hole_in_the_servers_own_count_is_noticed():
    async def run():
        async with Server("vllm") as s:
            s.skip_receipt_at = {4}
            b = backend(s)
            numbered(b, 8)
            await b.connect("x", [TOOL])
            await until(lambda: 8 in numbers(s))
            await b.close()
            return s, b

    s, b = asyncio.run(run())
    assert b.gaps == 1 and b.reconnects == 1
    assert sorted(set(numbers(s))) == list(range(1, 9))  # the doubtful one twice, none missing


def test_a_server_that_goes_away_ends_the_session_as_lost(monkeypatch):
    async def run():
        async with Server("sglang") as s:
            b = backend(s)
            await b.connect("x", [TOOL])
            await until(lambda: b.beats > 2)
            s.refuse = True
            s.hang_up_after = {len(s.sound) + 2}
            await until(lambda: b.lost)
            assert b.behind
            got = await drain(b)
            await b.close()
            return got

    got = asyncio.run(run())
    assert [e.kind for e in got][-2:] == ["error", "closed"]


def test_a_held_screen_goes_out_blank_and_a_broken_one_is_the_last_again():
    async def run():
        async with Server("sglang") as s:
            b = backend(s)
            held = View(None)
            b.view = lambda: asyncio.sleep(0, held)
            await b.connect("x", [TOOL])
            await until(lambda: b.beats >= 2)
            blank_ones = list(s.pictures)

            async def breaks():
                raise OSError("no")

            b.view = lambda: asyncio.sleep(0, View(frame()))
            await until(lambda: s.pictures[-1] != composite.blank())
            b.view = breaks
            await until(lambda: b.repeated_frames >= 2)
            await b.close()
            return blank_ones, s, b

    blank_ones, s, b = asyncio.run(run())
    assert set(blank_ones) == {composite.blank()}
    assert s.pictures[-1] == b._jpeg != composite.blank() and s.problems == []


def test_vllm_sessions_are_renewed_before_they_fill_and_lose_nothing(monkeypatch):
    monkeypatch.setattr(duplex, "RENEW_BEATS", 6)

    async def run():
        async with Server("vllm") as s:
            b = backend(s)
            b._keep("The user said: find the invoice from Acme.")
            numbered(b, 20)
            await b.connect("x", [TOOL])
            await until(lambda: len(numbers(s)) == 20)
            await b.close()
            return s, b

    s, b = asyncio.run(run())
    assert numbers(s) == list(range(1, 21)) and s.problems == []
    assert len(s.sessions) >= 3 and s.closes >= len(s.sessions) - 1
    assert "Acme" in s.sessions[-1]["instructions"] and b.resent_beats == 0
    assert b.reconnects == 0 and b.renewals >= 2  # meant, so not a connection that dropped


# ---------------------------------------------------------------- connecting


@pytest.mark.parametrize("kind, words", [("chat", "no real-time endpoint"), ("turns", "turn-based")])
def test_a_server_that_cannot_do_it_is_named(kind, words):
    async def run():
        async with Server(kind) as s:
            await backend(s).connect("x", [TOOL])

    with pytest.raises(ProviderError, match=words):
        asyncio.run(run())


def test_a_server_that_is_off_says_so():
    b = duplex.MiniCPMDuplexBackend(MODEL, base_url="http://127.0.0.1:9/v1")
    with pytest.raises(ProviderError, match="tunnel"):
        asyncio.run(b.connect("x", [TOOL]))


# ---------------------------------------------------------------- the conversation


def call(cid="c1", lines=('open "Safari"',)):
    return {
        "type": "response.function_call_arguments.done",
        "call_id": cid,
        "name": "act",
        "arguments": json.dumps({"lines": list(lines)}),
    }


def test_words_voice_calls_and_results():
    script = {
        2: [
            {"type": "response.output_audio.delta", "delta": base64.b64encode(b"\1\0" * 10).decode()},
            {"type": "response.output_audio_transcript.delta", "delta": "On it."},
            {"type": "response.output_text.delta", "delta": "On it."},
            call(),
            {"type": "response.output_item.done", "item": {**call(), "type": "function_call"}},
            {"type": "response.done", "response": {"status": "completed"}},
        ]
    }

    async def run():
        async with Server("sglang", script=script) as s:
            b = backend(s)
            await b.connect("x", [TOOL])
            await until(lambda: b.beats >= 3)
            got = await drain(b)
            await b.send_tool_result("c1", "act", {"ok": True, "done": ["x" * 5000]})
            await b.send_text("[Handsfree note] Delegated task #1 ended (done).")
            await until(lambda: s.results and s.texts)
            await b.close()
            return got, s, b

    got, s, b = asyncio.run(run())
    assert [e.kind for e in got] == ["audio_out", "transcript_out", "tool_call", "turn_complete"]
    assert got[2].args == {"lines": ['open "Safari"']}
    assert s.problems == [] and len(s.results) == 1
    assert "You called act: done" in b._kept and "You said: On it." in b._kept


def test_vllm_gets_notes_with_the_next_result_and_an_old_call_is_told_in_words():
    async def run():
        async with Server("vllm", script={2: [call("c1")], 5: [call("c2")]}) as s:
            b = backend(s)
            await b.connect("x", [TOOL])
            await until(lambda: "c1" in b._calls)
            s.hang_up_after = {4}
            await until(lambda: b.reconnects == 1 and "c2" in b._calls)
            await b.send_tool_result("c1", "act", {"ok": False, "error": "no such button"})
            assert s.results == []  # that session is gone: this one never asked
            await b.send_tool_result("c2", "act", {"ok": True})
            await until(lambda: s.results)
            await b.close()
            return s

    s = asyncio.run(run())
    assert s.problems == [] and "no such button" in s.results[0]["output"]


class Ear:
    def __init__(self, *said):
        self.said, self.sounds = list(said), []

    async def transcribe(self, pcm, rate):
        self.sounds.append(len(pcm) / 2 / rate)
        return self.said.pop(0)


def test_what_the_user_says_is_written_down_beside_the_model():
    async def run():
        ear = Ear("Stop.", "Handsfree, unmute.", "My password is tulip.")
        b = duplex.MiniCPMDuplexBackend(MODEL, stt=ear)
        switched = []

        async def switch(to):
            switched.append(to)

        b.bind(switch=switch, quick=None)

        async def speak():
            for part in (tone(600), bytes(48 * 500)):
                for i in range(0, len(part), 960):
                    await b.send_audio(part[i : i + 960], 24000)
            assert not b.user_speaking
            await b.heard()

        await speak()
        first = await drain(b)
        b.muted = True
        before = len(b._mic)
        await speak()
        await speak()
        silent = not any(bytes(b._mic[before:]))
        return first, await drain(b), switched, silent, b.carried(), ear.sounds

    first, muted, switched, silent, carried, sounds = asyncio.run(run())
    assert [(e.kind, e.active, e.text) for e in first] == [
        ("activity", True, ""),
        ("activity", False, ""),
        ("transcript_in", False, "Stop."),
    ]
    assert muted == [] and switched == ["on"] and silent
    assert "tulip" not in carried
    assert 0.8 < sounds[0] < 1.2  # nothing cut from its start


# ---------------------------------------------------------------- the picture


def at(im, x, y):
    return im.getpixel((int(x), int(y)))


def test_the_picture_has_the_window_on_the_left_and_a_close_up_at_the_cursor():
    c = Composer()
    f = frame(dot=(900, 500, 960, 540))
    raw = c.make(View(f, [[100, 50, 1000, 700], [0, 0, 60, 60]], (930, 520)))
    im = Image.open(BytesIO(raw))
    assert im.size == (WIDTH, HEIGHT)
    blue = lambda p: p[2] > 150 and p[0] < 110  # noqa: E731
    right = [(x, y) for x in range(WINDOW_W + 8, WIDTH, 4) for y in range(0, HEIGHT, 4) if blue(at(im, x, y))]
    left = [(x, y) for x in range(0, WINDOW_W, 4) for y in range(0, HEIGHT, 4) if blue(at(im, x, y))]
    assert len(right) > 1.8 * len(left) > 0  # the same thing in both, larger in the close-up


def test_the_close_up_follows_the_cursor_then_the_last_change_and_stays_in_the_window():
    c, w = Composer(), (100, 50, 1000, 700)
    f = frame()
    assert c._where(View(f, [], (300, 200)), w) == (300, 200)
    assert c._where(View(f, [], (300, 200), (800, 600, 40, 20)), w) == (820, 610)  # the cursor rests: the change
    assert c._where(View(f, [], (300, 200), (100, 50, 1000, 700)), w) == (820, 610)  # everything changed: stays
    assert c._where(View(f, [], (310, 210), (800, 600, 40, 20)), w) == (310, 210)  # it moved again
    x, y, cw, ch = composite.close_up((1099, 749), w)
    assert x + cw <= 1100 and y + ch <= 750 and x >= 100 and y >= 50


def test_no_window_known_shows_the_screen_and_no_frame_shows_nothing():
    assert composite.active_window([], None, 1280, 800) == (0, 0, 1280, 800)
    assert composite.active_window([["a"], None, [5000, 0, 10, 10]], (1, 1), 1280, 800) == (0, 0, 1280, 800)
    assert Composer().make(View(None)) == composite.blank()


# ---------------------------------------------------------------- acting


class Duplex:
    """What LiveAgent asks of a full-duplex backend."""

    full_duplex, max_fps, audio_rate, prefers_crops = True, 1.0, 16000, False
    name = model = "x"
    makes_own_frames = True

    def __init__(self):
        self.behind = self.user_speaking = False
        self.quieted = 0

    async def heard(self):
        pass

    async def quiet(self):
        self.quieted += 1


def acting(monkeypatch):
    monkeypatch.setattr(agent_module, "CATCH_UP_S", 0.2)
    monkeypatch.setattr(agent_module, "SENTENCE_S", 0.2)

    async def emit(event, **data):
        pass

    ran = []
    s = Session(Config(decider="fake"))
    s.emit = emit

    async def live_act(lines, **kw):
        ran.extend(lines)
        return [f"{line} (ok)" for line in lines]

    s.live_act = live_act
    b = Duplex()
    a = LiveAgent(s, b, SimpleNamespace(ax_query=None, stats={}), None)
    s.live = a
    return a, b, ran


def test_nothing_runs_on_an_old_picture(monkeypatch):
    async def run():
        a, b, ran = acting(monkeypatch)
        b.behind = True
        asyncio.get_running_loop().call_later(0.05, setattr, b, "behind", False)
        out = await a.tool_act(["press cmd+t"])
        assert out["error"] == CATCHING_UP and out["left"] == ["press cmd+t"] and ran == []
        assert (await a.tool_act(["press cmd+t"]))["ok"] and ran == ["press cmd+t"]

    asyncio.run(run())


def test_only_harmless_lines_run_while_the_user_is_still_talking(monkeypatch):
    async def run():
        a, b, ran = acting(monkeypatch)
        b.user_speaking = True
        assert (await a.tool_act(["wait 10"]))["ok"]
        out = await a.tool_act(["wait 10", 'type "hello"'])
        assert out["error"] == STILL_TALKING and ran == ["wait 10", "wait 10"]
        asyncio.get_running_loop().call_later(0.05, setattr, b, "user_speaking", False)
        assert (await a.tool_act(['type "hello"']))["ok"] and ran[-1] == 'type "hello"'

    asyncio.run(run())


def test_other_live_models_act_as_before(monkeypatch):
    async def run():
        a, b, ran = acting(monkeypatch)
        a.duplex = False
        b.behind = b.user_speaking = True
        assert (await a.tool_act(["press cmd+t"]))["ok"] and ran == ["press cmd+t"]

    asyncio.run(run())


def test_the_planner_gets_the_users_own_words(monkeypatch):
    async def run():
        a, b, _ = acting(monkeypatch)
        started = []

        async def start(text, **kw):
            started.append((text, kw))
            return {"task_id": 1, "state": "running"}

        a.s.start = start
        a._watch_delegate = lambda task_id: asyncio.sleep(0)
        a.s.cfg.live_planner = "muse-glimmer-1.5"
        a.s.cfg.base_urls["local-planner"] = "http://127.0.0.1:18102/v1"
        await a._on_event(LiveEvent("transcript_in", text="Compare the two quotes from Zenbyte and Akari.", final=True))
        out = await a.tool_task("delegate", "Compare the quotes from Zen Bite and a car.")
        assert out["ok"]
        return started

    ((text, kw),) = asyncio.run(run())
    assert text.startswith("Compare the quotes from Zen Bite") and "Zenbyte and Akari" in text
    assert kw["provider"] == "local-planner:muse-glimmer-1.5"


def test_a_spoken_stop_ends_the_models_reply_too(monkeypatch):
    async def run():
        a, b, _ = acting(monkeypatch)
        await a._on_event(LiveEvent("transcript_in", text="Stop.", final=True))
        return a.heard_stop, b.quieted

    assert asyncio.run(run()) == (True, 1)


def test_the_view_is_empty_while_the_screen_is_held(monkeypatch):
    async def run():
        a, _, _ = acting(monkeypatch)
        s = a.s
        s.displays = {1: {"origin": [0, 0], "width_pt": 1440, "height_pt": 900}}
        s.ring.push(Frame(jpeg(), 1280, 800, 0.0, meta={"display": 1}))
        s.state["pointer"] = {"x": 720, "y": 450}
        seen = await a._view()
        s.note_frames_held("password field")
        return seen, await a._view()

    seen, held = asyncio.run(run())
    assert seen.pointer == (640, 400) and seen.frame is not None and held.frame is None


# ---------------------------------------------------------------- falling back


def session(cfg):
    sent = []

    async def emit(event, **data):
        sent.append((event, data))

    s = Session(cfg)
    s.emit = emit
    s.owner = True
    return s, sent


def test_live_starts_on_the_fallback_when_the_duplex_server_is_off(monkeypatch):
    started = []
    real = make_backend

    def make(spec, config, **kw):
        started.append(spec)
        return real("fake:x" if spec.startswith("local-omni") else spec, config, **kw)

    monkeypatch.setattr("handsfree.live.make_backend", make)
    cfg = Config(
        decider="fake",
        grounder="",
        stt="whisper-local",
        live_provider=f"local-realtime:{MODEL}",
        live_fallback="local-omni:auto",
        base_urls={"local-realtime": "http://127.0.0.1:9/v1"},
    )

    async def run():
        s, sent = session(cfg)
        await s.live_start()
        on = [d for e, d in sent if e == "live.state"][-1]
        await s.live_stop(False)
        return on

    on = asyncio.run(run())
    assert on["on"] and started == [f"local-realtime:{MODEL}", "local-omni:auto"]


def test_there_is_no_fallback_unless_one_is_set_and_only_for_your_own_live():
    s, _ = session(Config(live_fallback="local-omni:auto"))
    assert s.own_fallback(f"local-realtime:{MODEL}") == "local-omni:auto"
    assert s.own_fallback("gemini-live:gemini-live-1") is None and s.own_fallback("local-omni:auto") is None
    s.cfg.live_fallback = ""
    assert s.own_fallback(f"local-realtime:{MODEL}") is None


def test_a_server_lost_in_the_middle_goes_on_with_the_fallback_without_live_going_off(monkeypatch):
    real, configs = make_backend, []

    def make(spec, config, **kw):
        if spec.startswith("local-omni"):
            configs.append(config.local_omni_hears)
            return real("fake:x", config, **kw)
        return real(spec, config, **kw)

    monkeypatch.setattr("handsfree.live.make_backend", make)
    monkeypatch.setattr(duplex, "RETRIES", 1)

    async def run():
        async with Server("sglang") as server:
            cfg = Config(
                decider="fake",
                grounder="",
                stt="whisper-local",
                live_provider=f"local-realtime:{MODEL}",
                live_fallback="local-omni:auto",
                base_urls={"local-realtime": server.base, "whisper-local": "http://127.0.0.1:18081/v1"},
            )
            s, sent = session(cfg)
            await s.live_start()
            assert isinstance(s.live.backend, duplex.MiniCPMDuplexBackend)
            await s.live.set_muted(True)
            server.refuse, server.hang_up_after = True, {1}
            await until(lambda: s.live is not None and s.live.backend.name.startswith("fake"))
            await until(lambda: any(e == "say" for e, _ in sent))
            muted, spec = s.live.muted, s.live_spec
            states = [d["on"] for e, d in sent if e == "live.state"]
            await s.live_stop(False)
            return states, muted, spec

    states, muted, spec = asyncio.run(run())
    assert states == [True, True] and muted and spec is None
    assert configs == ["stt"]  # the planner's model reads: it gets your words, not the sound


def test_a_server_lost_with_no_fallback_ends_live_and_says_so(monkeypatch):
    monkeypatch.setattr(duplex, "RETRIES", 1)

    async def run():
        async with Server("sglang") as server:
            cfg = Config(decider="fake", grounder="", stt="off", base_urls={"local-realtime": server.base})
            s, sent = session(cfg)
            await s.live_start(f"local-realtime:{MODEL}")
            server.refuse, server.hang_up_after = True, {1}
            await until(lambda: s.live is None)
            await until(lambda: [d["on"] for e, d in sent if e == "live.state"] == [True, False])
            return sent

    sent = asyncio.run(run())
    assert [d for e, d in sent if e == "live.state"][-1]["error"]


def test_a_server_that_only_writes_is_asked_again_without_sound():
    async def run():
        async with Server(
            "vllm", script={1: [{"type": "response.output_text.delta", "delta": "Hello"}, {"type": "response.done"}]}
        ) as srv:
            srv.mute = True
            b = backend(srv)
            await b.connect("s", ())
            try:
                await until(lambda: len(srv.sound) >= 3)
            finally:
                await b.close()
            return b, srv, await drain(b)

    b, srv, events = asyncio.run(run())
    assert b.only_writes and srv.sessions[-1]["modalities"] == ["text"] and not srv.problems
    assert [e.text for e in events if e.kind == "transcript_out"] == ["Hello"]


def test_the_app_is_told_to_read_out_the_replies_of_a_server_that_only_writes():
    async def run(mute):
        async with Server("vllm") as srv:
            srv.mute = mute
            s, sent = session(
                Config(
                    decider="fake",
                    grounder="",
                    stt="whisper-local",
                    live_provider=f"local-realtime:{MODEL}",
                    base_urls={"local-realtime": srv.base, "whisper-local": "http://127.0.0.1:9/v1"},
                )
            )
            await s.live_start()
            on = [d for e, d in sent if e == "live.state"][-1]
            await s.live_stop(False)
            return on

    assert asyncio.run(run(True))["provider"] == f"local-omni:{MODEL}"
    assert asyncio.run(run(False))["provider"] == f"local-realtime:{MODEL}"


# ---------------------------------------------------------------- command lines as plain text


def test_lists_are_declared_as_text_and_come_back_as_lists():
    lines = 'click @"Acme Billing"\ntype "Dear Sam,\nthanks"\npress cmd+enter'
    said = {
        "type": "response.function_call_arguments.done",
        "call_id": "c1",
        "name": "act",
        "arguments": json.dumps({"lines": lines}),
    }

    async def run(kind):
        async with Server(kind, script={1: [said]}) as srv:
            b = backend(srv)
            await b.connect("s", (TOOL, ToolSpec("task", "Jobs.", {"properties": {"text": {"type": "string"}}})))
            try:
                await until(lambda: len(srv.sound) >= 2)
                got = [e for e in await drain(b) if e.kind == "tool_call"]
                await b.send_tool_result("c1", "act", {"ok": True})
            finally:
                await b.close()
            return srv.sessions[0], got[0].args

    for kind in ("sglang", "vllm"):
        sent, args = asyncio.run(run(kind))
        tools = json.dumps(sent["tools"])
        assert '"array"' not in tools and "one item on each line" in tools
        assert args == {"lines": ['click @"Acme Billing"', 'type "Dear Sam,\nthanks"', "press cmd+enter"]}
    assert TOOL.parameters["properties"]["lines"]["type"] == "array"  # the tool itself is as it was


@pytest.mark.parametrize(
    "text, items",
    [
        ('open "Safari"', ['open "Safari"']),
        ('["open \\"Safari\\"", "wait 1"]', ['open "Safari"', "wait 1"]),
        ('open "Mail"\\nscroll down', ['open "Mail"', "scroll down"]),
        ('type "one\\ntwo"', ['type "one\\ntwo"']),
        ('click @"5" tall"\nwait 1', ['click @"5" tall"', "wait 1"]),
        ("", []),
    ],
)
def test_what_is_written_for_a_list(text, items):
    assert duplex.as_list(text) == items


def test_a_call_the_server_could_not_read_is_counted_and_is_no_alarm():
    bad = {"type": "error", "error": {"code": "invalid_tool_call", "message": "Invalid MiniCPM-o tool call"}}

    async def run():
        async with Server("vllm", script={2: [bad], 3: [{"type": "response.listen"}]}) as srv:
            b = backend(srv)
            await b.connect("s", (TOOL,))
            try:
                await until(lambda: b.beats >= 4)
            finally:
                await b.close()
            return b.report(), await drain(b)

    report, events = asyncio.run(run())
    assert report["unreadable_calls"] == 1 and report["beats_with_words"] == 1 and report["gaps"] == 0
    assert report["beats"] >= 4  # so the seconds without words are not counted as words
    assert not [e for e in events if e.kind == "error"]


# ---------------------------------------------------------------- said, and not done


class Heard:
    def __init__(self, text):
        self.text = text

    async def transcribe(self, sound, rate):
        return self.text


def said_only(words, reply, *, quick=None, calls=(), kind="vllm", wait=30, tools=None, before_end=None):
    """The user says `words`, the model answers `reply` and makes `calls`
    ({beat after the reply: event}); -> (backend, tool calls, server)."""

    async def run():
        async with Server(kind) as srv:
            b = backend(srv, stt=Heard(words))
            b.quick = quick
            both = (TOOL, ToolSpec("task", "Jobs.", {"properties": {"text": {"type": "string"}}}))
            await b.connect("s", both if tools is None else tools)
            try:
                await b.send_audio(tone(400), 24000)
                await b.send_audio(bytes(48000), 24000)
                n = len(srv.sound) + 2
                if reply:
                    srv.script[n] = [{"type": "response.output_text.delta", "delta": reply}, {"type": "response.done"}]
                for later, ev in dict(calls).items():
                    srv.script[n + later] = [ev]
                if before_end is not None:
                    await before_end(b, srv, n)
                await until(lambda: len(srv.sound) >= n + wait)
                got = [e for e in await drain(b) if e.kind == "tool_call"]
                for e in got:
                    if e.call_id.startswith(duplex.OWN):
                        await b.send_tool_result(e.call_id, e.name, {"ok": True})
                notes = list(b._holding)
            finally:
                await b.close()
            return b, got, srv, notes

    return asyncio.run(run())


async def plain(text):
    return ['open "Safari"'] if "Safari" in text else None


def test_a_request_the_model_only_talked_about_is_done_all_the_same():
    b, got, srv, notes = said_only("Open Safari.", "Opening Safari now.", quick=plain)
    assert [(e.name, e.args) for e in got] == [("act", {"lines": ['open "Safari"']})]
    assert b.made_good == 1 and "Write the call yourself" in notes[0] and not srv.results and not srv.problems


def test_what_needs_a_model_goes_to_the_planner_when_it_was_promised():
    words = "Click the Acme Billing message."
    _, got, _, _ = said_only(words, "Clicking the Acme Billing message now.", quick=plain)
    assert [(e.name, e.args) for e in got] == [("task", {"op": "delegate", "text": words})]
    assert said_only(words, "Clicking the Acme Billing message now.", quick=plain, tools=(TOOL,))[1] == []


def test_a_plain_request_that_brought_nothing_at_all_is_done_and_any_other_is_left():
    assert [e.name for e in said_only("Open Safari.", "", quick=plain)[1]] == ["act"]
    assert said_only("I think we should leave at noon.", "", quick=plain)[1] == []


@pytest.mark.parametrize(
    "words, reply",
    [
        ("Open Safari.", None),  # the model called it: see below
        ("What is opening in Safari?", "Opening a page takes a moment."),
        ("Is it raining?", "It is not raining."),
        ("Stop.", "Stopping now."),
        ("Find Sam.", "I don't see Sam in this view."),
    ],
)
def test_nothing_is_done_twice_or_for_a_question(words, reply):
    act = {
        "type": "response.function_call_arguments.done",
        "call_id": "m1",
        "name": "act",
        "arguments": json.dumps({"lines": 'open "Safari"'}),
    }
    if reply is None:
        _, got, _, _ = said_only(words, "Opening Safari now.", quick=plain, calls={2: act})
        assert [e.call_id for e in got] == ["m1"]
    else:
        assert said_only(words, reply, quick=None)[1] == []


def test_the_models_own_call_that_comes_too_late_is_not_run_again():
    act = {
        "type": "response.function_call_arguments.done",
        "call_id": "m1",
        "name": "act",
        "arguments": json.dumps({"lines": 'open "Safari"'}),
    }
    _, got, srv, _ = said_only("Open Safari.", "Opening Safari now.", quick=plain, calls={9: act})
    assert [e.call_id[: len(duplex.OWN)] for e in got] == [duplex.OWN]
    assert srv.results and "already done" in srv.results[0]["output"]


def test_a_spoken_stop_ends_what_was_about_to_be_made_good():
    async def stop(b, srv, n):
        await until(lambda: len(srv.sound) >= n + 1)
        await b.quiet()

    assert said_only("Open Safari.", "Opening Safari now.", quick=plain, before_end=stop)[1] == []


def test_both_servers_are_given_the_checkpoints_own_agent_words():
    async def run(kind):
        async with Server(kind) as srv:
            b = backend(srv)
            await b.connect("s", (TOOL,))
            await b.close()
            return srv.sessions[0]

    assert asyncio.run(run("vllm"))["extra_body"]["agent_prefix"].startswith("You are operating in duplex Agent mode.")
    assert asyncio.run(run("sglang"))["instructions"].startswith("You are operating in duplex Agent mode.")


def test_a_new_session_is_told_what_was_done_and_not_what_was_said():
    b = duplex.MiniCPMDuplexBackend(MODEL)
    b._system = "SYSTEM"
    assert b._instructions() == "SYSTEM"
    for line in (
        "The user said: Open Notes.",
        "You said: Opening Notes now.",
        "You called act: done",
        "The user said: Click Send.",
        "You called act: failed, not found: Send",
        "The user said: Thanks.",
        "The planner finished: 3 flights found",
    ):
        b._keep(line)
    told = b._instructions()
    assert told.startswith("SYSTEM\n") and "Opening Notes now" not in told and "You said" not in told
    assert '- The user asked: "Open Notes." It was done.' in told
    assert '- The user asked: "Click Send." It did not work: act: failed, not found: Send' in told
    assert '- The user asked: "Thanks."\n- The planner finished: 3 flights found' in told
    assert told.endswith("each request needs its own tool call.")


def test_a_new_session_that_counts_its_calls_from_one_again_is_heard(monkeypatch):
    """vLLM-Omni names each session's first call fc_call_000001."""
    monkeypatch.setattr(duplex, "RENEW_BEATS", 4)

    def first(lines):
        return {
            "type": "response.function_call_arguments.done",
            "call_id": "fc_call_000001",
            "name": "act",
            "arguments": json.dumps({"lines": lines}),
        }

    async def run():
        # Beats 2 and 7 are in different sessions; each call is named twice, as some servers do.
        script = {2: [first("wait 1"), first("wait 1")], 7: [first("wait 2"), first("wait 2")]}
        async with Server("vllm", script=script) as srv:
            b = backend(srv)
            await b.connect("s", (TOOL,))
            got = []
            try:
                for n in (3, 9):
                    await until(lambda n=n: len(srv.sound) >= n)
                    for e in [e for e in await drain(b) if e.kind == "tool_call"]:
                        got.append(e)
                        await b.send_tool_result(e.call_id, "act", {"ok": True, "said": e.args["lines"][0]})
                await until(lambda: len(srv.results) >= 2)
            finally:
                await b.close()
            return got, srv, b

    got, srv, b = asyncio.run(run())
    assert [e.args["lines"] for e in got] == [["wait 1"], ["wait 2"]] and got[0].call_id != got[1].call_id
    assert [r["call_id"] for r in srv.results] == ["fc_call_000001"] * 2 and srv.problems == []
    assert "wait 2" in srv.results[1]["output"] and b.renewals >= 1


# ------------------------------------------------------------------ a job the planner has
JOB = "With Grok Bot, do a back-and-forth analysis of current developments in Cuba."
MADE_UP = "The Cuba analysis is done. It predicts continued economic strain over the next three months."


@pytest.mark.parametrize(
    ("said", "made_up"),
    [
        (MADE_UP, True),
        ("It's done.", True),
        ("The planner has finished.", True),
        ("Grok Bot suggests political stability.", True),
        ("The planner is working on the Cuba analysis with Grok Bot.", False),
        ("The analysis is not done yet.", False),
        ("I'll tell you when the analysis is ready.", False),
        ("Paris is the capital of France.", False),
    ],
)
def test_a_result_the_model_makes_up_is_told_from_other_words(said, made_up):
    b = duplex.MiniCPMDuplexBackend(MODEL)
    assert not b._made_up(said)
    b.working(JOB)
    assert b._made_up(said) is made_up
    b.working("")
    assert not b._made_up(said)


def test_a_made_up_result_is_never_passed_on_and_the_real_one_begins_a_new_session():
    async def run():
        async with Server("vllm") as srv:
            b = backend(srv)
            b.only_writes = True
            await b.connect("s", (TOOL,))
            try:
                b.working(JOB)
                word = lambda text: {"type": "response.output_text.delta", "delta": text}  # noqa: E731
                n = len(srv.sound) + 3
                srv.script[n] = [word("The Cuba analysis "), word("is done."), {"type": "response.done"}]
                srv.script[n + 3] = [word("The planner is working on it."), {"type": "response.done"}]
                await until(lambda: len(srv.sound) > n + 5)
                during = [e.text for e in await drain(b) if e.kind == "transcript_out"]
                sessions = len(srv.sessions)
                b.working("")
                await b.news("[Handsfree note] The planner finished delegated task #7. All it reported: no big change.")
                await until(lambda: len(srv.sessions) > sessions)
                await until(lambda: len(srv.sound) > n + 12)
            finally:
                await b.close()
            return during, sessions, srv, b

    during, sessions, srv, b = asyncio.run(run())
    assert during == ["The planner is working on it."] and b.false_ends == 1
    assert len(srv.sessions) == sessions + 1 and b.gaps == 0 and not srv.problems
    assert "no big change" in srv.sessions[-1]["instructions"]


def test_a_job_that_was_handed_over_is_not_told_as_done():
    async def run():
        async with Server("vllm") as srv:
            b = backend(srv)
            await b.connect("s", (TOOL,))
            try:
                b._keep(duplex.ASKED + JOB)
                b._named["a"], b._calls["a"] = "a", False
                srv_calls = {"ok": True, "task_id": 7, "state": "active", "note": "..."}
                b._send = lambda payload: asyncio.sleep(0)
                await b.send_tool_result("a", "task", srv_calls)
                return b.carried()
            finally:
                await b.close()

    told = asyncio.run(run())
    assert "handed to the planner" in told and "It was done" not in told


@pytest.mark.parametrize(
    ("ended", "read", "told"),
    [
        (("done", "Grok expects no big change.", []), "The planner is done. Grok expects no big change.", "no big change"),
        (("done", "No change.", ["No change."]), None, "No change."),  # it was said as it was written
        (("asked", "Which account?", ["Which account?"]), None, "Which account?"),
        (("error", "Model call failed (glimmer)", []), "The planner did not finish. Model call failed (glimmer)", "no result"),
        (None, None, "was stopped by the user"),
    ],
)
def test_what_came_of_a_job_is_read_out_by_handsfree_and_told_to_the_model(monkeypatch, ended, read, told):
    async def run():
        a, b, _ = acting(monkeypatch)
        said, news, on = [], [], []

        async def emit(event, **data):
            if event == "say":
                said.append(data["text"])

        async def tell(text):
            news.append(text)

        a.s.emit, a.s.planning, a.s.job = emit, None, asyncio.create_task(asyncio.sleep(0))
        a.s.ended = {7: ended} if ended else {}
        b.news, b.working, b.only_writes = tell, on.append, True
        await a._watch_delegate(7)
        return said, news, on

    said, news, on = asyncio.run(run())
    assert said == ([read] if read else []) and on == [""]
    assert len(news) == 1 and told in news[0]


def test_a_planner_that_does_nothing_is_not_kept_quiet(monkeypatch):
    from handsfree.live import agent as agents

    async def run():
        a, b, _ = acting(monkeypatch)
        said = []

        async def emit(event, **data):
            said.append(data.get("text"))

        async def tell(text):
            pass

        a.s.emit, a.s.planning, a.s.ended = emit, None, {}
        a.s.job = asyncio.create_task(asyncio.sleep(0.2))
        b.news, b.working = tell, lambda on: None
        await a._watch_delegate(7)
        return said

    monkeypatch.setattr(agents, "NOT_BEGUN_S", 0.02)
    assert asyncio.run(run()) == ["The planner hasn't done anything on the screen yet. It is still trying."]


def test_calling_it_off_is_never_made_good():
    _, got, *_ = said_only("Never mind stop stop", "Stopping now.")
    assert got == []
