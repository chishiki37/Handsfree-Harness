"""Showing where words are on the screen (31 December 2026)."""

import asyncio
import re
from io import BytesIO

import pytest
from PIL import Image, ImageDraw, ImageFont
from test_live_minicpm_duplex import acting

from handsfree.live import pointing, reading
from handsfree.live.composite import View
from handsfree.types import Frame

W, H = 1280, 831
HEADING, WORDS = (400, 140, 480, 30), (440, 142, 190, 26)  # "2.6 [Measure Words] & How Much"


LINE = "2.6 Measure Words & How Much"
FONT = ImageFont.load_default(24)


def shot(shift=0, line=LINE, *, dark=False):
    paper, pen = ((30, 30, 34), (235, 235, 235)) if dark else ((255, 255, 255), (20, 20, 20))
    im = Image.new("RGB", (W, H), paper)
    ImageDraw.Draw(im).text((400, 140 + shift), line, fill=pen, font=FONT)
    out = BytesIO()
    im.save(out, "JPEG", quality=90)
    return Frame(out.getvalue(), W, H, 0.0)


def real(words, line=LINE):
    """Where `words` are in shot(): (x, width)."""
    return 400 + FONT.getlength(line[: line.find(words)]), FONT.getlength(words)


class Eyes:
    """Muse: it reads what is printed, and knows the line but not where in it."""

    name, supports_images = "local-planner:glimmer_1_5", True

    def __init__(self, found, *, reads=LINE):
        self.found, self.reads, self.asked = found, reads, []

    async def stream(self, messages, *, images=(), tools=(), max_tokens=0):
        text = messages[-1].content
        self.asked.append((text, images[0].width, images[0].height))
        yield self.reads if "Write down exactly" in text else self.found


def look(eyes, question="circle the words measure words", frame=None):
    return asyncio.run(pointing.Look(eyes, frame or shot()).find(question))


def found(words, x, y=156, kind="FOUND"):
    return f'Sure.{kind} "{words}" {round(x * 1000 / W)} {round(y * 1000 / H)}\n'


@pytest.mark.parametrize(
    "words",
    [
        "Where is Shuliyang Si written on this page?",
        "Now can you circle the words, measure words written on this page?",
        "Can you point to the word measure on this page?",
        "Can you find the word measure on this page?",
        "Show me where the save button is.",
        "Where's the play button here?",
        "Highlight the verb in this sentence.",
        "Draw a circle around the title.",
    ],
)
def test_what_is_to_be_pointed_out(words):
    assert pointing.to_point(words)


@pytest.mark.parametrize(
    "words",
    [
        "Where is Paris?",
        "Where are you?",
        "What does this word mean?",
        "Open the page here.",
        "Can you click on the circle here?",
        "Draw a cat.",
        "Read what's written here.",
        "",
    ],
)
def test_and_what_is_not(words):
    assert not pointing.to_point(words)


@pytest.mark.parametrize("dark", [False, True])
@pytest.mark.parametrize("off", [-120, 0, 120])
@pytest.mark.parametrize("words", ["Measure Words", "Measure", "How Much", "2.6"])
def test_the_words_are_boxed_though_the_point_is_beside_them(words, off, dark):
    x, w = real(words)
    eyes = Eyes(found(words, min(max(405, x + w / 2 + off), 740)))
    ((text, box),) = look(eyes, frame=shot(dark=dark))
    assert text == words and abs(box[0] - x) <= 5 and abs(box[0] + box[2] - x - w) <= 5
    assert 138 <= box[1] <= 150 and 158 <= box[1] + box[3] <= 170
    assert len(eyes.asked) == 2 and eyes.asked[1][2] < 120  # the whole screen, then that line
    assert "the way it sounded" in eyes.asked[0][0]


def test_what_muse_answered_on_31_december():
    """ "power cuts" at 372 242 of 1000: 178 pixels to the left of it."""
    line = "Grok Bot: The main points are power cuts, shortages of fuel and food,"
    im = Image.new("RGB", (W, H), "white")
    ImageDraw.Draw(im).text((340, 188), line, fill="black", font=ImageFont.load_default(20))
    out = BytesIO()
    im.save(out, "JPEG", quality=85)
    ((_, box),) = look(Eyes('FOUND "power cuts" 372 242', reads=line), frame=Frame(out.getvalue(), W, H, 0.0))
    want = 340 + ImageFont.load_default(20).getlength(line[: line.find("power")])
    assert abs(box[0] - want) <= 4 and 92 <= box[2] <= 108


def test_words_that_are_not_there_are_not_pointed_at():
    assert look(Eyes("NOT THERE")) == []
    assert look(Eyes(found("Liangzi", 500))) == []  # it is not in what is read there
    assert look(Eyes(found("Measure Words", 900, 600))) == []  # nothing is written there


def test_a_word_in_two_places_of_a_line_is_marked_where_it_was_meant():
    line = "one word and then once more the same word"
    last = 400 + FONT.getlength(line[: line.rfind("word")])
    ((_, box),) = look(Eyes(found("word", last + 10), reads=line), frame=shot(line=line))
    assert abs(box[0] - last) <= 5


def test_a_short_word_is_not_found_inside_another():
    line = "No one is on time"
    ((_, box),) = look(Eyes(found("on", 420), reads=line), frame=shot(line=line))
    assert abs(box[0] - real("on time", line)[0]) <= 5


def test_an_icon_is_marked_at_its_place():
    eyes = Eyes(found("the save icon", 900, 600, "THING"))
    ((text, (x, y, w, h)),) = look(eyes)
    assert text == "the save icon" and x < 900 < x + w and y < 600 < y + h and len(eyes.asked) == 1


@pytest.mark.parametrize(
    ("line", "words", "spans"),
    [
        ("数量词 (shùliàngcí) is it", "shuliangci", ["shùliàngcí"]),
        ("我们今天晚上吃火锅", "今天", ["今天"]),
        ("someone on one", "one", ["one"]),
        ("Power cuts, again", "power cuts", ["Power cuts"]),
        ("nothing", "", []),
    ],
)
def test_where_words_are_in_a_line(line, words, spans):
    assert [line[a:b] for a, b in pointing._in_line(line, words)] == spans


def test_odd_replies_are_no_place():
    for reply in ("NOT THERE", 'FOUND "x" 1200 3', "It is at the top.", 'FOUND "x"', 'FOUND "" 3 3'):
        assert pointing.places(reply, W, H) == []
    assert pointing.places('Sure.FOUND "a \\"b\\"" (500, 500)', 200, 100) == [(True, 'a "b"', (100, 50))]


def test_a_control_of_that_very_name_needs_no_look():
    def names(c):
        return [c["label"]]

    controls = [
        {"label": "Save", "x": 5, "y": 6, "w": 40, "h": 20},
        {"label": "Save as", "x": 60, "y": 6, "w": 60, "h": 20},
    ]
    assert pointing.named_exactly("Show me where the save is.", controls, names) == (5, 6, 40, 20)
    assert (
        pointing.named_exactly(
            "Circle measure words.", [{**controls[0], "label": "2.6 Measure Words & How Much"}], names
        )
        is None
    )
    assert pointing.named_exactly("Where is save here?", [controls[0], {**controls[0], "x": 500}], names) is None


def told(monkeypatch, question, found, *, now=None):
    async def run():
        a, b, _ = acting(monkeypatch)
        ran = []

        async def live_act(lines, **kw):
            ran.extend(lines)
            return [f"{x} (ok)" for x in lines]

        async def view():
            return View(shot(), pointer=(900, 600))

        async def find(self, q, hints=None):
            return found

        monkeypatch.setattr(pointing.Look, "find", find)
        a.s.live_act, a._view, a.resolver = live_act, view, type("R", (), {"ax_query": None})()
        a.s.ring.push(now or shot())
        assert a._about_screen(question)
        return await a._read_screen(Eyes("NOT THERE"), question), ran

    return asyncio.run(run())


def test_the_agent_marks_it_and_says_what_is_there(monkeypatch):
    said, ran = told(monkeypatch, "Where is Shuliyang Si written on this page?", [("数量词", WORDS)])
    assert said == "Here: 数量词." and len(ran) == 1 and ran[0].startswith("box 435 138 200 34")
    said, ran = told(monkeypatch, "Circle the word measure on this page.", [("Measure", WORDS)])
    assert ran[0].startswith("ellipse ")


def test_it_says_when_it_is_not_there_and_when_the_page_moved(monkeypatch):
    said, ran = told(monkeypatch, "Where is Liangxi written on this page?", [])
    assert "can't find that" in said and not ran
    said, ran = told(monkeypatch, "Circle the word measure on this page.", [("Measure", WORDS)], now=shot(shift=200))
    assert "moved" in said and not ran


def test_reading_is_still_reading():
    assert reading.about_screen("What does this word mean?") and not pointing.to_point("What does this word mean?")
    assert re.match(r"box \d+ \d+ \d+ \d+ color=red$", pointing.line((0, 0, 1280, 20), shot()))


# ------------------------------------------------------------------ as it was asked at 11:34
PAGE = [
    "2.6 Measure Words & How Much",
    "A measure word, 量词 (liàngcí), is used with numbers.",
    "Together they are 数量词 (shùliàngcí). In Chinese, 汉字 (hànzì)",
]


@pytest.mark.parametrize(
    ("asked", "printed"),
    [
        ("Where is Measurewards?", ["Measure Words"]),
        ("Where is Shul Yangsi?", ["shùliàngcí"]),
        ("Where's Liangxi?", ["liàngcí"]),
        ("Where is Shuliyang Si written on this page?", ["shùliàngcí"]),
        ("Now can you circle the words, measure words written on this page?", ["Measure Words"]),
        ("Where is Paris?", []),
        ("Where is it?", []),
    ],
)
def test_what_was_misheard_is_known_by_its_sound(asked, printed):
    assert pointing.sounding_like(asked, PAGE) == printed


@pytest.mark.parametrize(
    "words", ["Where is Measurewards?", "Where's Liangxi?", "Okay, where is Shul Yangsi?", "Where is Paris?"]
)
def test_a_plain_where_is_looked_for_on_the_page_first(words):
    assert pointing.may_point(words)


@pytest.mark.parametrize(
    "words", ["Where are you?", "Where were you born?", "What is Liangxi?", "Where is he?", "Open where is it"]
)
def test_but_not_every_where(words):
    assert not pointing.may_point(words)


def agent(monkeypatch, eyes, controls, line=LINE):
    a, b, _ = acting(monkeypatch)
    ran = []

    async def live_act(lines, **kw):
        ran.extend(lines)
        return [f"{x} (ok)" for x in lines]

    async def view():
        return View(shot(line=line), pointer=(900, 600))

    async def ax_query():
        return controls

    async def emit(event, **data):
        pass

    async def never(*args, **kw):
        raise AssertionError("the click model was asked")

    r = a.resolver
    r.ax_query, r.find = ax_query, never
    a.s.live_act, a._view, a.s.emit, a._eyes, a.lenient = live_act, view, emit, eyes, True
    a.s.ring.push(shot(line=line))
    return a, ran


def static(label, x=400, y=140, w=360, h=30):
    return {"label": label, "role": "AXStaticText", "x": x, "y": y, "w": w, "h": h}


def test_wheres_liangxi_is_answered_from_the_page(monkeypatch):
    line = "A measure word, liàngcí, is used with numbers."

    async def run():
        eyes = Eyes(found("liàngcí", 700), reads=line)
        a, ran = agent(monkeypatch, eyes, [static(line)], line)
        assert a._about_screen("Where's Liangxi?")
        return await a._read_screen(eyes, "Where's Liangxi?"), ran, eyes

    said, ran, eyes = asyncio.run(run())
    x, w = real("liàngcí", line)
    left, _, wide, _ = (int(v) for v in ran[0].split()[1:5])
    assert said == "Here: liàngcí." and abs(left + 5 - x) <= 6 and abs(wide - 10 - w) <= 8
    assert 'The page has "liàngcí" on it' in eyes.asked[0][0]


def test_where_is_paris_is_left_to_the_live_model(monkeypatch):
    async def run():
        a, ran = agent(monkeypatch, Eyes("NOT THERE"), [])
        assert a._about_screen("Where is Paris?")
        plain = await a._read_screen(a._eyes, "Where is Paris?")
        assert a._about_screen("Where is Paris written on this page?")
        return plain, await a._read_screen(a._eyes, "Where is Paris written on this page?"), ran

    plain, sure, ran = asyncio.run(run())
    assert plain == "" and "can't find that" in sure and ran == []


def test_the_live_models_own_find_and_circle_are_exact_too(monkeypatch):
    """However it was asked: MiniCPM-o calls find, and then draws `circle @t1 30`."""

    async def run():
        a, ran = agent(monkeypatch, Eyes(found("Measure Words", 640)), [static(LINE)])
        got = await a.tool_find("Measure Words section")
        out = await a.tool_draw([f'circle @"{got["ref"]}" 30'])
        a._eyes.found = "NOT THERE"
        gone = await a.tool_find("Liangxi")
        return got, out, ran, gone

    got, out, ran, gone = asyncio.run(run())
    x, w = real("Measure Words")
    left, _, wide, _ = (int(v) for v in ran[0].split()[1:5])
    assert got["via"] == "look" and out["ok"] and ran[0].startswith("ellipse ")
    assert left < x and left + wide > x + w and wide < 1.6 * w
    assert gone == {"ok": True, "found": False, "target": "Liangxi"}


def test_a_button_is_still_found_at_once(monkeypatch):
    async def run():
        eyes = Eyes("NOT THERE")
        a, _ = agent(monkeypatch, eyes, [{"label": "Save", "role": "AXButton", "x": 900, "y": 20, "w": 60, "h": 24}])
        return await a.tool_find("save button"), await a._read_screen(eyes, "Where is the save button?"), eyes

    got, said, eyes = asyncio.run(run())
    assert got["via"] == "ax" and said == "Here it is." and eyes.asked == []
