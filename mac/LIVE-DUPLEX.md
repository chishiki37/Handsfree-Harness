# Live in full duplex: MiniCPM-o 5.5 with Muse Glimmer 1.5

MiniCPM-o listens, watches and talks at the same time. Muse Glimmer does the jobs that need thinking.

| Job | Model | Why |
|---|---|---|
| Live | MiniCPM-o 5.5 | Hears you and sees the screen once a second, answers, does short things |
| Long jobs, Planner | Muse Glimmer 1.5 | Works through longer jobs while you keep talking |
| Click finder | Muse Glimmer 1.5 to begin with | Used only when an app does not name its buttons (see below) |
| Listening | Your own speech-to-text | "Stop", the log, exact names for the planner, and the fallback |

**Run them on two Sparks.** MiniCPM-o has one second for each second. Anything else on its GPU makes it late.

## What it needs

MiniCPM-o must be served with a **real-time endpoint**. A plain `vllm serve` only answers chat; Live then says "no
real-time endpoint". Two servers have one, and Handsfree finds out which it is:

### vLLM-Omni (the short way when the model already runs in vLLM)

It is an addition to vLLM and loads the same checkpoint. No vLLM version fits it as it comes: MiniCPM-o 5.5 was added
to vLLM on 28 December 2026, after vLLM had moved modules that vLLM-Omni imports. The script below installs vLLM 0.36.0
and adds only the MiniCPM-o 5.5 change to it. Work in a **copy** of the environment that serves the model now:

```bash
git clone https://github.com/vllm-project/vllm-omni.git && cd vllm-omni && git checkout 62d7e9d
cp -a /path/to/env /path/to/omni-env
VLLM_OMNI_TARGET_DEVICE=cuda uv pip install --python /path/to/omni-env/bin/python -e .
bash /path/to/serving/prepare_minicpm_env.sh /path/to/omni-env      # ends with "ready"
```

`serving/` is in this folder: copy all of it to that Spark.

Then stop the plain vLLM server, and start this one:

```bash
bash /path/to/serving/start_minicpm.sh /path/to/omni-env /path/to/your/MiniCPM-o-5_5-NVFP4
```

It serves on `127.0.0.1:8099` of that Spark. With the driver that DGX OS ships (580), vLLM's packages stop with "the
provided PTX was compiled with an unsupported toolchain". The script then unpacks NVIDIA's `cuda-compat-13-2` beside
itself, for this server only; the driver stays as it is. It tries the steps that need it before it loads the model.

`serving/minicpm_o5_5_one_spark_fast.yaml` is the same with recorded GPU work, which should be quicker but is not tested
on a Spark. To use it, add `--deploy-config /path/to/serving/minicpm_o5_5_one_spark_fast.yaml` to the end of that line.

- It hears, sees, calls tools and **writes**; the Mac reads the replies out in the voice you picked (**Read aloud**).
  Turn on **Cancel echo**, or Handsfree does not listen while it speaks. The model's own voice needs two more models on
  the same GPU, so start without it.
- The model must keep its 16x picture setting (`downsample_mode`), which is the default of the checkpoint.
- It takes no text during a session. Handsfree renews its session about every eight minutes, before it is full.
- It answers no chat requests, so it cannot be the Click finder at the same time.

### SGLang-Omni

Sees more detail and speaks with its own voice, but needs all stages on one GPU. Start from its
`minicpm_o5_5_duplex_fc.yaml` (it must say `duplex_protocol: fc`, or the tools are refused), put every stage on
`gpu: 0` and lower the memory fractions so that they add up to less than 1. Set `max_sessions: 2`, so a dropped
connection can come back at once, and raise `basic_window_high_tokens` and `basic_window_low_tokens` (for example 24000
and 18000): Handsfree's instructions alone take about 4,000 tokens.

Neither project has published a one-Spark setup for this model, so expect to adjust the memory settings.

## 1. Test before you use it

Handsfree refuses plain `http://` to another computer, even on a tailnet, because it cannot tell that the line is
encrypted. So open a tunnel for each server, over the tailnet, and leave it running. `HOST:PORT` is where
the server listens, as seen from its own Spark:

```bash
ssh -N -T -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes -L 127.0.0.1:18100:127.0.0.1:8099 USER@MINICPM-SPARK
ssh -N -T -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes -L 127.0.0.1:18102:HOST:PORT USER@MUSE-SPARK
```

Then, in this folder:

```bash
.venv/bin/python scripts/probe_duplex.py --live http://127.0.0.1:18100/v1 --model openbmb/MiniCPM-o-5_5 --minutes 2
```

It uses a made-up screen and the Mac's own voice, and runs nothing. When it passes, run it again with `--minutes 20`.

`help` beside a request means that MiniCPM-o only talked about it and Handsfree stepped in (`--alone` turns that off).
To see what the model writes each second, start the server with `MINICPM_LOG_UNITS=1` in front of `bash`.

To see how well each model finds a button and calls tools over plain chat:

```bash
python3 scripts/probe_server.py --url http://127.0.0.1:18102/v1 --model MUSE-MODEL-NAME --effort low
```

Muse always thinks before it answers. Look at the time in part 3: the click finder waits 15 seconds at most, and
anything over 2 or 3 feels slow. Handsfree asks Muse for "low" thinking unless you set another level.

## 2. Set it up in the app

1. **Settings > Providers**, add two:
   - *MiniCPM Live*: `http://127.0.0.1:18100/v1`, with **Speaks OpenAI's Realtime protocol** on.
   - *Muse*: `http://127.0.0.1:18102/v1`.
2. **Settings > Models**:
   - **Listening**: Parakeet, or your Whisper server.
   - **Live**: *MiniCPM Live*, with the model name your server uses. It must contain "MiniCPM-o" (or set
     `live_duplex = "on"` below).
   - **Long jobs**, **Planner** and **Click finder**: *Muse*. Pick Muse for Long jobs itself; "Same as Planner" does
     nothing with this kind of Live.

## 3. The fallback

In `~/.config/handsfree-harness/config.toml`:

```toml
live_fallback = "local-omni:auto"      # when MiniCPM's server is off or goes away

[base_urls]
local-omni = "http://127.0.0.1:18102/v1"   # Muse: it reads what Listening wrote down
```

Live then goes on turn by turn with Muse and your speech-to-text, and tells you. Turning Live off and on tries
MiniCPM again. Expect it to be slower than MiniCPM: Muse thinks before each step.

Other settings, with their defaults:

```toml
live_duplex = "auto"          # "on" for a model whose name does not say MiniCPM-o; "off"
live_duplex_server = "auto"   # "sglang" or "vllm"
live_duplex_detail = 4        # 1 to 9, SGLang-Omni only: higher reads smaller text and is slower
```

## Can MiniCPM find the clicks too?

Only if its server answers ordinary chat requests while Live is running, and each lookup takes time from the
second it is working on. Most clicks need no model: the app names its own buttons, and a click finder on the same
address as Live is asked only when the app does not. To compare, add that address as a second provider with the
Realtime switch off, run `probe_server.py` against it (without `--effort`), and pick it as Click finder if it does
better than Muse.

Live never clicks where MiniCPM points in its own picture. A target is always looked up again on a fresh screen.

## Questions about the screen

"What does this mean?", "Read what's here", "Translate that": the planner's model answers these from the full screenshot and
an enlarged part around the cursor (`live/reading.py`), 2 to 5 seconds later. MiniCPM's own answer is not passed on: it gets
about 65 tokens for the whole picture, cannot read small text, and guesses. This needs a planner on a server of yours that
takes images. `read_out` in the closing line of brain.log counts them.

"Flash the meaning of each word on the screen", "Put the takeaways on screen": the same model writes a card, and Handsfree
draws it. It stays until you close it. (`circle`, `arrow` and other marks at a place are still MiniCPM's.)

"Where is ... written on this page?", "Circle the words ...", "Point to ...": the same model finds the words on the whole
screen and reads out the line they are in; Handsfree finds them in the picture of that line and draws a box around exactly them (`live/pointing.py`). Words that
are not there are not pointed at. A word of another language may be written wrongly by speech-to-text: it is compared by its
sound. "Where's X?" alone is looked for on the page first too. MiniCPM's own `find` uses the same eyes, so it cannot circle a
guess. A button of exactly that name is found without a model. `scripts/probe_planner.py` measures how exact the boxes are.

## A job the planner has

- Handsfree reads out what came of it, in the planner's words, or why it did not finish. vLLM-Omni takes no text during
  a session, so MiniCPM learns of it from a new session, begun at the first quiet second.
- Until then MiniCPM cannot know the result. If it says that the job is done, that is not passed on (vLLM-Omni without
  speech stages; `false_ends` in the closing line of brain.log counts them).
- A planner that only announces the job is told to begin, up to twice. A question it still has goes to you: answer it by
  asking for the job again with the answer in it.
- The app is the one you name. MiniCPM can write down another one ("ChatGPT" for "Grok Bot"), so the app in a job, and
  in `open`, is checked against your own speech-to-text (`live/said_app.py`), and Handsfree says "Using Grok Bot, not
  ChatGPT." Naming another app while the planner works stops that job and starts it again in the new app.
- If the planner has done nothing on the screen for 45 seconds, you are told. One that only writes sentences is stopped
  after 8 turns. (Glimmer sticks its command to the end of a sentence: that is read as a command.)
- Muse Glimmer gets a tool, `run`, for its command lines. Its server passes on what it does only when a tool was offered;
  without one, only its remark arrived ("Starting the analysis ...") and nothing ran. The server needs
  `--enable-auto-tool-choice` and a tool-call parser. Check it without touching the screen:
  `.venv/bin/python scripts/probe_planner.py`
- A job in more than one app is split into parts first (`server/parts.py`). A part that is done is never begun again, the
  next one is told what it found out. A part goes on for as long as it gets somewhere: it ends after 40 steps in a row
  with nothing new (no new click, text or note), or after 400 in all. You then hear how far it came, and "carry on" goes
  on with the part it was in.
- The planner remembers its notes, not earlier screens. It has to make a note of what it read before it leaves an app,
  and an app it has just come from is not opened again when nothing was done in between. A page that is still being
  written can be scrolled. A text of more than 2000 characters is typed in pieces. A new Google Doc is opened by its
  address, `docs.new`.
- A question that was answered is not sent a second time in the same job.
- The planner sends one message at a time. What it writes after opening an app or sending something waits until it has
  seen the result, and after a message Handsfree waits for the answer to stop growing (30 seconds, then the
  planner looks and may wait on; `brain/still.py` ignores a caret or a moving dot). You hear every minute that it waits.
- Using the mouse or keyboard does not end a job. While the planner thinks or waits, it changes nothing. A click or a
  text that is on its way at that moment is broken off; Handsfree waits until your hands are still for half a second,
  looks at the screen again and goes on by itself. There is one pointer and one keyboard, so it never acts while you do.
  The label can say "Listening" in between; the job is still there. To end a job, press Esc twice, press Stop, or say
  stop. "Carry on" (within 15 minutes) starts a job that ended early from where it was.
- What you say while the planner works, and MiniCPM hands over, is added to the job.
- brain.log says when each job started and how it ended. With `live_debug = true` it has each step too, with typed text
  left out.

- "Flash it on the screen" after an answer puts that answer on a card at once. Any other request for a card goes to Muse,
  which is told what was answered just before. When MiniCPM only says "On screen: ...", Handsfree shows it.
- Captions are what Handsfree says. Your own words, as speech-to-text wrote them down, are not shown: MiniCPM hears you
  itself, and they are only a help for Handsfree. `live_captions_you = true` in the config shows them again.
- All of this is for full-duplex Live. Push to talk, typed requests, a turn-based Live and other planners work as before.
  What is particular to Muse Glimmer (its grid, its `run` tool, low effort) applies wherever you pick that model.

## What it promises, and what it does not

- **No second is skipped.** Each has sound and a picture, is numbered, waits its turn, and is confirmed by the server.
  After a dropped connection the unconfirmed ones are sent again. If the server does not come back at all, what was
  waiting is lost, and brain.log says how much.
- **Slow means late.** More than two seconds behind, nothing is clicked or typed until it has caught up.
- **One look a second.** Something shown for half a second can be missed.
- **Said, but not done.** At the start of a session MiniCPM-o at times says "Opening Safari now." and calls nothing. When
  no call follows, Handsfree carries out what you asked, from your own speech-to-text: plain requests itself, the rest
  through the planner. The same safety check and confirmations apply. brain.log says each time it had to.
- **While you are talking**, it may open, scroll or wait. Clicks and typing wait for the end of the sentence.
- **While Muse works on a job**, MiniCPM can talk with you but not act: one of them acts at a time.
- **Muted**, it gets silence with the picture. **While the screen may not be shown**, a black picture with the sound.
- The safety check, the confirmations and `Esc` work as with every other Live model.

`brain.log` ends each Live session with a line of numbers: seconds sent and confirmed, how long they took, and how
far behind it got.
