"""What a push-to-talk recording asks for, before anything is planned.

  heard_speech(pcm, rate)   False for silence: nothing is transcribed (or sent
                            to a cloud speech service) for a recording without
                            a single loud enough moment
  clean_transcript(text)    drops the non-speech tags speech-to-text writes for
                            noise ("[BLANK_AUDIO]", "(coughing)", "[gunshot]", "♪")
  is_stop(text)             True when the whole utterance is a stop word
                            ("stop", "arrête", "توقف" ...): the session stops
                            the running task instead of starting a new one

Stop words are whole utterances only, so "stop the timer" stays a task.
"""

from __future__ import annotations

import re
import unicodedata

from .vad import rms_dbfs

# Quieter than this in every 30 ms window: digital or near silence. Far below
# speech from any microphone (about -40 to -15 dBFS), so a quiet speaker
# still gets through; a noisy room does too and is left to the transcript check.
SILENCE_DBFS = -55.0
_WINDOW_S = 0.03


def heard_speech(pcm: bytes, rate: int) -> bool:
    step = max(2, int(rate * _WINDOW_S) * 2)
    return any(rms_dbfs(pcm[i : i + step]) > SILENCE_DBFS for i in range(0, len(pcm), step))


# [BLANK_AUDIO], [ Silence ], (coughs), (music), *laughs*, ♪ ... ♪
_TAGS = re.compile(r"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+")


def clean_transcript(text: str) -> str:
    """The spoken words only; "" when the transcript holds nothing but noise tags."""
    words = _TAGS.sub(" ", text or "")
    if not any(unicodedata.category(ch)[0] in "LN" for ch in words):
        return ""
    return " ".join(words.split())


def _norm(text: str) -> str:
    """Lower case, no punctuation except ' and -, no combining marks (Arabic
    short vowels, decomposed accents), single spaces."""
    s = unicodedata.normalize("NFD", text.replace("’", "'").lower())
    s = "".join(
        " " if unicodedata.category(ch)[0] == "P" and ch not in "'-" else ch
        for ch in s
        if unicodedata.category(ch) != "Mn"
    )
    return " ".join(s.split()).strip(" '-")


_STOP_WORDS = {
    # English
    "stop",
    "stop it",
    "stop now",
    "stop that",
    "stop stop",
    "cancel",
    "cancel that",
    "cancel it",
    "abort",
    "halt",
    "never mind",
    "nevermind",
    "freeze",
    # French
    "arrête",
    "arrete",
    "arrêtez",
    "arretez",
    "arrête-toi",
    "arrête toi",
    "arrête ça",
    "stoppe",
    "annule",
    "annuler",
    # Spanish, Portuguese
    "para",
    "pare",
    "detente",
    "alto",
    "cancela",
    "basta",
    "parar",
    # German
    "stopp",
    "abbrechen",
    "aufhören",
    "hör auf",
    # Arabic (with and without the article and hamza forms)
    "توقف",
    "وقف",
    "قف",
    "أوقف",
    "اوقف",
    "كفى",
    "إلغاء",
    "الغاء",
    "ألغ",
    "الغ",
    # Hindi, Chinese, Japanese, Korean, Russian
    "रुको",
    "बंद करो",
    "रुक जाओ",
    "停",
    "停止",
    "停下",
    "别动",
    "取消",
    "止めて",
    "やめて",
    "ストップ",
    "止まれ",
    "멈춰",
    "그만",
    "정지",
    "стоп",
    "остановись",
    "хватит",
    "отмена",
}
_STOP_WORDS = {_norm(w) for w in _STOP_WORDS}
_POLITE = r"hey|ok|okay|please|handsfree|s'il te plait|por favor|bitte|من فضلك"
_LEAD = re.compile(rf"^(?:(?:{_POLITE})\s+)+")
_TRAIL = re.compile(rf"(?:\s+(?:{_POLITE}))+$")


def is_stop(text: str) -> bool:
    s = _norm(clean_transcript(text))
    s = _TRAIL.sub("", _LEAD.sub("", s)).strip()
    if s in _STOP_WORDS:
        return True
    # "stop, stop" / "arrête arrête"
    parts = s.split()
    return len(parts) in (2, 3) and len(set(parts)) == 1 and parts[0] in _STOP_WORDS


_CALLS_OFF = re.compile(r"\b(?:stop|cancel|abort|never ?mind|forget (?:it|that|about it))\b", re.I)
_AROUND_STOP = frozenset(
    "stop cancel abort never mind nevermind forget it that this about no nope wait ok okay please now just the a job task "
    "everything all hey handsfree doing what you are you're i said oh uh um".split()
)


def calls_off(text: str) -> bool:
    """"Never mind, stop stop", "no, cancel that": words that only call off
    what is being done, though not a stop word alone (`is_stop`). Not "stop the
    music", nor any request that has the word in it."""
    words = re.findall(r"[a-z']+", text.lower().replace("’", "'"))
    return 0 < len(words) <= 10 and bool(_CALLS_OFF.search(text)) and all(w in _AROUND_STOP for w in words)


# Live's own switches, said as the whole utterance. A bare "mute" stays what it
# was: the Mac's sound (live/quick.py). While Handsfree is muted, only words that
# name it count (`unmutes`).
_LIVE = r"live(?: mode)?"
_SWITCHES = (
    ("off", re.compile(rf"(?:turn|switch) off {_LIVE}|(?:turn|switch) {_LIVE} off|{_LIVE} off|(?:stop|end|exit|quit|leave) {_LIVE}")),
    ("mute", re.compile(rf"(?:handsfree|hands[ -]free) mute|mute (?:yourself|handsfree|hands[ -]free|{_LIVE}|(?:the )?(?:mic|microphone))|stop listening(?: to me)?|don't listen")),
    (
        "on",
        re.compile(
            rf"(?:turn|switch) on {_LIVE}|(?:turn|switch) {_LIVE} on|{_LIVE} on|(?:start|resume) {_LIVE}|go live"
            r"|un-?mute(?: (?:yourself|handsfree|hands[ -]free|live(?: mode)?|(?:the )?(?:mic|microphone)))?"
            r"|(?:start|keep) listening(?: to me)?|listen(?: to me)? again|wake up"
        ),
    ),
)


# Not "a new conversation": a chat app in front has a button by that name.
_TOPIC = (
    r"(?:(?:let's |lets )?(?:start|begin) )?(?:a )?(?:new|fresh|different) topic"
    r"|(?:restart|reset) (?:the |this |our )?(?:conversation|topic)|start fresh"
)
_TOPIC_THEN = re.compile(
    rf"^\s*(?:(?:hey|ok|okay|please|handsfree)[\s,]+)*(?:{_TOPIC})(?:\s+(?:please|now))?"
    r"\s*(?:[,.:;!-]+\s*(?:and\s+)?(?P<rest>.+))?[\s.!]*$",
    re.I | re.S,
)


def new_topic(text: str) -> str | None:
    """The user starts a new topic: what they asked with it ("New topic. Open
    Mail."), "" when that is all they said. None: something else."""
    m = _TOPIC_THEN.match(clean_transcript(text).replace("\u2019", "'"))
    if m is None:
        return None
    rest = re.sub(r"^(?:please|thanks|thank you|handsfree)[\s.!]*$", "", (m.group("rest") or "").strip(), flags=re.I)
    return rest


def live_switch(text: str) -> str | None:
    """What the whole utterance asks of Live itself: "off", "mute", "on"
    (also: listen again), or None."""
    s = _norm(clean_transcript(text)).replace("un mute", "unmute")
    for said in (s, _TRAIL.sub("", _LEAD.sub("", s)).strip()):
        for to, pattern in _SWITCHES:
            if pattern.fullmatch(said):
                return to
    return None


_NAMED = re.compile(rf"\bhands?[ -]?free\b|\b{_LIVE}\b")


def unmutes(text: str) -> bool:
    """While muted: do these words ask Handsfree to listen again? Only by its
    name ("Handsfree, unmute", "turn on live mode"). A bare "unmute" or "start
    listening" is said to a call or another app, or by someone in it."""
    s = _norm(clean_transcript(text)).replace("un mute", "unmute")
    if not _NAMED.search(s):
        return False
    return live_switch(re.sub(r"\bhands?[ -]?free\b", "handsfree", s)) == "on"
