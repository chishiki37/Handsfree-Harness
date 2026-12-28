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

### Show it once

Say or type "Watch me do this: send Sam the weekly report", then do the job yourself. The bar shows that it is watching.
Say "done", or press **Done** in the bar, and it lists the steps in plain words. Nothing is kept before you save.

| Say | What happens |
|---|---|
| "Leave out step 2" | Drops that step |
| "Step 3 should say Hello" | Changes what is typed there |
| "The subject changes" | Asks for it each time. "The subject stays" is the opposite |
| "Call it weekly report" | Names it |
| "Save it" | Keeps it as a skill. "Never mind" throws it away, also while it watches |

- **What it notes:** the app, and the name of each button or field. Never where it was on the screen. What you typed is
  read from the field, not from your keys.
- **What it never notes:** what is in a password field (the step only says that you type it yourself), password managers,
  terminals, and text that looks like a password or a card number. Right-clicks, drags and drawing are not noted either.
- **What changes:** a word that is in your request and also in a step is a blank. Show it with "Sam", and later ask the
  same for Priya.
- **It is a skill, not a macro.** You can read and change it on the page, where it says "You showed it". The model
  follows it step by step, with the same questions before it sends or deletes. If a button is missing, it stops and asks.
- **If it keeps failing,** it tells you and asks you to show it again. It is never changed or switched off by itself.
- **It works less well** in apps that do not name their buttons (some web apps, Teams). Such a step says "no name, so I
  may not find it again". Name it ("step 4 is the Send button") or leave the step out.
- It stops watching after 3 minutes without a step, after 15 minutes, or at 40 steps, and then shows what it has.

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

Settings > Models has one row per job. Each can use a different model. For Live, Long jobs, Planner and Click finder:
pick a **provider**, then one of its **models** from the list it reports. "Add a provider" is in the same menu.

| Job | What it does | Can run on |
|---|---|---|
| **Listening** | Turns your speech into text (STT) | This Mac (Parakeet, Canary, Whisper), your Whisper server or a provider you added, OpenAI, Google |
| **Live** | The fast model you talk to while Live is on. Sees the screen and acts | Any provider you added, Google, OpenAI, OpenRouter, Anthropic, Ollama, LM Studio |
| **Long jobs** | Takes over from Live when a request needs many steps | Same as Planner, any provider you added, OpenRouter, OpenAI, Anthropic, Google, Ollama, LM Studio |
| **Planner** | Handles what you type, and hold-to-talk, when Live is off | Any provider you added, Ollama, LM Studio, OpenRouter, OpenAI, Anthropic, Google, DeepSeek, a ChatGPT plan |
| **Click finder** | Finds a button by sight when an app does not name it. Used in Live | Any provider you added, Google, OpenRouter, OpenAI, Anthropic, Ollama, LM Studio, or off |
| **Meetings** | Reads who is speaking, writes the notes and answers while you observe a meeting. Must take pictures | Same as Planner, any provider you added, OpenRouter, OpenAI, Anthropic, Google, Ollama, LM Studio |
| **Safety check** | Judges each action before it runs | Built-in rules, OpenAI, Google |
| **Speaking** | Reads replies out loud | This Mac, any provider you added, Google, ElevenLabs, OpenAI, or off. Set under Voice |

- **Providers** (its own page) holds keys and addresses once. Add your own server or any OpenAI-compatible service,
  rename it, change its address or key, and every job that uses it follows. It is asked for its models before it is
  added, so a wrong address or key shows at once. Server addresses set in earlier versions became providers by
  themselves, named after their port or host.
- **Quick setup** fills every job at once from your own servers, OpenAI or Google.
- **Check** asks a server which models it serves. For a server on this Mac, leave the model on "Whatever it serves" and it follows the server.
- For a model on another machine, open an SSH tunnel and enter the local end, such as `127.0.0.1:8100`. The
  engine refuses plain `http://` to another machine, because it would send your screen unencrypted.
- What Settings shows is what runs. `~/.config/handsfree-harness/config.toml` is read for model choices on the first
  launch only; options with no switch in the app (names, wake word) still live there.

**The engine** ("brain" in the code) is not a model. It is the background program that runs your requests and
calls the models above. The app starts and stops it. Its settings are under Advanced.

## The bar and the window

- **What it has:** what Handsfree is doing, **Stop** while there is something to stop, the microphone, and the house,
  which opens Home. The microphone takes one request: click, talk, click to send. With Live on it mutes and unmutes.
  With Live on or notes being taken the bar says so. The other options are on Home.
- **Type in the bar:** click its text, type a command and press `Return`. `Shift-Return` adds a line, and
  the bar grows with what you type. The app you are in stays in front, so the command is about that app. `Esc` leaves it
  and keeps what you typed.
- **Close it:** point at the bar for its close button. Closing also turns Live off and stops what is running. The bar
  comes back when you next open or use Handsfree, or with **Show the bar** on Home. While notes are
  taken there is no close button.
- **Home:** shows whether Live and meeting notes are on and which mode is picked, then what is running or your last three
  tasks. The quick actions turn captions, reading aloud, the bar and, in Live, the microphone on or off. Point at any option to
  see what a click does, and its shortcut.
- **Meetings:** past meetings with their notes, transcript and slides. **Online** opens a short wizard, **In the room** asks one question.
- **One window:** the menu-bar icon, the house button and `Shift-Command-Space` open Home. History, Meetings and Settings
  are in its sidebar. If the window covers a place Handsfree is about to click, it closes by itself.

## Replies: captions, voice, or both

Captions and voice are switched separately, with **Captions** and **Read aloud** on Home, or in Settings > Voice. A dot on
the bar's house button means a reply came while captions were off.
`Control-Command-H` turns the voice on or off from any app; change it in Settings > Shortcuts.

- **Who speaks:** This Mac (no key, nothing leaves it), Google, ElevenLabs, OpenAI, or a server you add with OpenAI's
  `/audio/speech`, such as Kokoro on this Mac. Each keeps its own model and voice. A service is sent the text of every
  spoken reply. If it fails, this Mac speaks and Settings > Voice says why.
- **OpenAI** turns its speech models off on January 6, 2027.
- **In Live:** a realtime model (Google, OpenAI) speaks with its own voice. Any other model only writes, and its replies
  are read out in the voice you picked.
- **To stop a reply:** hold the talk keys, press `Esc`, or start talking in Live. Without **Cancel echo**, Handsfree does
  not listen while it speaks. It never speaks while a meeting is written down.

## When it does not hear you

Live tells a voice from other sound with a small speech detector that runs on this Mac. Settings > Voice has two things for it:

- **How far away you speak:** Near, Normal (the default) or Far. Normal and Far also hear a quiet voice, but only while your
  speech becomes text on this Mac (Settings > Models > Listening).
- **Check the microphone:** shows how loud you are from where you sit, and whether Live would hear you. The sound is only
  measured: nothing is kept, turned into text or sent on. It ends after a minute.

What leaves this Mac does not grow with it:

| Your speech becomes text | A quiet voice |
|---|---|
| At a company, or your voice itself goes to a model on a server | Is not taken, whatever you pick. The detector only keeps coughs, doors and fans out |
| On this Mac, and requests go to a model on a server | Is turned into text here, and dropped unless it starts with "Handsfree" (or your wake word), or is "stop" |
| On this Mac, and every model runs here too | Counts like any other. On Far it must start with "Handsfree" |

So from across the room, say "Handsfree, open my calendar". A voice loud enough to be heard before needs no name, as before.
Without the detector (it needs the on-device speech packages that `make app` installs) loudness alone decides, as before; the
microphone check says so. `live_detector = false` in `config.toml` turns it off. Google's, OpenAI's and Qwen's own
Live services listen for themselves, so none of this changes them.

## Observe a meeting

A mode of Live for Zoom, Teams and Slack meetings. On Home or under Meetings, press
**Online**, pick the meeting, then **Tell everyone and start**. For people around this Mac, press **In room** and confirm
that everyone knows. Either turns Live on when it is off.

1. Handsfree posts in the meeting's chat that notes are being taken. Nothing is recorded before that. If it cannot
   post, it asks you to tell people yourself.
2. It writes down who said what. Your microphone is you. The other names are read off the meeting's window by the
   **Meetings** model (Settings > Models). A name it cannot read becomes "Someone".
3. Say "Handsfree" and a question, or type one in the window. The answer shows as a caption, and in the chat if you
   turn that on. By default anyone in the meeting can ask; you choose this for each meeting. Others only ever get an
   answer in words: nothing said in a meeting can control the Mac.
4. **Stop** writes the notes: summary, decisions, actions, open questions.

Everything is in `~/.handsfree-harness/meetings`, one folder per meeting: `notes.md`, `transcript.md` and pictures of
shared slides. No sound is kept. The transcript goes to the Meetings model, and the sound to your Listening model.

**In the room.** Under Where, pick **In the room** when there is no online meeting. It writes down what the microphone
hears and everything this Mac plays, from every app (a call, a video, a notification). Nothing is posted: you tell
people yourself, then press **Everyone knows**. One microphone cannot tell voices apart, so people are "Someone"
unless they say their name ("my name is Ana"), and what the Mac plays is "This Mac". No pictures are kept.

- The list shows only apps with a call running. Not there? Unmute yourself in it for a moment, then **Look again**.
- **Your microphone is recorded also while you are muted in the meeting.** Mute Handsfree too for private remarks.
- **Its own participant:** paste the link and it opens in a separate Chrome window. Join there yourself as a guest
  called "Handsfree Notetaker". The organizer may have to let it in, and an admin can block it. A Slack huddle needs
  an account for it in the workspace.
- Needs macOS 14.2. The first time, macOS asks to allow recording sound.
- For the command line: `meeting_model` in config.toml, `""` for the Planner's model.

## Approve, mute and Live, by key or by voice

| | Shortcut | Say |
|---|---|---|
| Ask about a part of the screen | `Control-Command-P`, then drag over it | |
| Start a new topic in Live | `Control-Command-R` | "New topic" |
| Approve what it is asking | `Return`, only while it asks | "Yes", with `live_voice_confirm = true` |
| Live on or off | `Control-Command-L` | On: hold the talk keys, "turn on live mode". Off: "turn off live mode" |
| Mute or unmute Live | `Control-Command-M` | "Handsfree, mute", "stop listening". Then "Handsfree, unmute" |

"Handsfree, unmute" is heard only when a speech model on this Mac does the listening. Otherwise muting closes the microphone, so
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
