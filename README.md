# Handsfree Harness

Talk to your Mac, and it does the thing. This copy also keeps what it learns: it scores how each request went, takes
your corrections, turns what keeps working into skills, and uses tools you connect.

A copy of Handsfree, which is a fork of [Freefall](https://github.com/walidboulanouar/freefall) (MIT). It has its own
app, settings, port (8885) and data, so it runs next to the original. Only one of them acts on the screen at a time.

## The harness

Everything is in `~/.handsfree-harness/`, in files you can edit. Changes count from the next request.

| | |
|---|---|
| `AGENTS.md` | Your standing rules, read with every request |
| `SOUL.md`, `USER.md` | How it talks with you, and who you are |
| `MEMORY.md` | Facts and preferences, one per line. `- [Mail] ...` for one app |
| `skills/<name>/SKILL.md` | Instructions for one job, in the format other harnesses use |
| `schedule/<name>.md` | Jobs at set times |
| `mcp.json` | Connected MCP servers and commands |
| `log/<date>.md` | What you asked each day and how it went |
| `learned/` | Lessons, their record, and a journal of requests |

**Look at it and change it** in Settings > Harness, or say "what have you learned?". It is one page, in
three groups: learning from you, what it can do, and what it always knows. Its Files section opens every supporting file to read or edit, and shows each one in Finder. Or in a terminal:
`.venv/bin/handsfree harness` (`lessons`, `forget ID`, `restore ID`, `skills`, `tools`, `teach`, `remember`).

### When clicks do not get through

After two actions in a row that change nothing on screen, Handsfree asks once and lets
[Cua Driver](https://github.com/trycua/cua) carry out the rest of that request. Cua presses controls through
accessibility and posts to the app itself, without the pointer. Only that last step changes: the same safety
checks run first, sending and deleting still ask, and Esc twice still stops it. It never types into password
fields or drives Handsfree's own windows. Install it with `make cua`; switch it off or check it under
Settings > Harness > Tools.

### Move to another Mac

1. Here: `make pack` (or Settings > Harness > Pack). It writes `move/handsfree-harness-data.tar.gz`: rules,
   memory, skills, lessons, tools, schedule, config and app settings. Keys written in `mcp.json` are in it, so
   keep it private.
2. Copy the whole project folder to the other Mac.
3. There: `make setup`. It builds the app, installs Cua, puts your data back and opens the app.
4. Turn on the permissions it lists under Settings > Harness, and add your API keys under Settings > Providers.

The new Mac needs macOS 14 or later, the Command Line Tools (`xcode-select --install`) and Python 3.11 or uv.

### Teach it by talking or typing

| Say | What happens |
|---|---|
| "Good job" | The way it was done counts for more |
| "That was wrong, use the Archive menu" | That way is marked as wrong, and what you said is kept for requests like it |
| "Next time, open links in Safari" | A rule. Add "in this app", or start with "in Mail, ...", for one app |
| "Remember that my editor is Zed" | A line in MEMORY.md |
| "Every weekday at 9, open my calendar" | A job under Schedule |
| "Always allow that" | The tool you just allowed stops asking |
| "Unlearn that" | Takes back the last lesson |
| "Forget what you learned about Mail" | Removes all of it for that app |

These phrases are read in English. A hosted Live model also passes on what you teach in your own words. In any other
case, use the page.

### How it learns

1. When a request ends, the steps that worked are kept as a lesson for that app and that kind of request. Clicks with no
   name, only a position, are not kept. Typed text never is.
2. The next request like it is told the lessons that fit, best record first.
3. Each result updates the record of the lessons that were told. One that keeps going wrong is dropped.
4. After a failure or a correction, the model you use is asked for one lesson. This is a small extra model call. It
   gets the request, the steps and the error, no picture.
5. A way of two or more steps that worked three times becomes a skill, marked as learned.

What you remove is not learned again. Your own rules and skills are never dropped by themselves. Points 1, 4 and 5 have
a switch on the page, and so has looking back.

### Your own skills

Add one on the page, drop a folder into `skills/`, or run `handsfree harness skills add PATH` (a `SKILL.md`, a folder,
a folder of skills, a `.zip` or a `.skill`). Skills are instructions: scripts inside one are not run. A skill can point
to other text files in its folder, and they are read when needed.

### Looking back

After ten quiet minutes, at most every six hours and with five new requests, the model you use goes over the latest ones
(or press Suggestions > Look back now). By itself it may add a lesson, drop one it learned, or improve a skill it wrote. A
fact about you, a new skill or a change to your skill waits under Suggestions until you accept it. It is only sent
requests that the same model did. Skills it wrote and nobody used for 30 days are switched off, and after 90 days moved to
`trash/`. "Keep as is" protects one from both.

### Jobs at set times

`weekdays 09:00`, `mon, thu 10:00`, `daily 18:30` or `every 2 hours`, in this Mac's time. A job starts only while the Mac
is awake, Handsfree is running and nothing else is going on. More than an hour late, it is missed. It asks before it
starts, unless you say otherwise for that job, and it never has more rights than a request you type.

### Changing your mind halfway

Type or say more while a task you gave the planner is running, and it changes course. "Stop" stops it. In Live, just talk.

### How it compares

Built after the pattern that Grok Bot, OpenClaw and Hermes Agent share: plain files for rules and memory, skills read only
when needed, tools through MCP, approval before risky steps, a log that can be searched, jobs, and learning in the
background. Left out: running shell commands, chat channels such as Telegram, and several agents at once.

### Tools and MCP servers

Paste a server's setup block on the page, or edit `mcp.json`:

```json
{"mcpServers": {"github": {"command": "npx", "args": ["-y", "SERVER-PACKAGE"], "env": {"TOKEN": "..."}},
                "notes": {"url": "https://example.com/mcp", "headers": {"Authorization": "Bearer ..."}}},
 "commands": {"open_note": {"description": "Open a note by name", "run": ["open", "obsidian://open?file={name}"],
                            "parameters": {"name": "the note's name"}}}}
```

`handsfree harness tools check` connects to each one and says what is wrong. A server that signs in through the browser
needs `npx mcp-remote URL` as its command.

A tool asks before each use, in the same place as a send or a delete, until you press "Asks first" for it on the page.
Your Safety setting "no confirmations" covers tools too. Servers never get the model API keys. Nothing learned, and no
skill, changes a safety check.

## Build it

Needs macOS 14 or later, the Command Line Tools (`xcode-select --install`) and `uv` (`brew install uv`).

```bash
make app && make open
```

Then allow **Screen & System Audio Recording**, **Accessibility** and **Microphone** for Handsfree Harness in System
Settings > Privacy & Security. macOS treats it as a new app, so the original's permissions do not carry over.

The first build copies the original Handsfree's settings, notes and what it learned, if they are there
(`scripts/import-handsfree.sh`). It changes nothing in the original. API keys are not copied: add them in Settings >
Providers. Speech models are shared, so they are not downloaded again.

## Which model does what

Settings > Models has one row per job. Each can use a different model.

| Job | What it does | Can run on |
|---|---|---|
| **Listening** | Turns your speech into text (STT) | This Mac (Parakeet, Canary, Whisper), your Whisper server, OpenAI, Google |
| **Live** | The fast model you talk to while Live is on. Sees the screen and acts | Your server, OpenAI, Google |
| **Long jobs** | Takes over from Live when a request needs many steps | Same as Planner, or another server |
| **Planner** | Handles what you type, and hold-to-talk, when Live is off | Your server, Ollama, LM Studio, OpenRouter, OpenAI, Anthropic, Google, DeepSeek, a ChatGPT plan |
| **Click finder** | Finds a button by sight when an app does not name it. Used in Live | Your server, Google, or off |
| **Safety check** | Judges each action before it runs | Built-in rules, OpenAI, Google |
| **Speaking** | Reads replies out loud | This Mac, OpenAI, or off |

- **Providers** (its own page) holds keys and addresses once. Add your own server or any OpenAI-compatible service,
  rename it, change its address or key, and every job that uses it follows.
- **Quick setup** fills every job at once from your own servers, OpenAI or Google.
- **Check** asks a server which models it serves. Leave the model on "Whatever it serves" and it follows the server.
- For a model on another machine, open an SSH tunnel and enter the local end, such as `127.0.0.1:18082`. The
  engine refuses plain `http://` to another machine, because it would send your screen unencrypted.
- What Settings shows is what runs. `~/.config/handsfree-harness/config.toml` is read for model choices on the first
  launch only; options with no switch in the app (names, wake word) still live there.

**The engine** ("brain" in the code) is not a model. It is the background program that runs your requests and
calls the models above. The app starts and stops it. Its settings are under Advanced.

## Approve, mute and Live, by key or by voice

| | Shortcut | Say |
|---|---|---|
| Approve what it is asking | `Control-Command-Return` | "Yes", with `live_voice_confirm = true` |
| Live on or off | `Control-Command-L` | On: hold the talk keys, "turn on live mode". Off: "turn off live mode" |
| Mute or unmute Live | `Control-Command-M` | "Handsfree, mute", "stop listening". Then "unmute" |

"Unmute" is heard only when a speech model on this Mac does the listening. Otherwise muting closes the microphone, so
use the shortcut. "Mute" on its own still mutes the Mac's sound. Change the keys under Settings > Shortcuts.

## Where things are

| | |
|---|---|
| Settings file | `~/.config/handsfree-harness/config.toml` |
| What it learned, memory | `~/.handsfree-harness/` |
| Log | `~/Library/Logs/HandsfreeHarness/brain.log` |
| App settings | `defaults read ai.handsfree.harness` |

[SETUP.md](SETUP.md) has the steps for serving the models yourself. There is no built-in update: change the source
and run `make app` again.

Tests: `make test`. `docs/` and `assets/` are the original project's website and pictures, unchanged.
