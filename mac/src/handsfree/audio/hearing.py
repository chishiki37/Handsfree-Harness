"""Is that sound someone speaking? A small speech detector, on this computer.

Loudness alone cannot tell a quiet voice from a room. This runs the Silero
voice activity detector (MIT, silero_vad_LICENSE.txt; version 6.3, its 16 kHz
weights, silero_vad_16k.safetensors) with numpy alone. Nothing it is given
leaves this computer, and nothing is kept.

It changes what is heard in one of three ways (`plan`):

  filter   Sound that opened a turn before still does, unless nobody is
           speaking in it. Never more than before: used whenever the sound
           itself goes to a model elsewhere (a hosted service).
  named    As `filter`; and a voice too quiet for that is transcribed on this
           computer. Its words go on only when they begin with the wake word
           ("Handsfree, ..."), or are a stop word. For sound that stays here
           when the words then go to a model elsewhere, and for "far".
  open     A quiet voice is a voice. Only when sound and words both stay here.

Without numpy or the weights there is no detector, and everything is decided
by loudness as it was before (`load` says why, once).
"""

from __future__ import annotations

import hashlib
import json
import sys
from collections import deque
from pathlib import Path
from urllib.parse import urlsplit

RATE = 16_000
WINDOW = 512  # samples the detector reads at a time: 32 ms
CONTEXT = 64  # ... with this many from just before
WEIGHTS = Path(__file__).with_name("silero_vad_16k.safetensors")
SHA256 = "64cf7fecff23d5f1c4053940a94290b21959efae78b32b6e535f69758591797d"

ON, OFF = 0.5, 0.35  # a voice begins above ON and goes on above OFF
HINT = 0.2  # below this for a whole turn's start: a cough, a door, a fan
VOICE_MS, WITHIN_MS = 120, 200  # this much voice within this long: gaps between syllables count for nothing
HINT_MS = 480
FORGET_MS = 30_000  # with no voice for this long, the detector starts afresh
LEAST_MS = 400  # less voice than this before a loud turn is only how that turn began
MAX_LOW_S = 15  # a quiet voice that goes on and on is read in pieces

# How far away a voice may be: the quietest level (RMS over full scale) that counts.
REACHES = ("near", "normal", "far")
LEVELS = {"near": 0.01, "normal": 0.004, "far": 0.0015}
NAME = "handsfree"  # what a quiet voice must say first when no wake word is set


def check_reach(value) -> str:
    reach = str(value or "normal").strip().lower()
    if reach not in REACHES:
        raise ValueError(f"live_reach must be near, normal or far, not {value!r}")
    return reach


def plan(reach: str, *, sound_stays: bool, words_stay: bool, words_known: bool) -> str:
    """How the detector may be used. `words_known`: what is said is transcribed
    before anything else happens, so a name can be asked for."""
    if reach == "near" or not sound_stays:
        return "filter"
    if words_stay and reach != "far":
        return "open"
    return "named" if words_known else "filter"


def _here(config, vendor: str, default: str = "") -> bool:
    """Is that model's server on this computer?"""
    from ..config import _is_loopback

    try:
        url = config.base_url(vendor) or default
    except ValueError:
        return False
    return _is_loopback(urlsplit(url).hostname) if url else False


def model_here(config, spec: str) -> bool:
    from ..config import split_spec

    vendor = split_spec(spec)[0]
    return vendor == "fake" or _here(config, vendor)


def words_stay(config, live_url: str, planner: str = "", planner_url: str = "") -> bool:
    """Do the words of a request stay on this computer: Live's own model, the
    one for longer jobs, and the planner Live may hand a job to? (A click
    finder or a safety check elsewhere sees what is done, not what is said.)"""
    from ..config import _is_loopback

    def here(url: str) -> bool:
        return _is_loopback(urlsplit(url).hostname)

    delegate = str(getattr(config, "live_delegate", "") or "").strip().lower() not in ("", "off")
    return (
        here(live_url)
        and (not planner or here(planner_url or live_url))
        and (not delegate or model_here(config, str(getattr(config, "provider", "") or "")))
    )


def hearing(config, *, sound_stays: bool, words_stay: bool, words_known: bool) -> Hearing | None:
    """The detector set up for one Live session or meeting; None: loudness decides, as before."""
    if not getattr(config, "live_detector", True):
        return None
    detector = load()
    if detector is None:
        return None
    reach = check_reach(getattr(config, "live_reach", "normal"))
    return Hearing(detector, reach, plan(reach, sound_stays=sound_stays, words_stay=words_stay, words_known=words_known))


class Detector:
    """feed(PCM16 at 16 kHz) -> how likely each finished 32 ms is speech."""

    def __init__(self, weights: dict, np):
        self._np = np
        w = weights
        self._stft = w["stft_conv.weight"][:, 0, :]  # 258 x 256
        self._convs = [(w[f"conv{i}.weight"], w[f"conv{i}.bias"], stride) for i, stride in ((1, 1), (2, 2), (3, 2), (4, 1))]
        self._flat = [(k.reshape(k.shape[0], -1), b[:, None], stride) for k, b, stride in self._convs]
        self._ih, self._hh = w["lstm_cell.weight_ih"], w["lstm_cell.weight_hh"]
        self._b = w["lstm_cell.bias_ih"] + w["lstm_cell.bias_hh"]
        self._out, self._out_b = w["final_conv.weight"][0, :, 0], float(w["final_conv.bias"][0])
        self.reset()

    def reset(self) -> None:
        np = self._np
        self._h = np.zeros(128, np.float32)
        self._c = np.zeros(128, np.float32)
        self._context = np.zeros(CONTEXT, np.float32)
        self._rest = b""

    def feed(self, pcm: bytes) -> list[float]:
        np = self._np
        data = self._rest + pcm
        whole = len(data) - len(data) % (WINDOW * 2)
        self._rest = data[whole:]
        return [
            self._window(np.frombuffer(data, "<i2", WINDOW, i).astype(np.float32) / 32768)
            for i in range(0, whole, WINDOW * 2)
        ]

    def _window(self, x) -> float:
        np = self._np
        x = np.concatenate([self._context, x])
        self._context = x[-CONTEXT:]
        x = np.concatenate([x, x[-2 : -2 - CONTEXT : -1]])  # mirrored at the end
        frames = np.stack([x[i : i + 256] for i in range(0, len(x) - 255, 128)], 1)
        spectrum = self._stft @ frames
        x = np.sqrt(spectrum[:129] ** 2 + spectrum[129:] ** 2)
        for kernel, bias, stride in self._flat:
            padded = np.pad(x, ((0, 0), (1, 1)))
            parts = np.stack([padded[:, i : i + 3].ravel() for i in range(0, x.shape[1], stride)], 1)
            x = np.maximum(kernel @ parts + bias, 0)
        gates = self._ih @ x[:, 0] + self._hh @ self._h + self._b
        i, f, g, o = (1 / (1 + np.exp(-gates[:128])), 1 / (1 + np.exp(-gates[128:256])), np.tanh(gates[256:384]), 1 / (1 + np.exp(-gates[384:])))
        self._c = f * self._c + i * g
        self._h = o * np.tanh(self._c)
        return float(1 / (1 + np.exp(-(self._out @ np.maximum(self._h, 0) + self._out_b))))


_weights: dict | None = None
_why = ""


def _read(np) -> dict:
    raw = WEIGHTS.read_bytes()
    if hashlib.sha256(raw).hexdigest() != SHA256:
        raise ValueError(f"{WEIGHTS.name} is damaged")
    size = int.from_bytes(raw[:8], "little")
    body = 8 + size
    out = {}
    for name, d in json.loads(raw[8:body]).items():
        if name != "__metadata__":
            a, b = d["data_offsets"]
            out[name] = np.frombuffer(raw, "<f4", (b - a) // 4, body + a).reshape(d["shape"])
    return out


def load() -> Detector | None:
    """The detector, or None when it cannot run here (`missing` says why)."""
    global _weights, _why
    if _why:
        return None
    try:
        import numpy as np

        if _weights is None:
            _weights = _read(np)
        return Detector(_weights, np)
    except ImportError:
        _why = "numpy is not installed (the local-stt extra)"
    except (OSError, ValueError, KeyError) as exc:
        _why = str(exc) if isinstance(exc, ValueError) else f"{WEIGHTS.name} could not be read"
    print(f"speech detector off, loudness decides as before: {_why}", file=sys.stderr, flush=True)
    return None


def missing() -> str:
    return _why


class Hearing:
    """One microphone: what the detector makes of each piece of sound."""

    def __init__(self, detector: Detector, reach: str = "normal", mode: str = "filter"):
        self.detector, self.reach, self.mode = detector, reach, mode
        self.level = LEVELS[reach]
        self._recent: deque[tuple[float, float, bool]] = deque()  # (ms, likelihood, voice)
        self._since = 0.0
        self.likely = 0.0
        self.voice = False  # someone speaks in this piece, near enough
        self.goes_on = False

    def hear(self, pcm: bytes, level: float, ms: float) -> None:
        got = self.detector.feed(pcm)
        self.likely = max(got) if got else self.likely
        near = level > self.level
        self.voice = near and self.likely > ON
        self.goes_on = near and self.likely > OFF
        self._recent.append((ms, self.likely, self.voice))
        while sum(m for m, _, _ in self._recent) - self._recent[0][0] >= HINT_MS:
            self._recent.popleft()
        self._since = 0.0 if self.likely > HINT else self._since + ms
        if self._since >= FORGET_MS:
            self._since = 0.0
            self.detector.reset()

    @property
    def speechlike(self) -> bool:
        """Something in the last half second could be a voice."""
        return any(p > HINT for _, p, _ in self._recent)

    @property
    def began(self) -> bool:
        """A voice, sure enough to open a turn: small gaps do not start the count again."""
        if not self.voice:
            return False
        voiced = seen = 0.0
        for ms, _, v in reversed(self._recent):
            if seen >= WITHIN_MS:
                break
            seen += ms
            voiced += ms if v else 0.0
        return voiced >= VOICE_MS


class LowVoice:
    """Cuts out what a quiet voice says, beside the turns loudness opens
    (`busy`: one of those is open, and has the sound)."""

    def __init__(self, hearing: Hearing, silence_ms: float, lead_ms: float):
        self.hearing, self.silence_ms, self.lead_ms = hearing, silence_ms, lead_ms
        self._lead: deque[bytes] = deque()
        self._turn = bytearray()
        self._voiced: list[tuple[int, float]] = []  # (where it ends in the turn, ms) of each piece with a voice
        self._quiet = 0.0

    @property
    def open(self) -> bool:
        return bool(self._turn)

    def feed(self, pcm: bytes, ms: float, busy: bool, shared: int = 0) -> bytes | None:
        """The sound of something said, once it is over. `shared`: how many
        bytes at its end the turn that just opened has too."""
        if busy:
            turn, self._turn = bytes(self._turn), bytearray()
            self._lead.clear()
            own = max(0, len(turn) - shared)
            voiced = sum(ms for end, ms in self._voiced if end <= own)
            return turn[:own] if voiced >= LEAST_MS else None
        if not self._turn:
            self._lead.append(pcm)
            while sum(map(len, self._lead)) - len(self._lead[0]) >= self.lead_ms * RATE * 2 / 1000:
                self._lead.popleft()
            if self.hearing.began:
                self._turn, self._quiet = bytearray(b"".join(self._lead)), 0.0
                self._voiced = [(len(self._turn), VOICE_MS)]
                self._lead.clear()
            return None
        self._turn += pcm
        self._quiet = 0.0 if self.hearing.goes_on else self._quiet + ms
        if self.hearing.goes_on:
            self._voiced.append((len(self._turn), ms))
        if self._quiet < self.silence_ms and len(self._turn) < MAX_LOW_S * RATE * 2:
            return None
        turn, self._turn = bytes(self._turn), bytearray()
        return turn
