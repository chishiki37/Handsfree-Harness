# Handsfree for Windows

The Windows client: the shared Rust core (`../core`) plus real Windows
backends. It talks to the brain over the loopback WebSocket like the macOS app
does. Two programs: `handsfree-app`, with a bar and a Home window, and
`handsfree-windows` for a terminal.

## The app

Open **Handsfree** from the Start menu. A small bar shows at the top of the
screen, and Home opens. Put in a key and pick a model under Settings > Models,
then click the bar and type. Keys are kept in Windows Credential Manager.

| In the bar | |
|---|---|
| Click the words | Type a command. `Enter` sends it, `Esc` puts the field away |
| Microphone | Talk, then click again to send. While Live is on it mutes and unmutes |
| Square | Stop. It shows while there is something to stop |
| House | Open Home |
| Point at it | A cross to close it. Home and the icon by the clock bring it back |

Drag the bar where you want it. What it hears and says shows under it for a few seconds.

| Shortcut | |
|---|---|
| Hold `Ctrl+Alt+Space` | Talk, let go to send |
| `Ctrl+Alt+H` | Open or close Home |
| `Ctrl+Alt+L` | Live on or off |
| `Ctrl+Alt+M` | Mute or unmute |
| `Ctrl+Alt+N` | New topic |
| `Ctrl+Alt+R` | Read replies aloud, on or off |
| `Ctrl+Alt+P` | Ask about a part of the screen: drag over it. Press again to let it go |
| `Esc` twice | Stop everything |

Change them under Settings > Shortcuts. It says there when another app has the same keys.

Home has quick actions, what was asked before, meeting notes and settings.
Closing it leaves the bar and the icon by the clock, whose menu has Quit.

- **Where it is.** `core/src/app.rs` is all it does, on a thread of its own, with
  the OS behind one trait (`Platform`) and tests on any OS (`core/tests/app_e2e.rs`,
  against the real brain). `windows/src/app/` is only what is seen: the bar,
  captions, tooltips and drawings are painted with GDI+ in see-through windows.
  Home is one page (`windows/ui/home.html`) in Microsoft Edge WebView2, which is
  part of Windows 11 and of Edge. Without it the app says so, and the bar works.
- **Its engine.** The app starts one of its own on the first free port, hands it
  the keys in its environment only, and stops it on Quit.
- **Its own windows** are left out of the pictures the model gets (Windows 10 2004
  and later) unless Settings > Privacy says otherwise. Drive never clicks or types in them.
- **Meeting notes** record the microphone and what the PC plays (WASAPI loopback).
- **Opening** (`core/src/open.rs`, `windows/src/win/apps.rs`): only what the Start menu
  lists (`shell:AppsFolder`), folders that exist, and web or mail links. The names go to
  the engine in `windows-apps.json`, so "Chrome" finds "Google Chrome".
- **A part of the screen** (`windows/src/app/part.rs`): `part.set` and a sharper picture
  (media kind 6) for one request, next to the usual pictures.
- **Learned** is the engine's own page, in a second WebView2 next to Home's menu, which
  can open only that address on 127.0.0.1 (`windows/src/app/learned.rs`).
- **Not there, unlike on the Mac:** installing speech-to-text on this PC, copying a part
  of the screen as a picture, and drawing on a screen other than the main one. It does
  not update itself.
- **Not tried yet:** a real Windows desktop, microphone, meeting sound or WebView2. The
  bar, captions, drawings, typing, Drive, opening and selecting a part ran in Wine; the pages
  in Chrome.

## In a terminal

```
handsfree-windows [--brain ws://127.0.0.1:8885/v1/session] [--text "..."]
                 [--mode dry-run|background|guide|drive] [--private APP] [--seconds N]
handsfree-windows --live [--mode ...] [--private APP]
handsfree-windows --voice | --mic-check [--reach near|normal|far]
handsfree-windows --fake ...      # fake backends, any OS: nothing captured or touched
```

Dry-run is the default. Full screen is the default capture scope; `--private
APP` (the executable name, e.g. `notepad`) binds the session to the topmost
running instance of that app (pid plus process creation time). Background
mode needs `--private APP`: it only acts on the bound app, and a full-screen
session binds none. The client prints what it shares before the first
frame, and Windows draws its yellow capture border around it while the run
lasts. `--private WindowsTerminal` is refused: its tabs can hold other
programs, so the agent could see or type into the wrong one. Start a shell in
a console window of its own (`conhost.exe powershell`) and name the shell.
A Store app is found by its own executable (`Notepad`, `CalculatorApp`), not by
ApplicationFrameHost, which draws every Store app's frame:
`--private ApplicationFrameHost` is refused for that reason. When no window
matches, the error lists the visible windows it considered (title, executable
file name, and why each did not count); titles can name your files, so edit
them before sharing that list.
Esc twice stops everything.

Command results and replies go to stdout. The exit status is 0 when the task
is done, when you stopped it with Esc twice, or when there was no `--text`
(a connection check); 1 when the brain stopped the task, `--seconds` ran out
first or the run failed (no brain, for one), with the reason on stderr; 2 for bad arguments, including a blank
`--text`.

If every build script fails on Windows with `LNK1104: cannot open file
...build_script_build-*.exe`, the checkout path is too long: files under
`clients\target` add about 130 characters, and the linker cannot open paths
over 260. Clone to a shorter path, or point Cargo at a short folder for the
session:

```powershell
$env:CARGO_TARGET_DIR = "C:\ft"
```

## Say it instead of typing

```
handsfree-windows --voice [--reach near|normal|far]   # one request, spoken
handsfree-windows --mic-check                          # how loud you are, for 15 s; connects to nothing
```

`speak` and `mic check` do the same at the Start menu prompt. The microphone (WASAPI, `windows/src/win/mic.rs`) opens for
one request and closes when the user stops talking, or after 10 s without a voice. `core/src/voice.rs` holds the speech
detector the engine uses (Silero 6.3, its weights built into the program), so a recording leaves this process only when
someone spoke. It needs a speech model (`HANDSFREE_STT`, for example `openai:gpt-4o-mini-transcribe`); without one the
microphone never opens. The consent step names who gets the voice. A Whisper server of your own is `whisper-local:<model>`
with its address in `HANDSFREE_WHISPER_LOCAL_BASE_URL`; on another machine that must be `https://`, and
`HANDSFREE_STT_REMOTE` must name it (`host:port`). In the app both are under Settings > Models. The recording goes the way of push to talk
(`input.audio.end`). The app has a talk key; the terminal client has none. It has not been tried with a real microphone.

## Live: keep talking

```
handsfree-windows --live                  # dry-run: shows what it would do
handsfree-windows --live --mode guide     # explains
handsfree-windows --live --mode drive     # does it; see Drive below
```

`live` does the same at the Start menu prompt. It listens and watches until you type `stop` or press `Esc` twice. `Enter`
mutes and unmutes, any other line is a typed request, and `new topic` makes it forget the conversation. Replies are text.

The model is `HANDSFREE_LIVE_PROVIDER`, or `gemini-live:gemini-live-1`, which needs `GEMINI_API_KEY`. The client names it in
the consent step and asks the brain for exactly that one; `live_provider` in the brain's config file is not read here.
`core/src/live.rs` is the loop. The sound passes the speech detector in this process first (`voice::Gate`): voices near
enough pass, everything else is sent as silence. Muted, the microphone is closed and no picture is sent at rest. Live
runs only with a brain on this computer.

## Show it a job once

Ask it to watch, do the job yourself, then press `Enter` in the Handsfree window:

```
handsfree-windows --text "watch me do this: send Sam the weekly report"
```

It works the same from the Start menu prompt. It lists the steps in plain words. Type `save it`, or first `leave out step 2`,
`step 3 should say Hello`, `the subject changes` or `call it weekly report`. `never mind` keeps nothing, and so does `Esc`
twice. In the default dry run it then only explains the steps.
To have it do them in one app: `handsfree-windows --mode background --private APP --text "..."`.

It notes the app and the name of each button or field, never where it was. What you typed is read from the field, not from
your keys. What is in a password field is never read, and password managers, terminals and text that looks like a password or
a card number are left out. So are right-clicks and drags. In an app that does not name its buttons, a step may say "no
name, so I may not find it again".

The steps come from UI Automation (`windows/src/win/watch.rs`) and the input hooks; `core/src/demonstration.rs` decides what
counts as a step and is tested on any OS. The recorder itself has not run on a real Windows desktop yet.

## What each part does

| Part | Windows API | Decisions (tested on any OS) |
|---|---|---|
| Process identity, window list | `OpenProcess` + `GetProcessTimes` (exited processes refused), `EnumWindows`, `IsWindowVisible`, `IsIconic`, `DWMWA_CLOAKED`, `DWMWA_EXTENDED_FRAME_BOUNDS` | `winlist.rs` |
| Capture, full screen | Windows.Graphics.Capture monitor item, D3D11 staging readback, WIC JPEG | `frame.rs` (crop, fit the longer edge to 1920) |
| Capture, Private mode | one capture item per top-level window of the target, composited on black; no window or a failed window capture means no frame; `Frame.owner` is the target | `frame.rs` (composite), `winlist.rs` (paint order) |
| Accessibility | `IUIAutomation`, `ElementFromHandleBuildCache` on the target's windows, one cache request (control view, subtree) | `uia.rs` (`to_ax`, rect mapping, re-locating an element) |
| Secure fields | `IsPassword` cached; the value is never in the cache request and is read afterwards for plain fields only, never for a password field or under one; a password field is never acted on by element | `uia.rs` (`reads_value`, `plan_act`) |
| Act, background | `InvokePattern`, `TogglePattern`, `SelectionItemPattern`, `ExpandCollapsePattern`, `ValuePattern.SetValue`, `SetFocus`; raw lines as messages posted to the target's own windows (`WindowFromPoint` checked against the target; keys go to the target thread's focus window, or, when Windows reports none because the app is in the background, its caret window, active window, then topmost window). The pointer never moves. Shortcuts with modifiers need drive mode. | `uia.rs` (`plan_act`), `background.rs`, `winlist.rs` (`first_window`) |
| Act, drive | `SendInput`, every record tagged `EVENT_TAG` in `dwExtraInfo`; typed text goes one character per call with a 15 ms pause at every length (one burst lost and repeated characters in Windows 11 Notepad, and squeezing long lines down to 6 ms still corrupted 2,000-character runs, public #939); the brain refuses a Drive `type` line over 1,000 characters (about 15 s) and tells the model to split it; before each character after the first, a user key or button press, a scroll, lost hooks, a held modifier or another window in front stops the line and lets go of held keys; refused while the user holds left or right Shift, Ctrl, Alt or Win (keys the agent holds itself are left out); in Private mode every point and press must be on the target's window and keys go out only while it is in front; punctuation through `VkKeyScanExW` on the foreground layout | `keys.rs` (`drive`, `pace_typing`, `modifier_guard`, `require_on_target`) |
| Held keys and buttons | what the agent holds (`hold control`, `hold mouse`) is tracked and let go of on Esc twice, takeover, `release all`, a `SendInput` that Windows cuts short (including a character left half typed) and exit; `computer.input.nack` lists what was released | core `plan::Held`, `Input::release_all`; `keys.rs` |
| Esc twice, takeover | `WH_KEYBOARD_LL` and `WH_MOUSE_LL` on their own thread, never swallowing input; the session polls them between brain messages and before every command; if the hook loop fails (`GetMessageW` returns -1) the session stops as if Esc was pressed twice | `hooks.rs`, core `safety.rs`, `session.rs` (`poll_user`) |

Esc twice stops the session in every mode. Takeover (user input interrupting
the agent) applies while commands run or the agent holds a key or button,
and not in background or guide mode, as in the macOS app: the rest of the
batch never runs and held keys are let go.

Esc twice may not reach Handsfree while a window running as administrator
has focus: Windows does not pass input meant for an elevated window to a
non-elevated process's hooks. Click a normal window first, or close the
terminal running `handsfree-windows`. The client says so before the first frame.

Drive mode (`--mode drive`, or `drive on` at the Start menu prompt) moves the
real mouse and types. It asks before every run, and only the typed word `yes`
allows it: not Enter, not `--yes`. It runs only with the brain this launch
started (the owner proof), and only when the hooks saw the user type that
answer, so Esc twice and taking over work. A step the safety check stops shows
a box with Cancel as its default (`win/ask.rs`); no answer in time is a no.
The client does not report which field has the focus yet, so the check stops
every typed line. It
never types into the window it was started in, and it opens only apps from
the Start menu, folders and links.
It is tested with fakes on any OS and in Wine, not yet on a real desktop.

The session sends `platform: "windows"` in `session.create`, so the brain plans
ctrl shortcuts (`cmd` is the Windows key there), the safety gate confirms
Shift+Delete and checks other combos for risk, and typed text goes through
the Windows shell deny rules.

Coordinates: the client is per-monitor DPI aware (v2), so global points are
physical pixels and every display reports scale 1. Full-screen capture uses
the primary monitor (display 1). At startup, `--private APP` picks the monitor
showing the largest part of the app's topmost visible window. It stays on
that monitor for the session. If you move the app to another monitor, start
a new session there.

## Tests

```
cargo test --locked --manifest-path clients/Cargo.toml
```

With `HANDSFREE_PYTHON` set to a Python that has the engine, `tests/brain_platform.rs` also checks that the real brain
plans ctrl for this client.

`tests/e2e_windows.rs` runs on a real Windows desktop only (set
`HANDSFREE_WINDOWS_E2E=1`): it starts the brain
with a scripted fake model and the fixture app (`src/bin/fixture.rs`: a Name
field, a Password field holding a known secret, a button), binds to the
fixture in Private mode, types into the field and presses the button through
UI Automation, and checks that the fixture saw the press, the secret never
appeared in any tree, every read and frame was the fixture's, a full-screen
frame is a JPEG of the primary display, and the hooks turn the user's Esc
twice into a stop while ignoring the agent's own tagged Esc.

Try the release on your own setup and report differences, especially for
particular apps, Windows versions and display configurations.

## Packaging

`packaging/build-msi.ps1` builds `Handsfree-<version>-x64.msi` (WiX 5, pinned):
the release client in `bin\` (added to PATH), the python.org Windows
embeddable Python in `brain\python\` (version and SHA-256 pinned in the
script), the brain and its dependencies next to it, `handsfree-brain.cmd`
to start it on loopback, `handsfree-app.exe`, the Start menu entry "Handsfree",
and `handsfree.cmd`, the entry "Handsfree (terminal)". Only
`bin\` goes on PATH, so `bin\handsfree-brain.cmd` runs the brain launcher one
folder up: `handsfree-brain.cmd` (arguments pass through, e.g. `--port 8799`)
and `handsfree-windows` both work by name in a new terminal (public #1105).

- **Started by hand.** `handsfree-windows` run from a terminal, without
  `--fake`, starts the bundled brain itself when nothing listens at `--brain`
  (public #1213: it used to stop at "connection refused"). It finds the brain
  one folder above its own `bin\` (`brain\python\python.exe`), runs it the
  way `handsfree-brain.cmd` does on the `--brain` port, waits up to a minute
  for it to listen, prints its notes (a missing model key, for one), and
  stops it when the run ends; the brain also exits when the client's pipe to
  it closes. If the brain exits before it listens, never listens, or dies
  during the run, the error ends with the brain's own output, one `brain:`
  line each. `--fake` never starts one (it is the Start menu entry's check),
  and a client outside an install adds how to start a brain to "cannot reach
  the brain".

- **The brain proves it is ours.** A brain the client or the Start menu entry
  starts gets a fresh 32-byte owner token in `HANDSFREE_OWNER_TOKEN` (the
  entry makes it with the bundled Python). Every client run sends a fresh
  nonce and HMAC-SHA256(token, "handsfree owner app\n" + nonce) in
  `session.create` and needs HMAC-SHA256(token, "handsfree owner brain\n" +
  nonce) back in `session.created`: the Mac app's handshake. Until then the
  client acts on nothing the brain sends (no command, element table or
  confirmation reply), and without it the run stops with "brain not
  verified" before any frame. The token never crosses the socket. If another
  program (not a Handsfree brain) holds the asked port, the client starts its
  brain on the next free one, up to 10 ports on. A brain started by hand
  (`handsfree-brain.cmd`, no token) is used as it is, and the run prints
  "brain not verified: this launch did not start the brain".

- **A second launch.** A brain started with a token serves only the
  Handsfree that started it. A second Start menu launch, or
  `handsfree-windows` in a terminal, while that brain runs is refused by
  it: the client says "another Handsfree is running ... Close that Handsfree
  first (on Windows, the "Handsfree brain" window on the taskbar)" and exits
  3, and the Start menu entry prints "Handsfree is already running" at once
  instead of waiting a minute for a second brain that cannot get the port.
  If the first launch's brain window was closed, `handsfree-windows` starts
  its own brain with a fresh token.

- **Keys and hosted services.** The brain the client or the Start menu entry
  starts keeps the keys set in the shell (that is where the planner's key
  lives on Windows), but runs with `serve --only-named-hosted`: the safety
  check and speech-to-text use a hosted model only when you named one
  (`decider` / `stt` in the brain's config file, `HANDSFREE_DECIDER` /
  `HANDSFREE_STT`, or `--decider` / `--stt` to `handsfree-brain.cmd`).
  Otherwise the safety check is the offline `local` checker and push to talk
  is off, even with `OPENAI_API_KEY` set, and the brain prints a `note:`
  saying so (public #1250). Every run then prints which hosted services the
  brain sends the screen, text or audio to, from its `session.created`, for
  example `hosted services the brain sends screen, text or audio to:
  Anthropic (planner)`. A self-hosted server is named when its
  `HANDSFREE_<VENDOR>_BASE_URL` in this shell is not loopback; an
  OpenAI-compatible server without one is named as "set in the brain's
  config". `handsfree-brain.cmd` run by hand does not add the flag.

- **What a user sees.** The installer shows the license, its progress and a
  last page that says where Handsfree was installed and that it is in the
  Start menu (WiX's UI extension, pinned to the WiX version). The Start menu
  entry "Handsfree" (all users) opens the app. "Handsfree (terminal)" runs
  `handsfree.cmd`. It first says that the
  Windows preview plans each task and shows what it would do, and does not
  click or type yet. It starts the brain in its own minimized window through
  `handsfree-brain.cmd`, unless a brain already answers. It waits up to a
  minute for the connection check to pass (`handsfree-windows --fake` with no
  task: fake backends, so the check installs no input hooks and captures no
  screen), then asks for tasks and runs each one with `handsfree-windows` in
  dry-run. `cmd.exe` runs both launchers;
  the build writes them with CRLF line ends. Apps and features lists Handsfree
  with links to the project and its issues, and removes it.
- **Package check.** Run `scripts/ci/check_msi.py tables` on a built MSI before installing it. It reads
  the MSI's own database and fails unless it ships `handsfree.cmd`, both
  `handsfree-brain.cmd` copies, the client, the brain's `python.exe` and
  `LICENSE.txt`, the app and its Start menu entry, the PATH entry,
  the setup pages and the upgrade code. The v0.2.0 MSI had no launchers, no
  Start menu entry and no setup pages (public #1440, #1462). The same script
  runs locally with msitools: `python3 scripts/ci/check_msi.py tables <msi>`.
- **No Visual C++ runtime needed.** The client links the C runtime in
  (`+crt-static`): a clean Windows has no Visual C++ runtime, and the
  v0.2.0 client needed `VCRUNTIME140.dll`. A PC that builds it usually has that runtime,
  so the build checks the client's imports (`check_msi.py imports`) instead.
- **Install check.** `packaging/check-msi.ps1` tries a built installer on a Windows PC. It installs the
  MSI silently and checks the Apps and features entry (name, version,
  publisher, uninstall command), the Start menu entry and its target, the
  installed files, that the installed brain imports, and, with the PATH a
  new terminal gets, that `handsfree-brain.cmd` and `handsfree-windows` are
  found by name and the brain starts by name. Then it uninstalls
  and checks that the entry, the Start menu entry and the folder are gone.

- **Signed Python.** Windows Smart App Control, which runs only signed or
  reputable code, blocked the unsigned `_asyncio.pyd` and `_overlapped.pyd` of
  the earlier standalone CPython, so the brain could not start (public #810).
  python.org's embeddable Python is signed, and the build fails unless every
  `.exe`, `.dll` and `.pyd` in it has a valid signature from an exact,
  expected signer, matched by certificate thumbprint and common name: the
  Python Software Foundation for everything except `vcruntime140.dll` and
  `vcruntime140_1.dll`, which are Microsoft's: their own signature ("Microsoft
  Windows Software Compatibility Publisher"), or the Windows system catalog's
  ("Microsoft Windows"), which Windows can report instead because it ships the
  same DLLs. The SHA-256 pin on the archive fixes the files themselves. A
  failed check lists every file that did not match.
- **Hash-locked dependencies,** as the macOS DMG does: every dependency is an
  exact pin in `pyproject.toml` (with `pywin32`, mcp's Windows-only
  dependency, under a `sys_platform == 'win32'` marker), installed from
  `scripts/brain-lock-windows.txt` (`python3 scripts/dmg_brain.py lock`
  regenerates it with `uv pip compile --python-platform x86_64-pc-windows-msvc
  --generate-hashes`) with `--require-hashes --no-deps`, wheels only, from
  PyPI only, with `PIP_CONFIG_FILE` set to the null device and no `PIP_*`
  variable from the build machine. The build fails if the lock and the pins
  differ or if pip installed anything that is not an exact pin. The embeddable
  Python has no pip, so a host Python of the same minor version installs into
  its `Lib\site-packages` through a throwaway build venv, and the brain itself
  is built offline (`--no-build-isolation --no-index`) with the locked
  setuptools.
- **Only what the brain runs,** as the macOS DMG does (`PRUNE_SITE` in
  `scripts/dmg_brain.py`). setuptools is left out after the build: its
  unsigned launchers would ship, and its `distutils-precedence.pth` would run
  at every brain start. Of pywin32 only what mcp imports stays: `pywintypes`,
  `win32api`, `win32con` and `win32job` (with `_win32sysloader` and the
  pywintypes DLL). Pythonwin, COM, ISAPI, the service host, the demos, tests,
  headers and the other extension modules are left out. The build, and the
  install check on the installed copy, import these modules and fail if they
  do not load.
- **Still unsigned:** the client and the compiled parts of some dependency
  wheels (cffi, cryptography, msgpack, pillow, pydantic-core, pywin32,
  rpds-py, websockets). The build prints them; Smart App Control judges those
  by reputation.
- **Isolated brain:** `handsfree-brain.cmd` runs `python.exe -I -B`, so user
  site-packages, `PYTHONPATH` and `PYTHONUSERBASE` cannot load code into it.
- **No build-machine paths:** the client is built with `--remap-path-prefix`
  for the checkout and the cargo home, pip installs with `--no-compile`,
  `direct_url.json` and the console-script launchers are removed, byte-code is
  compiled once with
  `python -B -m compileall -f -s <stage> -p brain\python --invalidation-mode unchecked-hash`,
  and the build fails if any staged file still names the checkout, the stage
  folder or the cargo home.

It builds a file; it does not sign, upload or publish. The host Python must be 3.13.

```
pwsh clients/windows/packaging/build-msi.ps1 -HostPython python
```
