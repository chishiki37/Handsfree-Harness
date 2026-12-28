"""Feedback and teaching, said or typed in plain words. English only, like
the quick commands; in any other language the request goes to the model as
before, and the control page works in every language.

Read narrowly on purpose: a request must never be swallowed as feedback.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

_LEAD = r"^(?:(?:hey\s+)?handsfree[,:]?\s+)?(?:please\s+)?"
_END = r"[\s.!]*$"

GOOD = re.compile(
    _LEAD
    + r"(?:yes[,.]?\s+)?(?:good job|great job|nice work|good work|well done|perfect|that worked|that works|exactly right"
    r"|that(?:'s| is| was) (?:right|correct|perfect|great|good|it|exactly right))(?:[,.]?\s+(?:thanks|thank you))?"
    + _END,
    re.I,
)
_WRONG = (
    r"(?:that(?:'s| is| was)?(?:n't| not)? (?:wrong|incorrect|a mistake|right|correct|what i (?:wanted|asked(?: for)?|meant|said))"
    r"|wrong|you did (?:it|that) wrong|(?:that|it) did(?:n't| not) work|bad job|not what i (?:wanted|asked(?: for)?|meant))"
)
BAD = re.compile(
    _LEAD
    + r"(?:no[,.]?\s+)?("
    + _WRONG
    + r")(?:\s*[,.;:!-]+\s*|\s+(?=because|i |you |it |next|use|don'?t)|[\s.!]*$)(.*)$",
    re.I | re.S,
)
# "that is right" is praise: the wrong list reads "that is not right" only.
_NEGATED = re.compile(r"\b(?:wrong|incorrect|mistake|not|bad)\b|n't\b", re.I)
TEACH = re.compile(
    _LEAD
    + r"((?:next time|from now on|in (?:the )?future|when(?:ever)? i (?:say|ask(?: you)?(?: for| to)?))\b[,:]?\s+.{4,})$",
    re.I | re.S,
)
REMEMBER = re.compile(_LEAD + r"remember(?:\s+that|\s+this)?\s*[:,]?\s+(.{4,})$", re.I | re.S)
FORGET = re.compile(
    _LEAD
    + r"forget\s+(?:what|everything|all)\s+you(?:'ve|\s+have)?\s+learn(?:ed|t)(?:\s+(?:about|in|for)\s+(.+?))?"
    + _END,
    re.I,
)
UNLEARN = re.compile(
    _LEAD
    + r"(?:unlearn (?:that|this|it)|forget (?:that|this|the last) lesson|forget what you just learn(?:ed|t))"
    + _END,
    re.I,
)
SHOW = re.compile(
    _LEAD + r"(?:(?:open|show)(?: me)?(?: the| your)? (?:harness(?: page)?|what you(?:'ve| have)? learn(?:ed|t))"
    r"|what have you learn(?:ed|t)(?: so far)?)[\s.?!]*$",
    re.I,
)
ALWAYS = re.compile(
    _LEAD
    + r"(?:yes[,.]?\s+)?(?:always allow (?:that|this|it|that tool)|(?:don't|do not) ask (?:me )?(?:again )?(?:for|about) (?:that|this|it)(?: again)?)"
    + _END,
    re.I,
)
_IN_APP = re.compile(r"^(?:in|for)\s+(this app|[\w .&-]{2,40}?)\s*[,:]\s+(.+)$", re.I | re.S)
_APP_END = re.compile(r"^(.+?)\s+in this app[\s.!]*$", re.I | re.S)


@dataclass
class Said:
    kind: str  # good | bad | teach | remember | forget | unlearn | show | always
    text: str = ""


def read(text: str) -> Said | None:
    t = " ".join(str(text or "").replace("’", "'").split())
    if not t or len(t) > 600:
        return None
    if SHOW.match(t):
        return Said("show")
    if ALWAYS.match(t):
        return Said("always")
    if UNLEARN.match(t):
        return Said("unlearn")
    if m := FORGET.match(t):
        return Said("forget", (m.group(1) or "").strip())
    if m := REMEMBER.match(t):
        return Said("remember", m.group(1).strip().rstrip("."))
    if m := TEACH.match(t):
        return Said("teach", m.group(1).strip().rstrip("."))
    if (m := BAD.match(t)) and _NEGATED.search(m.group(1)):
        return Said("bad", m.group(2).strip().rstrip("."))
    if GOOD.match(t):
        return Said("good")
    return None


def for_app(text: str, app: str | None, known: list[str] | None = None) -> tuple[str, str]:
    """("Mail", "sign as Sam") for "in Mail, sign as Sam" or "... in this app"
    ("" when it is for every app). A name counts only when it is an app:
    "in English, please" is not about an app called English."""
    if (m := _APP_END.match(text)) and app:
        return app, m.group(1).strip()
    if m := _IN_APP.match(text):
        name = m.group(1).strip()
        if name.lower() == "this app":
            return (app or "", m.group(2).strip()) if app else ("", text)
        for a in [app, *(known or [])]:
            if a and a.lower() == name.lower():
                return a, m.group(2).strip()
    return "", text
