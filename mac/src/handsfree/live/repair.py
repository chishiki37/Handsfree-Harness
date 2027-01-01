"""Mend the act lines a small local model writes almost right.

Hosted Live models follow the grammar in the prompt. Models you host yourself
(Qwen3-Omni 30B, MiniCPM-o 4.5 in our probes) call the right tool but write
its lines loosely, and each loose line costs a failed call and another model
turn, or worse, runs as something else:

    press command T          parsed as `press cmd` alone: the T was dropped
    ["type", "hello world"]  the verb and its argument as two items
    click the red square     no @"...", so it read as prose
    scroll down 500 pixels   scroll needs X Y DX DY
    click({"target": ...})   a tool that does not exist
    click @"a" type "b"      two commands on one line

`repair_lines` rewrites those into the grammar before the line is resolved
and safety-checked, so a mended line goes through exactly the same gate as a
well-formed one. It never invents an action: every rewrite keeps the verb the
model wrote and only fixes how its argument is spelled. A line it does not
recognize is returned unchanged for the parser to judge.

`tool_alias` maps a made-up tool named after a verb to the `act` line it
meant. Used only for self-hosted backends (LiveAgent.lenient).
"""

from __future__ import annotations

import json
import re

from ..commands import VERBS, parse_line, quote, split_commands
from ..draw import ALL_DRAW_VERBS, MAX_ANSWER

NOTCH_PX = 120  # instant.py: one scroll notch in screenshot pixels
PAGE = 0.85  # instant.py: a page is 85% of the frame height
POINTER_VERBS = ("click", "double", "move", "hover")
BARE_VERBS = {"click", "double", "move", "hover", "type", "press", "scroll", "open", "wait", "right"}
MODIFIER_WORDS = {
    "cmd": "cmd", "command": "cmd", "⌘": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
    "ctrl": "ctrl", "control": "ctrl", "⌃": "ctrl",
    "alt": "alt", "option": "alt", "opt": "alt", "⌥": "alt",
    "shift": "shift", "⇧": "shift",
    "fn": "fn",
}  # fmt: skip
# Targets that mean "wherever": scroll at the middle of the frame instead of looking one up.
ANYWHERE = {"screen", "the screen", "page", "the page", "window", "the window", "here", "current page", "content"}

_LEAD = re.compile(r"^\s*(?:[-*•>]+\s*|\d+[.)]\s+)?`*")
_QUOTED = re.compile(r"""^(?:"(.*)"|'(.*)'|“(.*)”)$""", re.S)
_NUMS = re.compile(r"^-?\d+(?:[\s,]+-?\d+)*(?:\s+(?:left|right|middle))?(?:\s+x\d+)?$")
_SCROLL_WORDS = re.compile(
    r"^(?:(up|down|left|right))?\s*(?:by\s+)?(?:(\d{1,5})\s*(pixels?|px|lines?|notch(?:es)?|times|steps|pages?)?"
    r"|(a\s+(?:full\s+)?page|half\s+a\s+page|a\s+(?:little\s+)?bit|a\s+little|a\s+lot|more))?$",
    re.I,
)
_WAIT = re.compile(r"^(\d+(?:\.\d+)?)\s*(ms|milliseconds?|s|secs?|seconds?)?$", re.I)


def _unquote(text: str) -> str:
    text = text.strip()
    m = _QUOTED.match(text)
    return next(g for g in m.groups() if g is not None) if m else text


def _target(text: str) -> str:
    """`the red square` / `"Send"` / `@Send button` / `on the Send button` -> @"..." (or a ref as is)."""
    text = text.strip().rstrip(".")
    if re.fullmatch(r"@?t\d+", text):
        return "@" + text.lstrip("@")
    text = _unquote(text.lstrip("@").strip())
    text = re.sub(r"^(?:on|at|to)\s+", "", text, flags=re.I)
    return '@"' + text.replace('"', "'") + '"'


def _press(rest: str) -> str | None:
    """`command T`, `cmd-shift-4`, `Command + T`, `command and T` -> cmd+t. None when it is not a combo."""
    parts = [p for p in re.split(r"\s*\+\s*|\s+and\s+|\s+|(?<=\w)-(?=\w)", rest.strip()) if p]
    if len(parts) < 2 or not all(p.lower() in MODIFIER_WORDS for p in parts[:-1]):
        return None
    return "press " + "+".join([MODIFIER_WORDS[p.lower()] for p in parts[:-1]] + [parts[-1].lower()])


def _scroll(rest: str, width: int | None, height: int | None) -> str | None:
    """Words or a bare DX DY -> `scroll CX CY DX DY` at the middle of the frame."""
    if not (width and height):
        return None
    cx, cy = width // 2, height // 2
    rest = rest.strip().rstrip(".")
    target = re.match(r"""^@(?:"([^"]+)"|'([^']+)')\s*(.*)$""", rest)
    if target:
        if (target.group(1) or target.group(2)).strip().lower() not in ANYWHERE:
            if _NUMS.match(target.group(3)):
                return None  # a real target with numbers: already well-formed
            moved = _scroll(target.group(3), width, height)  # scroll @"list" down
            return moved and "scroll " + rest[: target.start(3)].strip() + " " + " ".join(moved.split()[3:])
        rest = target.group(3).strip()
    two = re.fullmatch(r"(-?\d+)[\s,]+(-?\d+)", rest)
    if two:
        return f"scroll {cx} {cy} {two.group(1)} {two.group(2)}"
    m = _SCROLL_WORDS.match(rest)
    if not m or not rest:
        return None
    direction = (m.group(1) or "down").lower()
    if m.group(2):
        n, unit = int(m.group(2)), (m.group(3) or "").lower()
        if unit.startswith(("pixel", "px")):
            px = n
        elif unit.startswith("page"):
            px = round(n * PAGE * height)
        else:
            px = n * NOTCH_PX
    else:
        words = (m.group(4) or "").lower()
        if "half" in words:
            px = round(0.5 * PAGE * height)
        elif "page" in words:
            px = round(PAGE * height)
        elif "lot" in words:
            px = 8 * NOTCH_PX
        else:
            px = 3 * NOTCH_PX
    px = max(1, min(px, 5 * height))
    dx, dy = {"down": (0, px), "up": (0, -px), "right": (px, 0), "left": (-px, 0)}[direction]
    return f"scroll {cx} {cy} {dx} {dy}"


def repair_line(line: str, *, width: int | None = None, height: int | None = None) -> str:
    """One act line in the grammar, or the line unchanged when nothing here applies."""
    raw = line
    line = _LEAD.sub("", line).strip().strip("`").strip()
    call = re.match(r"^([A-Za-z_]+)\((.*)\)$", line, re.S)  # click("Send") / press(cmd+t)
    if call:
        line = f"{call.group(1)} {call.group(2)}"
    m = re.match(r"^([A-Za-z]+)(?:[\s_-]+(click))?\b[\s:]*(.*)$", line, re.S)
    if not m:
        return raw
    verb, second, rest = m.group(1).lower(), m.group(2), m.group(3).strip()
    if second:  # double click, right-click, left click
        if verb == "double":
            return f"double {_target(rest)}" if rest and not _NUMS.match(rest) else f"double {rest}"
        if verb == "right":
            return f"click {_target(rest)} right" if rest and not _NUMS.match(rest) else f"click {rest} right"
        if verb == "left":
            verb = "click"
        else:
            return raw
    if verb in POINTER_VERBS:
        verb = "move" if verb == "hover" else verb
        if not rest or _NUMS.match(rest) or rest.startswith("#"):
            return raw
        kind = re.match(r"""^@(["'])(.+?)\1\s+(tab|button|link|field|icon|menu|checkbox|item)\.?$""", rest, re.I)
        if kind:
            # click @"Inbox" tab: the kind of thing, written after the name, is part of the description
            return f'{verb} @"{kind.group(2)} {kind.group(3).lower()}"'
        place = re.match(
            r"""^@(["'])([^"']+)\1\s+((?:(?:tab|button|link|field|icon|menu|checkbox|item)\s+)?"""
            r"""(?:in|on|at|from|under|below|above|beside|near|next to)\s[^@"'#]+)$""",
            rest,
            re.I,
        )
        if place:
            # click @"Chat" in the left rail: where it is, written after the name
            return f'{verb} @"{place.group(2)} {place.group(3).strip().rstrip(".")}"'
        if re.match(r"""^@(?:"[^"]+"|'[^']+'|t\d+\b)""", rest):
            return raw  # already a target, perhaps with a button after it
        return f"{verb} {_target(rest)}"
    if verb == "press":
        return _press(rest) or raw
    if verb == "scroll":
        return _scroll(rest, width, height) or raw
    if verb == "wait":
        w = _WAIT.match(rest)
        if w and w.group(2) and w.group(2).lower().startswith("s"):
            return f"wait {round(float(w.group(1)) * 1000)}"
        return raw
    return raw


def repair_lines(lines, *, width: int | None = None, height: int | None = None, apart: bool = False) -> list[str]:
    """The batch with split items joined and each line mended. `apart`: several
    commands on one line are taken apart first (full-duplex Live, Muse Glimmer)."""
    items = [str(x) for x in lines if str(x).strip()]
    if apart:
        items = [part for x in items for part in split_commands(_NAMED_REF.sub(r"@\2", x))]
    joined: list[str] = []
    i = 0
    while i < len(items):
        item = items[i].strip()
        nxt = items[i + 1].strip() if i + 1 < len(items) else ""
        first = nxt.split(None, 1)[0].lower().strip('`"') if nxt else ""
        if item.lower() in BARE_VERBS and nxt and first not in BARE_VERBS and item.lower() != "wait":
            item = (
                f"{item} {nxt}" if item.lower() != "type" else "type " + '"' + _unquote(nxt).replace('"', '\\"') + '"'
            )
            i += 1
        joined.append(item)
        i += 1
    return [repair_line(x, width=width, height=height) for x in joined]


def tool_alias(name: str, args: dict) -> list[str] | None:
    """A call to a tool named after an act verb -> the act lines it meant, else None."""
    name = (name or "").lower().replace("-", "_")
    if not isinstance(args, dict):
        return None

    def first(*keys):
        return next(
            (str(args[k]) for k in keys if isinstance(args.get(k), (str, int, float)) and str(args[k]).strip()), ""
        )

    if name in ("click", "double", "double_click", "right_click", "move", "hover"):
        target = first("target", "element", "description", "name", "text", "label")
        if not target:
            return None
        verb = {"double_click": "double click", "right_click": "right click"}.get(name, name)
        return [f"{verb} {target}"]
    if name in ("type", "type_text", "write"):
        text = first("text", "content", "value")
        return ["type " + '"' + text.replace('"', '\\"') + '"'] if text else None
    if name in ("press", "press_key", "key", "hotkey"):
        key = first("key", "keys", "combo", "shortcut")
        return [f"press {key}"] if key else None
    if name == "scroll":
        how = first("direction", "amount", "lines")
        target = first("target", "element")
        return [f'scroll @"{target}" {how or "down"}' if target else f"scroll {how or 'down'}"]
    if name in ("open", "open_app", "launch"):
        app = first("app", "name", "target", "application")
        return [f'open "{app}"'] if app else None
    return None


def salvage_args(raw) -> dict | None:
    """Tool arguments that were not valid JSON -> a dict, or None when nothing can be read.

    Seen from self-hosted servers: a Python-style dict with single quotes, JSON cut
    off before its closing brackets, the whole call nested as {"name", "arguments"},
    a JSON string holding JSON, or just the command lines as plain text.
    """
    import ast
    import json

    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw.strip():
        return None
    text = raw.strip().strip("`").strip()
    text = re.sub(r"^</?tool_call>|</?tool_call>$", "", text).strip()
    candidates = [text] + [text + tail for tail in ('"]}', "]}", "}", '"}', '"]}}', "]}}", "}}")]
    for cand in candidates:
        for load in (json.loads, ast.literal_eval):
            try:
                value = load(cand)
            except Exception:
                continue
            if isinstance(value, str) and value.strip() != text:
                return salvage_args(value)
            if isinstance(value, dict):
                inner = value.get("arguments", value.get("parameters"))
                if "name" in value and inner is not None:
                    return salvage_args(inner) if not isinstance(inner, dict) else inner
                return value
            if isinstance(value, list):
                return {"lines": [str(x) for x in value]}
    quoted = re.findall(r'"((?:[^"\\]|\\.)+)"', text.split("lines", 1)[1]) if "lines" in text else []
    if quoted:
        return {"lines": [q.replace('\\"', '"') for q in quoted]}
    plain = [ln.strip() for ln in text.splitlines() if ln.strip()]
    if plain and all(ln.split(None, 1)[0].lower().strip("-*`") in BARE_VERBS for ln in plain):
        return {"lines": plain}
    return None


def normalize_act_args(args: dict, *, texts: bool = False) -> dict:
    """`act` arguments under another name -> {"lines": [...]}. Unknown shapes are returned unchanged."""
    if texts and isinstance(args, dict) and isinstance(args.get("lines"), str):
        # A list written as one piece of text, at times with the rest of the
        # call behind it (Muse Glimmer: '["press cmd+a"], "done": true').
        text = args["lines"].strip()
        lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
        if text.startswith("["):
            try:
                read, end = json.JSONDecoder().raw_decode(text)
            except ValueError:
                return args
            if isinstance(read, list):
                lines = [str(x) for x in read]
                if re.match(r'\s*,\s*"done"\s*:\s*true\b', text[end:]):
                    args = {"done": True, **args}
        return {**args, "lines": lines}
    if not isinstance(args, dict) or "lines" in args:
        return args
    for key in ("line", "commands", "command", "actions", "action", "steps", "cmds", "cmd"):
        value = args.get(key)
        if isinstance(value, str) and value.strip():
            return {"lines": [ln for ln in value.splitlines() if ln.strip()]}
        if isinstance(value, list) and value:
            return {"lines": [str(x) for x in value]}
    return args


_NAMED_REF = re.compile(r"""@(["'])(t\d+)\1""")
_NEXT_DRAWING = re.compile(r"\s+(?=(?:circle|ellipse|box|highlight|arrow|step|label|card|text|answer)\s+[@#\d\"])")
_LABELLED = re.compile(r"""(?:step\s+\d+|label|card|text|circle|box)\s+(@(?:"[^"]*"|t\d+))(?:\s+\d+)?\s+"((?:[^"\\]|\\.)*)"\s*""")


def draw_lines(lines) -> list[str]:
    """Draw lines as MiniCPM-o writes them, in the grammar (30 December 2026):

        circle @"t2" 40 step 1 @"t2" "we" step 2 @"t2" "to eat"

    That is three drawings on one line. @"t2" is the place that `find` called
    t2, and not something on the screen with that name, which it was searched
    for during 42 seconds. And notes that all belong to one place would lie on
    top of each other: they become one card.
    """
    out: list[str] = []
    for line in lines:
        line = _NAMED_REF.sub(r"@\2", str(line).strip())
        start = quoted = 0
        for i, c in enumerate(line):
            if c == '"' and (i == 0 or line[i - 1] != "\\"):
                quoted ^= 1
            elif c == " " and not quoted and i > start and _NEXT_DRAWING.match(line, i):
                out.append(line[start:i].strip())
                start = i
        out.append(line[start:].strip())
    out = [line for line in out if line]
    notes = [m for line in out if (m := _LABELLED.fullmatch(line))]
    if len(notes) >= 2 and len({m.group(1) for m in notes}) == 1:
        rest = [line for line in out if not _LABELLED.fullmatch(line) and line.split()[0] != "circle"]
        return [*rest, 'answer "' + "\\n".join("- " + m.group(2) for m in notes) + '"']
    return out


_ANSWER = re.compile(r'answer\b\s*:?\s*((?:@"[^"]*"|@t\d+|#\d+|\d+[\s,]+\d+)\s+(?=["\u201c]))?(.*)', re.S | re.I)
_OPTIONS = re.compile(r"(?:\s+[a-z_]+=\S+)*\s*")


def draw_items(lines) -> list[str]:
    """What a draw call was given, one drawing in each item. A text of several
    lines belongs to the `answer` before it: cut at its line breaks, a list of
    the numbers from one to ten was refused four times (1 January 2027)."""
    whole = isinstance(lines, str)
    out: list[str] = []
    for item in lines.splitlines() if whole else [str(x) for x in lines]:
        word = (item.split(None, 1) or [""])[0].lower().strip(":")
        known = word in ALL_DRAW_VERBS or word in VERBS
        if out and not known and (m := _ANSWER.fullmatch(out[-1])):
            text = m.group(2).strip()
            if whole or text[:1] in ("\"", "\u201c") and (len(text) < 2 or text[-1] not in "\"\u201d"):
                out[-1] += "\n" + item
                continue
        out.append(item)
    return [item.strip() for item in out if item.strip()]


def drawable(line: str) -> str:
    """`line` with its text in the quotes and escapes the grammar wants, when it
    cannot be read as it is: real line breaks, or quotes inside the quotes."""
    if "\n" not in line and parse_line(line) is not None and not hasattr(parse_line(line), "reason"):
        return line
    m = _ANSWER.fullmatch(line)
    if m is None:
        return re.sub(r"\s*\n\s*", r"\\n", line)
    text = m.group(2).strip()
    if text[:1] in ("\"", "\u201c"):
        end = max(text.rfind("\""), text.rfind("\u201d"))
        text = text[1:end] if end > 0 and _OPTIONS.fullmatch(text[end + 1 :]) else text[1:]
    if not text.strip():
        return line
    text = text.replace("\\n", "\n").replace('\\"', '"')
    if len(text) > MAX_ANSWER:
        text = text[: MAX_ANSWER - 2].rsplit(None, 1)[0] + " \u2026"
    return f"answer {m.group(1) or ''}{quote(text)}"
