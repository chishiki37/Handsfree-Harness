"""Cua Driver (https://github.com/trycua/cua), the second way to act.

When clicks and keys do not reach an app, the same lines are carried out
through Cua's driver instead: it presses controls through accessibility and
posts to the app's own process, without the pointer. Only the last step
changes. The planner writes the same lines, and each one passes the same
safety gate, confirmations and stop as before it gets here.

The driver is an MCP server on this Mac (`make cua` installs it). It runs
only once a task needs it, and its tools are never offered to the model.
"""

from __future__ import annotations

import os
import re
import shutil
from pathlib import Path

from ..commands import Command, element_name, element_role, quote
from .store import words
from .tools import Server, ToolError, cut, describe_result, search_path

APPS = ("/Applications", "~/Applications")
# Off unless you turn it on yourself (cua-driver telemetry enable).
ENV = {"CUA_DRIVER_RS_TELEMETRY_ENABLED": "0", "CUA_TELEMETRY_ENABLED": "0"}
VERBS = {"click", "double", "drag", "scroll", "type", "press", "el_press", "el_type", "el_focus"}
MAX_READ = 1500  # controls read from one window
MAX_TOLD = 60  # controls named to the model
# Never driven this way: our own windows, and the system's password prompts.
KEEP_OUT = ("handsfree", "cuadriver", "cua driver", "securityagent", "loginwindow", "coreauthui", "universalaccessauthwarn")
PRESSES = {"axpress", "press", "click", "activate", "axpick", "axopen", "axconfirm", "toggle", "jump"}
WHEEL_PX = 60  # of a `scroll` line, per notch
MODIFIERS = {"cmd": "cmd", "shift": "shift", "option": "option", "control": "ctrl", "fn": "fn"}
KEYS = {"forwarddelete": "forward_delete"}


def find() -> str | None:
    """The installed driver, or None."""
    if given := os.environ.get("HANDSFREE_CUA"):
        return given if Path(given).exists() else None
    if hit := shutil.which("cua-driver", path=search_path()):
        return hit
    for folder in APPS:
        p = Path(folder).expanduser() / "CuaDriver.app/Contents/MacOS/cua-driver"
        if p.exists():
            return str(p)
    return None


class Cua:
    """The driver's process. One per harness, started when first needed."""

    def __init__(self, logs: Path):
        self.logs = logs
        self.server: Server | None = None

    async def ask(self, tool: str, args: dict | None = None) -> dict:
        """The tool's structured answer. ToolError says why there is none."""
        if self.server is None:
            path = find()
            if path is None:
                raise ToolError("Cua is not installed: run make cua in the project folder")
            self.server = Server("cua", {"command": path, "args": ["mcp"], "env": ENV}, self.logs)
        result = await self.server.ask(tool, args or {})
        data = result.structuredContent if isinstance(result.structuredContent, dict) else {}
        if result.isError:
            why = data.get("hint") or describe_result(result)[1]
            raise ToolError(cut(" ".join(str(why).split()), 300))
        return data

    async def check(self) -> str:
        """Whether it can work here, in a line."""
        got = await self.ask("check_permissions")
        missing = [
            name
            for key, name in (("accessibility", "Accessibility"), ("screen_recording", "Screen Recording"))
            if got.get(key) is False
        ]
        if missing:
            return f"Cua still needs {' and '.join(missing)}. Run: cua-driver permissions grant"
        await self.ask("list_windows", {"on_screen_only": True})
        return "Cua is ready."

    async def close(self) -> None:
        server, self.server = self.server, None
        if server is not None:
            await server.close()


def _num(v) -> float:
    return float(v) if isinstance(v, (int, float)) and not isinstance(v, bool) else 0.0


class Screen:
    """Pixels of a frame <-> points of the screen."""

    def __init__(self, frame, displays: dict):
        region = frame.meta.get("region")
        if not (isinstance(region, list) and len(region) == 4):
            d = displays.get(frame.meta.get("display")) or {}
            origin = d.get("origin") or [0, 0]
            region = [origin[0], origin[1], d.get("width_pt"), d.get("height_pt")]
        self.x, self.y, w, h = map(_num, region)
        if w <= 0 or h <= 0:
            raise ToolError("it is not known where this picture is on the screen")
        self.sx, self.sy = frame.width / w, frame.height / h
        self.width, self.height = frame.width, frame.height

    def point(self, px: float, py: float) -> tuple[float, float]:
        return self.x + (px + 0.5) / self.sx, self.y + (py + 0.5) / self.sy

    def rect(self, f: dict) -> dict:
        x, y = (_num(f.get("x")) - self.x) * self.sx, (_num(f.get("y")) - self.y) * self.sy
        return {
            "x": round(x),
            "y": round(y),
            "w": max(1, round(_num(f.get("w")) * self.sx)),
            "h": max(1, round(_num(f.get("h")) * self.sy)),
        }


class Hands:
    """Cua acting for one task, in one app."""

    def __init__(self, cua: Cua, app: str):
        self.cua, self.app = cua, app
        self.window: dict = {}
        self.windows: list[dict] = []
        self.elements: list[dict] = []
        self.last: tuple | None = None  # the control pressed last
        self.focus = -1  # element_index of what has the keyboard
        self.note = ""  # what the driver said of the last line, for the model

    # -------------------------------------------------------------- looking
    async def look(self, screen: Screen) -> None:
        """Read the app's front window: what is in it, and where."""
        if any(k in self.app.lower().replace(" ", "") for k in (w.replace(" ", "") for w in KEEP_OUT)):
            raise ToolError(f"{self.app} is not driven this way")
        got = await self.cua.ask("list_windows", {"app": self.app})
        rows = [w for w in got.get("windows") or [] if isinstance(w, dict) and w.get("is_on_screen") and not w.get("kind")]
        rows = [w for w in rows if _num((w.get("bounds") or {}).get("width")) > 1]
        rows.sort(key=lambda w: -_num(w.get("z_index")))
        if not rows:
            raise ToolError(f"Cua sees no window of {self.app}")
        self.windows, self.window = rows, rows[0]
        got = await self.cua.ask(
            "get_window_state",
            {
                **self._of(self.window),
                "tree_format": "elements",
                "include_screenshot": False,
                "max_elements": MAX_READ,
                "timeout_ms": 8000,
            },
        )
        m = re.match(r"\[(\d+)\]", str(got.get("focused_element") or ""))
        self.focus = int(m.group(1)) if m else -1
        whole = _num(self.window["bounds"].get("width")) * _num(self.window["bounds"].get("height"))
        self.elements = []
        for e in got.get("elements") or []:
            f = e.get("frame") if isinstance(e, dict) else None
            if not isinstance(f, dict) or not e.get("element_token"):
                continue
            presses = any(str(a).lower() in PRESSES for a in e.get("actions") or [])
            if not presses and _num(f.get("w")) * _num(f.get("h")) > whole / 2:
                continue  # a pane, not a control
            el = {
                "role": str(e.get("role") or ""),
                "title": e.get("title") or e.get("label"),
                "label": e.get("description"),
                "placeholder": e.get("placeholder"),
                "id": e.get("automation_id"),
                "value": e.get("value"),
                "enabled": e.get("enabled") is not False,
                "token": e["element_token"],
                "focused": e.get("element_index") == self.focus,
                "presses": presses,
                "secure": "secure" in f"{e.get('role')} {e.get('subrole')}".lower() or "password" in str(e.get("role")),
                **screen.rect(f),
            }
            cx, cy = el["x"] + el["w"] // 2, el["y"] + el["h"] // 2
            if 0 <= cx < screen.width and 0 <= cy < screen.height:
                self.elements.append({k: v for k, v in el.items() if v is not None})

    def hit(self, x: int, y: int) -> dict | None:
        """The control at a point of the frame: the smallest that can be
        pressed, else the smallest there is."""
        at = [e for e in self.elements if e["x"] <= x < e["x"] + e["w"] and e["y"] <= y < e["y"] + e["h"]]
        return min(at, key=lambda e: (not e["presses"], e["w"] * e["h"]), default=None)

    def told(self, request: str, space: str, screen: Screen) -> str:
        """The controls of the window for the model: all of it is searched,
        and those that share words with the request come first."""
        want = set(words(request))
        named = [e for e in self.elements if element_name(e) or e.get("value")]
        ranked = sorted(named, key=lambda e: -len(want & set(words(f"{element_name(e)} {e.get('value') or ''}"))))
        out = []
        for e in ranked[:MAX_TOLD]:
            x, y = e["x"] + e["w"] // 2, e["y"] + e["h"] // 2
            if space == "norm1000":
                x, y = round(x * 1000 / screen.width), round(y * 1000 / screen.height)
            name, value = element_name(e), "" if e["secure"] else str(e.get("value") or "")
            line = f"{element_role(e)} {quote(name[:60])}" + (f" = {quote(value[:60])}" if value and value != name else "")
            out.append(f"{line}{'' if e['enabled'] else ' (disabled)'} @{x},{y}")
        more = len(named) - len(out)
        return "; ".join(out) + (f"; and {more} more" if more > 0 else "")

    # --------------------------------------------------------------- acting
    @staticmethod
    def _of(w: dict) -> dict:
        return {"pid": w["pid"], "window_id": w["window_id"]}

    async def _pixel(self, screen: Screen, px: int, py: int) -> tuple[dict, float, float]:
        """The app's front window at that point, and the point in the
        window's own picture, whatever its scale."""
        x, y = screen.point(px, py)
        for w in self.windows:
            b = w["bounds"]
            if b["x"] <= x < b["x"] + b["width"] and b["y"] <= y < b["y"] + b["height"]:
                break
        else:
            raise ToolError(f"that point is not in a window of {self.app}")
        got = await self.cua.ask(
            "get_window_state", {**self._of(w), "include_accessibility_tree": False, "screenshot_format": "jpeg"}
        )
        b = got.get("window_bounds")
        if not got.get("screenshot_frame_valid") or not isinstance(b, dict):
            raise ToolError("Cua could not measure the window. It needs Screen Recording: cua-driver permissions grant")
        return (
            w,
            (x - b["x"]) * _num(got.get("screenshot_width")) / b["width"],
            (y - b["y"]) * _num(got.get("screenshot_height")) / b["height"],
        )

    def _judge(self, got: dict) -> bool:
        """Whether it was sent. The driver says so when it doubts an effect."""
        effect = str(got.get("effect") or "")
        if effect == "refused":
            err = got.get("error") if isinstance(got.get("error"), dict) else {}
            self.note = str(got.get("hint") or err.get("hint") or got.get("summary") or "it was refused")[:300]
            return False
        self.note = "it probably had no effect" if effect == "suspected_noop" else ""
        return True

    async def do(self, cmd: Command, screen: Screen) -> str | None:
        """Carry out one checked line. None: sent. Otherwise why not."""
        self.note = ""
        try:
            return None if await self._do(cmd, screen) else f"cua: {self.note}"
        except ToolError as exc:
            return f"cua: {exc}"
        except (KeyError, TypeError, ZeroDivisionError) as exc:
            return f"cua: its answer could not be read ({type(exc).__name__})"

    async def _do(self, cmd: Command, screen: Screen) -> bool:
        a, ask = cmd.args, self.cua.ask
        el = None
        if cmd.verb.startswith("el_"):
            ref = a["element"]
            x, y = ref["x"] + ref["w"] // 2, ref["y"] + ref["h"] // 2
            el = self.hit(x, y)
        elif cmd.verb in ("click", "double"):
            x, y = a["x"], a["y"]
            el = self.hit(x, y)
        if el is not None and not el["enabled"] and cmd.verb != "el_focus":
            raise ToolError("that control is disabled right now")

        if cmd.verb in ("click", "double", "el_press", "el_focus"):
            button = a.get("button") or "left"
            count = 2 if cmd.verb == "double" else int(a.get("count") or 1)
            if el is not None and el["presses"] and button == "left" and count == 1 and cmd.verb != "el_focus":
                again, self.last = self.last == (el["role"], element_name(el), el["x"], el["y"]), (
                    el["role"],
                    element_name(el),
                    el["x"],
                    el["y"],
                )
                # Pressed a second time, it is clicked where it is instead.
                if not again and self._judge(await ask("click", {"element_token": el["token"]})):
                    return True
            return await self._click_at(screen, x, y, button, count)
        if cmd.verb == "el_type":
            if el is None:
                raise ToolError("Cua does not see that field")
            self._not_secret(el)
            return self._judge(await ask("type_text", {"element_token": el["token"], "text": a["text"]}))
        if cmd.verb == "type":
            for e in self.elements:
                if e["focused"]:
                    self._not_secret(e)
            return self._judge(await ask("type_text", {**self._of(self.window), "text": a["text"]}))
        if cmd.verb == "press":
            keys = [k.removeprefix("right") if k != "right" else k for k in a["keys"]]
            plain = [k for k in keys if k not in MODIFIERS]
            if len(plain) != 1:
                raise ToolError("one key with modifiers at a time")
            held = [MODIFIERS[k] for k in keys if k in MODIFIERS]
            args = {**self._of(self.window), "key": KEYS.get(plain[0], plain[0])}
            return self._judge(await ask("press_key", {**args, "modifiers": held} if held else args))
        if cmd.verb == "scroll":
            w, wx, wy = await self._pixel(screen, a["x"], a["y"])
            sent = True
            for d, less, more in ((a["dy"], "up", "down"), (a["dx"], "left", "right")):
                if d and sent:
                    n = min(50, max(1, round(abs(d) / WHEEL_PX)))
                    at = {**self._of(w), "x": wx, "y": wy, "direction": less if d < 0 else more, "amount": n}
                    sent = self._judge(await ask("scroll", at))
            return sent
        w, x1, y1 = await self._pixel(screen, a["x1"], a["y1"])
        w2, x2, y2 = await self._pixel(screen, a["x2"], a["y2"])
        if w is not w2:
            raise ToolError("a drag must start and end in the same window")
        return self._judge(await ask("drag", {**self._of(w), "from_x": x1, "from_y": y1, "to_x": x2, "to_y": y2}))

    async def _click_at(self, screen: Screen, px: int, py: int, button: str, count: int) -> bool:
        w, x, y = await self._pixel(screen, px, py)
        return self._judge(
            await self.cua.ask("click", {**self._of(w), "x": x, "y": y, "button": button, "count": count})
        )

    @staticmethod
    def _not_secret(el: dict) -> None:
        if el["secure"]:
            raise ToolError("passwords are not typed this way: ask the user to type it")
