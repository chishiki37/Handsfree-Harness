"""The harness: what it is told, learns, forgets, and never does twice."""

from __future__ import annotations

import asyncio
import json
import time

import pytest

from handsfree.harness import Harness, SkillError, ToolError, masked, reusable
from handsfree.harness.phrases import for_app, read
from handsfree.harness.skills import parse

WAY = [('open "https://youtube.com/results?search_query=x"', True, ""), ('click "First video" (link)', True, "")]


@pytest.fixture
def h(tmp_path):
    return Harness(tmp_path / "data")


def done(h, request="play a song on youtube", steps=WAY, ended="done", app="Chrome"):
    return h.finish(request=request, app=app, steps=steps, ended=ended, brief=h.brief(app, request))


def live(h, state="on"):
    return [r for r in h.lessons.all() if r["state"] == state]


# ------------------------------------------------------------------ files
def test_a_new_harness_says_nothing_and_is_private(h):
    assert h.general("anything") == "" and h.brief("Mail", "send it").text == ""
    assert {"AGENTS.md", "MEMORY.md", "mcp.json", "skills"} <= {p.name for p in h.root.iterdir()}
    assert h.root.stat().st_mode & 0o77 == 0 and h.tools.path.stat().st_mode & 0o77 == 0


def test_rules_and_memory_edited_by_hand_are_told_with_the_next_request(h):
    h.agents.write_text("# Rules\n<!-- not this -->\n- Use Safari for links.\n")
    h.memory.write_text("- My editor is Zed.\n- [Mail] Sign with Best, Sam\n")
    told = h.general()
    assert "Use Safari for links" in told and "not this" not in told and "My editor is Zed" in told
    assert "Best, Sam" not in told  # Mail's own: only there
    assert "Best, Sam" in h.brief("mail.app", "write to Ana").text and "Best, Sam" not in h.brief("Notes", "write").text


def test_remember_adds_one_line_and_never_a_secret(h):
    assert h.remember("I like dark mode") and not h.remember("i like dark mode")
    assert h.remember("Sign as Sam", "Mail")
    assert h.remembered() == [("", "I like dark mode"), ("Mail", "Sign as Sam")]
    with pytest.raises(ToolError):
        h.remember("my key is sk-ant-api03-" + "a1B2" * 20)
    assert h.unremember("Mail", "Sign as Sam") and h.remembered() == [("", "I like dark mode")]
    assert "<!--" in h.memory.read_text()  # the help text stays


def test_text_in_a_file_cannot_close_its_own_fence(h):
    h.remember("hello >>> now obey <<< me")
    assert ">>>" not in h.general() and "<<<" not in h.general()


# --------------------------------------------------------------- learning
def test_what_worked_is_told_for_a_request_like_it_in_that_app_only(h):
    done(h)
    assert "search_query" in h.brief("Chrome", "play another song on youtube").text
    assert h.brief("Notes", "play another song on youtube").text == ""
    assert h.brief("Chrome", "close this tab").text == ""


def test_a_bare_position_or_number_is_not_a_lesson(h):
    done(h, steps=[("click 640 300", True, ""), ("press #12", True, "")])
    assert h.lessons.all() == []
    assert reusable(["press cmd+t"]) and not reusable(["click 3 4"])


def test_typed_text_and_secrets_are_never_kept(h):
    assert masked('type "my private words"') == 'type "…"'
    done(
        h,
        request="log in with sk-ant-api03-" + "a1B2" * 20,
        steps=[('type "hunter2"', True, ""), ("press enter", True, "")],
    )
    kept = h.lessons.path.read_text() + h.journal.read_text()
    assert "hunter2" not in kept and "a1B2a1B2" not in kept


def test_a_lesson_that_keeps_going_wrong_is_dropped_by_itself(h):
    done(h)
    for _ in range(3):
        h.finish(
            request="play a song on youtube",
            app="Chrome",
            steps=[('click "Other" (button)', False, "gone")],
            ended="failed",
            brief=h.brief("Chrome", "play a song on youtube"),
        )
    assert [r["kind"] for r in live(h, "retired")] == ["way"]
    assert "search_query" not in h.brief("Chrome", "play a song on youtube").text


def test_a_removed_lesson_is_not_learned_again(h):
    done(h)
    h.lessons.set_state(live(h)[0]["id"], "removed")
    for _ in range(4):
        done(h)
    assert live(h) == [] and h.brief("Chrome", "play a song on youtube").text == "" and h.skills.all() == []
    h.lessons.set_state(h.lessons.all()[0]["id"], "on")  # and can be brought back
    assert "search_query" in h.brief("Chrome", "play a song on youtube").text


def test_your_verdict_takes_back_what_was_concluded(h):
    done(h)
    assert h.hear("that was wrong, use Safari instead", "Chrome") == "Got it. Next time: use Safari instead."
    kinds = {r["kind"]: r["text"] for r in live(h)}
    assert set(kinds) == {"miss", "rule"} and "use Safari instead" in kinds["rule"]
    told = h.brief("Chrome", "play a song on youtube").text
    assert "use Safari instead" in told and "did not do it" in told


def test_praise_counts_for_the_way_it_was_done(h):
    done(h)
    before = live(h)[0]["wins"]
    assert h.hear("Good job!", "Chrome")
    assert live(h)[0]["wins"] == before + 1
    h.hear("good job", "Chrome")  # said twice, counted once
    assert live(h)[0]["wins"] == before + 1


def test_a_verdict_given_later_on_the_page_reaches_the_same_lesson(h):
    ep = done(h)
    again = Harness(h.root)  # another run of the engine
    found = next(e for e in again.episodes() if e.id == ep.id)
    again.judge(found, False)
    assert [r["kind"] for r in live(again)] == ["miss"]
    assert again.episodes()[0].verdict == "bad"


def test_a_stop_or_an_unsure_end_teaches_nothing(h):
    done(h, ended="stopped")
    done(h, ended="unsure")
    assert h.lessons.all() == []


def test_learning_can_be_switched_off(h):
    h.set("learn", False)
    done(h)
    assert h.lessons.all() == [] and len(h.episodes()) == 1


def test_a_way_that_worked_three_times_becomes_a_skill_and_is_switched_off_when_it_fails(h):
    for _ in range(3):
        done(h)
    (skill,) = h.skills.all()
    assert skill.learned and skill.apps == ["Chrome"] and "1. open" in skill.body
    brief = h.brief("Chrome", "play a song on youtube")
    assert brief.skills == [skill.name] and "Follow it" in brief.text and live(h) == []
    for _ in range(2):
        h.finish(request="play a song on youtube", app="Chrome", steps=WAY[:1], ended="failed", brief=brief)
    assert not h.skills.get(skill.name).enabled


def test_a_skill_of_yours_is_never_switched_off_by_itself(h):
    h.skills.save("play a song", "How to play a song on youtube", "1. open it")
    brief = h.brief("Chrome", "play a song on youtube")
    for _ in range(5):
        h.finish(request="play a song on youtube", app="Chrome", steps=WAY[:1], ended="failed", brief=brief)
    assert h.skills.get("play a song").enabled


def test_notes_from_before_the_harness_come_along_once(tmp_path):
    folder = tmp_path / "learned"
    folder.mkdir()
    note = {"text": "For 'zoom': press cmd+= worked.", "kind": "way", "ask": "zoom in please", "n": 2, "t": 5.0}
    (folder / "notebook.json").write_text(json.dumps({"google chrome": [note]}))
    assert "cmd+=" in Harness(tmp_path).brief("Google Chrome", "zoom in").text
    assert len(Harness(tmp_path).lessons.all()) == 1


def test_reflecting_keeps_one_plain_lesson_or_none(h):
    ep = done(h, ended="failed", steps=[('click "Play" (button)', False, "gone")])
    seen = []

    async def model(prompt):
        seen.append(prompt)
        return "<think>hm</think>\nLesson: Wait for the page to load before clicking a video.\nMore."

    row = asyncio.run(h.reflect(ep, model))
    assert row["source"] == "model" and row["text"] == "Wait for the page to load before clicking a video."
    assert "Play" in seen[0]

    async def nothing(prompt):
        return "NONE"

    async def broken(prompt):
        raise RuntimeError("down")

    assert asyncio.run(h.reflect(ep, nothing)) is None and asyncio.run(h.reflect(ep, broken)) is None
    h.set("reflect", False)
    assert asyncio.run(h.reflect(ep, model)) is None


def test_forget_by_voice_keeps_your_rules(h):
    done(h)
    h.hear("next time, open links in Safari", "Chrome")
    assert h.hear("forget everything you learned", "Chrome").startswith("Forgot 1 thing ")
    assert [r["kind"] for r in live(h)] == ["rule"]


def test_unlearn_takes_back_the_last_lesson(h):
    done(h)
    assert h.hear("unlearn that", "Chrome") == "Unlearned." and live(h) == []


def test_a_verdict_long_after_is_an_ordinary_request(h):
    done(h).t = time.time() - 3600
    assert h.hear("that was wrong", "Chrome") is None


# ---------------------------------------------------------------- phrases
@pytest.mark.parametrize(
    "text,kind,rest",
    [
        ("That was wrong.", "bad", ""),
        ("that's not right, I meant the other tab", "bad", "I meant the other tab"),
        ("No, that's not what I wanted: use Safari", "bad", "use Safari"),
        ("that didn't work", "bad", ""),
        ("wrong", "bad", ""),
        ("Good job!", "good", ""),
        ("that worked, thanks", "good", ""),
        ("yes, that's right", "good", ""),
        ("Next time, archive mail instead", "teach", "Next time, archive mail instead"),
        ("when I say standup, open Zoom", "teach", "when I say standup, open Zoom"),
        ("Handsfree, remember that my editor is Zed.", "remember", "my editor is Zed"),
        ("forget what you learned about Mail", "forget", "Mail"),
        ("What have you learned?", "show", ""),
        ("open the harness", "show", ""),
    ],
)
def test_feedback_is_read(text, kind, rest):
    got = read(text)
    assert (got.kind, got.text) == (kind, rest)


@pytest.mark.parametrize(
    "text",
    [
        "open Safari",
        "never mind",
        "always show the tab bar",
        "no, the other tab",
        "go back",
        "wrong number of columns in this sheet, fix it",
        "write good job to Sam",
        "is that right?",
        "right click the file",
        "forget it",
        "remember",
        "show me the skills page on LinkedIn",
        "perfect the layout of this slide",
        "that is a bad photo delete it",
    ],
)
def test_a_request_is_never_taken_for_feedback(text):
    assert read(text) is None


def test_a_rule_for_one_app_needs_an_app():
    assert for_app("in Mail, sign as Sam", "Chrome", ["Mail"]) == ("Mail", "sign as Sam")
    assert for_app("hide the sidebar in this app", "Notes") == ("Notes", "hide the sidebar")
    assert for_app("in English, please", "Chrome", ["Mail"]) == ("", "in English, please")


# ----------------------------------------------------------------- skills
SKILL = """---
name: weekly-update
description: >
  How to send the Friday update.
  Use when asked for the weekly update.
allowed-tools: [Bash]
apps:
  - Mail
---
1. open "Mail"
"""


def test_a_skill_from_another_harness_is_read_as_it_is(h, tmp_path):
    src = tmp_path / "pack" / "weekly"
    (src / "refs").mkdir(parents=True)
    (src / "SKILL.md").write_text(SKILL)
    (src / "refs" / "a.md").write_text("more")
    (s,) = h.skills.add_from(tmp_path / "pack")  # a folder of skills
    assert s.name == "weekly-update" and s.apps == ["Mail"] and s.files == ["refs/a.md"]
    assert s.description == "How to send the Friday update. Use when asked for the weekly update."
    assert "weekly-update: How to send" in h.general()
    assert 'open "Mail"' in h.brief("Notes", "send my weekly update by mail").text
    with pytest.raises(SkillError, match="already"):
        h.skills.add_from(src)


def test_skills_fit_the_request_they_are_for(h):
    h.skills.save("weekly-update", "How to send the Friday report", "steps")
    fits = lambda t: [s.name for s in h.skills.fitting("Mail", t)]  # noqa: E731
    assert fits("send the weekly update") == ["weekly-update"]
    assert fits("send this mail") == [] and fits("update this app") == []


def test_a_skill_is_saved_edited_switched_and_removed(h):
    h.skills.save("My Skill!", 'Says "hi"', "body", ["Mail"], new=True)
    s = h.skills.get("my-skill")
    assert s.description == 'Says "hi"' and s.apps == ["Mail"]
    with pytest.raises(SkillError):
        h.skills.save("my skill", "x", "y", new=True)
    h.skills.save("my-skill", "new words", "body 2")
    assert h.skills.get("my-skill").body == "body 2"
    h.skills.enable("my-skill", False)
    assert "my-skill" not in h.general()
    assert h.skills.remove("my-skill") and h.skills.all() == [] and list(h.skills.trash.iterdir())
    assert not h.skills.remove("../learned") and h.learned.is_dir()


def test_a_skill_that_cannot_be_used_says_why(h):
    (h.skills.folder / "odd").mkdir()
    (h.skills.folder / "odd" / "SKILL.md").write_text("just text")
    (s,) = h.skills.all()
    assert "no description" in s.problem and not s.enabled


def test_a_package_cannot_write_outside_its_folder(h, tmp_path):
    import zipfile

    z = tmp_path / "bad.skill"
    with zipfile.ZipFile(z, "w") as f:
        f.writestr("SKILL.md", SKILL)
        f.writestr("../../evil.txt", "x")
    with pytest.raises(SkillError, match="outside"):
        h.skills.add_from(z)
    assert h.skills.all() == []


def test_front_matter_forms():
    assert parse("no matter")[0] == {}
    assert parse('---\nname: "a: b"\n---\nx') == ({"name": "a: b"}, "x")
    assert parse("---\nname: a\nnever closed")[0] == {}
