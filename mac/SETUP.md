# Handsfree on a Mac with your own models

Voice control of a Mac where the models run on machines you control. Cloud
providers work too: for those you only need a key in Settings > Providers, and
can skip this page.

| Piece | Job |
|---|---|
| Handsfree app (this folder) | Captures voice and screen, runs the safety checks, sends clicks and keys |
| A speech model | Turns speech into text. Parakeet, Canary and Whisper run on the Mac itself |
| A Live model | Reads the request and the screen, and decides what to do. It must take pictures and call tools |
| A click model (optional) | Finds where to click when an app does not name its controls |
| A planner (optional) | A larger model for jobs of many steps |

This is a modified build of the open-source
[Freefall](https://github.com/walidboulanouar/freefall) (MIT). The app gets
Accessibility and Screen Recording access: it can click and type anywhere on
the Mac. Keep its confirmation prompts switched on.

Every address, port and name below is an example. Use your own.

## 1. Build the app

Needs macOS 14 or later, the Command Line Tools (`xcode-select --install`) and
`uv` (`brew install uv`).

```bash
make app && make open
```

In System Settings > Privacy & Security, allow **Screen & System Audio
Recording** and **Accessibility** for Handsfree Harness, then quit and reopen
it. The Microphone prompt appears the first time you talk.

The build creates a self-signed certificate in its own keychain so macOS keeps
these permissions across rebuilds (`make forget-signing` removes it).

## 2. Serve a model

Any server with an OpenAI-compatible `/v1/chat/completions` that takes images
and calls tools will do, such as vLLM, llama.cpp, Ollama or LM Studio. With
vLLM, start it with `--enable-auto-tool-choice` and the tool-call parser its
model card names: without these the model describes the screen and never acts.

Such a server usually has no authentication, so let it listen on its own
machine's loopback address only (`--host 127.0.0.1`), and reach it from the Mac
through an SSH tunnel:

```bash
ssh -N -T -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:8100:127.0.0.1:8000 USER@GPUHOST
```

Check it from this folder:

```bash
curl -fsS http://127.0.0.1:8100/v1/models
python3 scripts/probe_server.py --url http://127.0.0.1:8100/v1 --model MODEL-NAME
```

The probe says whether the server can hear, whether it calls tools reliably,
and which config lines fit it.

## 3. Pick the models

In Settings > Providers, add the address (`http://127.0.0.1:8100/v1`). Under
Settings > Models, choose it for **Live** and **Planner**.

Or, before the first launch, write `~/.config/handsfree-harness/config.toml`:

```toml
decider = "local"                   # the safety check stays on the Mac
stt = "parakeet:v3"                 # speech to text on the Mac
stt_language = "en"
live_provider = "local-omni:auto"   # "auto": whichever model that server serves
live_planner = "auto"               # optional: a second server for long jobs
local_omni_hears = "stt"            # for a model that does not take audio
grounder = "minicpm:MODEL-NAME"     # optional: a click model

[base_urls]
local-omni = "http://127.0.0.1:8100/v1"
local-planner = "http://127.0.0.1:8103/v1"
minicpm = "http://127.0.0.1:8081/v1"
```

Install the speech model with `.venv/bin/handsfree speech-model install
parakeet:v3`. The app reads the file's model choices on its first launch only.
After that, change models in the app.

The engine refuses plain `http://` to another machine, because it would send
your screen unencrypted.

### A Whisper server of your own

```toml
stt = "whisper-local:whisper-large-v3-turbo"   # the name your server answers to
names = ["A Name", "An App"]                   # sent to it as a spelling hint

[base_urls]
whisper-local = "http://127.0.0.1:8101/v1"
```

Without a tunnel, the server must answer over `https://`, and you must allow
it: Settings > Models > Listening > Whisper server, enter its address (or pick
a provider you added), then turn on "Send my voice to ...". In the config file,
`stt_remote` names the one server that may get your voice, with its port. If
the address changes, nothing is sent until you allow the new one.

```toml
stt_remote = "gpu.example.net:8444"

[base_urls]
whisper-local = "https://gpu.example.net:8444/v1"
```

### Which model takes a request

- A command Handsfree knows ("close this tab") runs with no model at all.
- Everything else goes to the Live model.
- A request that is plainly many steps goes to the planner from the start. So
  does anything you begin with "as a task, ...".
- A request the Live model gets stuck on, or has spent 8 steps on, is handed to
  the planner once. Without a planner it goes on by itself.
- "Just do it now" keeps a request on the Live model.

A job is not cut off after a number of steps. It ends by itself only when it
goes nowhere: 10 steps in a row that failed or changed nothing on the screen,
the same typing again right after it, or 60 steps that only did what was done
before. Esc twice stops it at any time. For a limit of your own:
`live_planner_steps` (jobs on the planner), and `max_turns` and `max_seconds`
(requests you type or hold to talk for).

## 4. Optional settings

All in `~/.config/handsfree-harness/config.toml`:

```toml
names = ["A Name", "Another Name"]   # names speech recognition gets wrong, as you spell them
local_omni_hears = "both"            # also send the request's audio to the Live model
live_wake_word = "handsfree"         # act only on what begins with this word
live_voice_confirm = true            # say "yes" or "no" to a confirmation
live_spoken_close = true             # "close this tab" said by you needs no confirmation
live_quick = false                   # send every request to the model, also the ones it is not needed for
live_memory_min = 30                 # minutes a Live conversation is kept in memory after Live is off
live_learn = false                   # turn off the notebook, menus and examples log
live_collect = true                  # save labelled screens for training a click model (off by default)
```

## Using it

Click Handsfree's menu bar icon, pick a mode on Home, and switch Live on. It listens
continuously and acts when you stop speaking.

| Mode | What it does | When to use it |
|---|---|---|
| Dry-run | Shows what it would do and does nothing | First try, to see what it understood |
| Background | Sends input to the app without moving your cursor | Some apps ignore input sent this way |
| Drive | Uses your real mouse and keyboard | Most reliable; turn on "Allow Drive mode" under Settings > Safety first |

**Confirmations.** Before an action that could send, delete, close or quit,
Handsfree shows it with a short countdown. **Tab** approves, **Esc**
cancels; with `live_voice_confirm = true`, so does saying "yes" or "no". If
nobody answers, the action is cancelled. Keep this check on: it is what
stops a stray keystroke from pressing Send.

**Stopping.** Say "stop", or press Esc twice. Moving the mouse or typing
also interrupts it.

## Recording your screen with the captions in it

Handsfree hides its captions and pills from screen capture, so the model never
sees its own words in a screenshot. That hides them from recordings too. To
have them in a recording or a screen share, turn on Settings > Privacy >
"Show Handsfree in screen recordings" (or `defaults write ai.handsfree.harness
showInRecordings -bool true` and restart Handsfree). The model still does not
see them: Handsfree's own screenshots leave its windows out.

## Letting Handsfree check what it copied

Off by default. With `live_clipboard = true` in `~/.config/handsfree-harness/config.toml`,
Live reads the start of the clipboard's text after it copies something (a
click on a "Copy" button, cmd+c, cmd+x) and shows it to the model before
anything is pasted, so a wrong copy is caught. The clipboard can hold private
things: this sends its text (up to 400 characters, and never a single word
that looks like a password or a key) to your Live model and planner. It is
read only after a copy Handsfree itself made.

## Things to say

Handsfree carries short how-to guides for some jobs and apps
(`src/handsfree/live/guides.py`). A guide is given to the model only when
that app is in front or you name it, so it costs nothing the rest of the
time. Add your own there in the same shape: a name, the apps it belongs to,
the words that call for it, and a few lines of steps.

**Recording the screen**

| Say | What happens |
|---|---|
| "Record my screen" / "Start a screen recording" | Opens the macOS recording bar (Cmd+Shift+5), picks the whole screen and presses Record |
| "Record just this part of the screen" | The same, with "Record Selected Portion" |
| "Stop recording" | Control+Cmd+Esc. This is not Handsfree's own "stop" |
| "Where is the recording?" / "Show me the recording" | It is saved by itself when it stops, on the Desktop unless you chose another place; Handsfree opens that folder |
| "Save recordings to Documents from now on" | Changes "Save to" under Options in the recording bar |

**Messages (iMessage)** and **Telegram**

| Say | What happens |
|---|---|
| "Open Messages" / "Open Telegram" | Opens the app |
| "What did Sam say?" / "Read my latest message from Sam" | Opens that conversation and reads the newest messages |
| "Search Telegram for the invoice" / "Find my chat with Sam" | Uses the app's search field |
| "Send an iMessage to Sam saying I am on my way" | Finds or starts the conversation, types the text, and asks before it sends |
| "Reply: sounds good" | Types into the open conversation, and asks before it sends |
| "What is Sam's phone number?" | Messages: the Contacts app's card. Telegram: the profile panel of the chat |
| "Send the file report.pdf from Downloads to Sam" | Copies the file in Finder and pastes it into the conversation, or uses Telegram's attach button |
| "React with a thumbs up", "pin this chat", "mute this conversation", "forward this to Priya" | The right-click menu of the message or the chat |

Sending always goes through the confirmation (Tab, or "yes" with
`live_voice_confirm`). Deleting a conversation or a message is asked about
first. These steps were written from how the apps normally behave and have
not been tried on every version: when a button is called something else,
say its name as you see it.

## Troubleshooting

The log is at `~/Library/Logs/HandsfreeHarness/brain.log`. For a detailed
trace, add `live_debug = true` as the first line of the config and restart the
app. The log then also records what was heard and typed, so remove the line
afterwards.

| What you see | Cause | Fix |
|---|---|---|
| Live will not switch on | The model server or its tunnel is not running. The log says `Connect call failed` | Start it again |
| It describes the screen but never acts | The Planner is set to Demo, or the server has no tool calling | Settings > Models > Planner; check the server's tool-call flags |
| Log says `could not find '...' on screen` | The click model is not running, or none is picked | Settings > Models > Click finder |
| Clicks report ok but nothing happens | Background mode, in an app that ignores that kind of input | Switch to Drive |
| It acts on a video's voice | The microphone hears the Mac's speakers | Use headphones, or set `live_wake_word` |
| The microphone stops picking you up | Echo cancellation does not suit your input device | Settings > Voice > Cancel echo: off |
| A permission is said to be missing although its switch is on | The switch belongs to another copy of Handsfree | Run the reset below, then grant again |

```bash
osascript -e 'quit app "Handsfree"'
tccutil reset ScreenCapture ai.handsfree.harness
tccutil reset Accessibility ai.handsfree.harness
make open
```

## Optional: a Live model that listens, watches and talks at once

MiniCPM-o 5.5 as Live, with a second model as planner: see [LIVE-DUPLEX.md](LIVE-DUPLEX.md).
