"""Which app the user named, when the Live model writes down another.

MiniCPM-o heard "Not ChatGPT, Grok Bot", answered "I'll switch to Grokbot", and
handed the planner "Open ChatGPT and ..." (30 December 2026, three times). The
transcript made beside it had the name right each time. So for a full-duplex
model the app comes from the transcript, by rule and not by another model, and
only where the user plainly named one app to use: "in", "with", "open", "ask"
before it, a "not that one, this one", or the name alone.
"""

from __future__ import annotations

import re
from collections.abc import Sequence
from dataclasses import dataclass
from difflib import SequenceMatcher

from ..apps import SPOKEN, App
from ..audio.names import same, sound

_WORD = re.compile(r"[A-Za-z0-9][A-Za-z0-9+'.-]*[A-Za-z0-9+]|[A-Za-z0-9]")
_GO = r"open|launch|start|reopen|go to|switch to|bring up"
_OPENING = re.compile(rf"\b(?:{_GO})\s+(?:up\s+)?(?:the\s+|my\s+)?$", re.I)
_USING = re.compile(rf"\b(?:{_GO}|in|into|inside|with|use|using|via|through|ask|tell|on|to)\s+(?:the\s+|my\s+)?$", re.I)
# "Open Slack", and not "open Slack pricing in the browser"
_AND_THAT_IS_ALL = re.compile(r"\s*(?:$|[,.;:!?]|(?:app|and|please|now|for|to|then|again|so|instead)\b)", re.I)
_NOT = re.compile(r"(?:\bnot|\bno|n't|\binstead of|\brather than|\bnever)\s+(?:[A-Za-z']+\s+){0,3}$", re.I)
# Apps whose name is an everyday word: a mention of the word is no mention of the app.
_EVERYDAY = frozenset(
    "notes mail numbers pages messages preview music photos maps news home books clock weather stocks calendar "
    "reminders contacts shortcuts tips podcasts tv terminal console chess dictionary calculator passwords journal "
    "games phone code word settings time people drive meet teams things craft bear arc spark".split()
)


@dataclass(frozen=True)
class Mention:
    app: App
    start: int
    end: int
    meant: bool  # not "not ChatGPT"
    used: bool  # something is to be done in it
    opened: bool  # it is to be opened


def _squash(text: str) -> str:
    return "".join(re.findall(r"[a-z0-9]+", text.lower()))


def _hard(text: str) -> str:
    """How it sounds, with the soft consonants hard: "GrogPod" and "Grok Bot" are one."""
    return re.sub(r"(.)\1+", r"\1", sound(text).translate(str.maketrans("bdgvz", "ptkfs")))


def _exactly(phrase: str, apps: Sequence[App]) -> App | None:
    said = _squash(phrase)
    if len(said) < 3:
        return None
    by_name = {_squash(a.name): a for a in reversed(apps)}
    if said in by_name:
        return by_name[said]
    for known in SPOKEN.get(" ".join(phrase.lower().split()), ()):
        if _squash(known) in by_name:
            return by_name[_squash(known)]
    return None


def _nearly(phrase: str, apps: Sequence[App]) -> tuple[float, App] | None:
    """The app `phrase` is a misheard name of, and how near it is."""
    said = _squash(phrase)
    if len(said) < 6:
        return None
    near = []
    for a in apps:
        name = _squash(a.name)
        if a.reachable and len(name) >= 6 and abs(len(name) - len(said)) <= 2:
            alike = len(_hard(name)) >= 5 and _hard(said) == _hard(name)
            if alike or same(phrase, a.name):
                near.append((SequenceMatcher(None, said, name).ratio(), a))
    return near[0] if len(near) == 1 else None


def _which(phrase: str, apps: Sequence[App]) -> App | None:
    near = _exactly(phrase, apps)
    return near or (n[1] if (n := _nearly(phrase, apps)) else None)


def mentions(text: str, apps: Sequence[App]) -> list[Mention]:
    """The installed apps that `text` names, in order."""
    words = list(_WORD.finditer(text))
    spans = [  # not across a comma or a full stop: that is not one name
        (i, n, words[i].start(), words[i + n - 1].end())
        for i in range(len(words))
        for n in (3, 2, 1)
        if i + n <= len(words)
        and not re.search(r"[,.;:!?\n\"]", _WORD.sub("", text[words[i].start() : words[i + n - 1].end()]))
    ]
    exact = [(1.0 + n, i, n, s, e, app) for i, n, s, e in spans if (app := _exactly(text[s:e], apps))]
    near = [(got[0], i, n, s, e, got[1]) for i, n, s, e in spans if (got := _nearly(text[s:e], apps))]
    taken: list[tuple[int, int, App]] = []
    for _, _, _, s, e, app in sorted(exact + near, key=lambda c: -c[0]):  # the surest first, and no word twice
        if all(e <= s2 or s >= e2 for s2, e2, _ in taken):
            taken.append((s, e, app))
    out, last = [], 0
    for s, e, app in sorted(taken, key=lambda c: c[0]):
        before, last = text[last:s].rstrip("\"“'"), e
        after = text[e:].lstrip("\"”'")
        opened = bool(_OPENING.search(before)) and bool(_AND_THAT_IS_ALL.match(after))
        if _squash(text[s:e]) in _EVERYDAY and not (opened and text[s].isupper()):
            continue
        out.append(Mention(app, s, e, not _NOT.search(before), bool(_USING.search(before)), opened))
    return out


def wanted(said: Sequence[str], apps: Sequence[App], *, to_open: bool = False) -> tuple[App | None, set[str]]:
    """The one app the newest of `said` that names any wants used, and the apps
    it turns down. (None, ...) when it names none, or more than one."""
    for text in reversed(said):
        found = mentions(text, apps)
        if not found:
            continue
        refused = {m.app.name for m in found if not m.meant}
        rest = len(_squash(text)) - sum(len(_squash(text[m.start : m.end])) for m in found)
        plainly = bool(refused) or rest <= 6  # "Not ChatGPT, Grok Bot." or just "Grok Bot, please"
        use = {
            m.app.name: m.app
            for m in found
            if m.meant and (plainly or (m.opened if to_open else m.used)) and m.app.name not in refused
        }
        return (next(iter(use.values())) if len(use) == 1 else None), refused
    return None, set()


def _short_for(said: str, name: str) -> bool:
    """They said "Grok" and the model wrote "Grok Bot": that may well be the one."""
    return set(said.lower().split()) <= set(name.lower().split())


def put_right(text: str, said: Sequence[str], apps: Sequence[App]) -> tuple[str, str, str]:
    """`text`, a job as the Live model wrote it, with the app the user named.
    -> (text, the app it had, the app it has now); "" and "" when it stays."""
    app, _ = wanted(said, apps)
    if app is None:
        return text, "", ""
    theirs = mentions(text, apps)
    if any(m.meant and _short_for(app.name, m.app.name) for m in theirs):
        return text, "", ""
    heard = {m.app.name for t in said for m in mentions(t, apps) if m.meant}
    wrong = {m.app.name for m in theirs if m.meant and m.app.name not in heard}
    if not wrong:
        return f"{text.rstrip()} Do this in the app {app.name}.", "", app.name
    if len(wrong) > 1:
        return text, "", ""
    return replace(text, next(iter(wrong)), app.name, apps), next(iter(wrong)), app.name


def replace(text: str, old: str, new: str, apps: Sequence[App]) -> str:
    for m in reversed(mentions(text, apps)):
        if m.app.name == old:
            text = text[: m.start] + new + text[m.end :]
    return text


def spelled(text: str, apps: Sequence[App]) -> str:
    """`text` with the names of apps as this Mac has them: the planner took
    "Grokbot" for a website and went to open Chrome."""
    for m in reversed(mentions(text, apps)):
        said = text[m.start : m.end]
        if said != m.app.name and (_squash(said) == _squash(m.app.name) or _nearly(said, apps)):
            text = text[: m.start] + m.app.name + text[m.end :]
    return text


def open_right(name: str, said: Sequence[str], apps: Sequence[App]) -> str:
    """The app to open where the model wrote `name`: the one the user asked to
    have opened, or `name`."""
    app, _ = wanted(said, apps, to_open=True)
    theirs = _which(name, apps)
    if app is None or theirs is None or _short_for(app.name, theirs.name):
        return name
    if any(m.meant and m.app.name == theirs.name for t in said for m in mentions(t, apps)):
        return name  # they named it too
    return app.name
