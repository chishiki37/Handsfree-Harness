# Handsfree for Windows

Ask about what is on your screen, by voice or by typing, and get an answer. It looks at your screen when you ask and sends
the picture and your question to the model you choose. It clicks and types only when you turn Drive on.

This folder is the complete Windows project: the app, the engine, the tests and the installer. It needs nothing from
`../mac`. The engine in `src/` is the same as the Mac app's, so a fix made in one has to be copied to the other.

> While you use it, pictures of your screen and what you ask go to the model you picked, unless it runs on this PC.

## Install and use

You need 64-bit Windows 10 (1903) or 11, and a key for a model that accepts pictures, or a model on this PC.

1. Build the installer (see [Build the installer](#build-the-installer)) and run the `.msi` it makes. It is not signed, so Windows may warn about it, and Smart App Control may block it.
2. Open **Handsfree** from the Start menu. A small bar shows at the top of the screen, and Home opens.
3. The guide in Home takes you through it: a model and its key, what is sent and to whom, the microphone, and the shortcuts.
   Nothing is sent before you agree there. Keys are kept in Windows Credential Manager. "Set up later" skips it; it is
   under Settings > General again.
4. Click the bar, type a question and press `Enter`.

Home needs Microsoft Edge WebView2, which is part of Windows 11 and of an up-to-date Edge. Without it the bar still works.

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
| `Ctrl+Alt+S` | Stop the reply being read. The next one is read again |
| `Ctrl+Alt+P` | Ask about a part of the screen: drag over it. Press again to let it go |
| `Esc` twice | Stop everything |

Change them under Settings > Shortcuts. It says there when another app has the same keys.

Home has quick actions for Live, the microphone, captions, the bar, drawing and how it helps (Guide or Drive), what was
asked before, meeting notes, and settings. Closing Home leaves the bar and the icon by the clock. Quit is in that
icon's menu. "Open Handsfree when I sign in" is under Settings > General.

### Opening things

In Drive, "open Chrome", "open my Downloads folder" or "open example.com" does just that. It opens apps that are in the Start
menu, folders that exist, and web or mail links; never a file, a program by its path, or a folder on another computer. An app
that is already open comes forward instead. With one app shared (Settings > Privacy > Share) it opens nothing else.

### A part of the screen

Press `Ctrl+Alt+P`, or the button next to the field in Home, drag over a part of the screen, and ask. A sharper picture of that
part goes with that one request, **next to the picture of your whole screen, which is sent as usual**. To share less than the
whole screen, pick one app under Settings > Privacy > Share: the rest is then blacked out.

### What it learned, and notes for one app

Settings > Learned shows its lessons, skills, tools, schedule and files, to change or remove. Settings > Privacy > Notes for one
app keeps instructions it follows in that app only, such as how you sign emails. They go to the model you picked only while that app
is the one in front or the one shared. For this, the name of the app in front is sent with your screen; in Private mode only the
shared app's name ever is.

### Meeting notes

Home > Meetings > Take notes. It records the microphone and what the PC plays, turns both into text with the model picked
under Settings, and writes the notes when you stop. Tell the people in the meeting first: it asks you to confirm that. The
notes are in `%USERPROFILE%\.handsfree-harness\meetings`.

## In a terminal

**Handsfree (terminal)** in the Start menu asks in a terminal window instead. It reads the keys set in that shell, not what
you set in the app. Do not run both at once. All its options are in [clients/windows/README.md](clients/windows/README.md).

## What is not here

The Mac app has these and this one does not: installing speech-to-text on the PC, a practice app in the guide, copying a part
of the screen as a picture, and drawing on a screen other than the main one. It does not update itself.

**Tested:** the installer, the engine starting and stopping, and the bar, in Wine, a Windows stand-in on Linux. Home was
tested in a browser. Captions, drawings, typing, Drive, opening things and selecting a part of the screen were tested in Wine too. **Not tested yet:** a real Windows PC and the apps in its Start menu, a real
microphone, real meeting sound, real screen capture, and Home and the Learned page inside WebView2. Try it first on something that does not matter.

## Run it from the source

You need [Rust](https://rustup.rs) and Python 3.13. In PowerShell, in this folder:

```powershell
py -3.13 -m venv .venv
.venv\Scripts\python -m pip install -e ".[dev]"
$env:OPENAI_API_KEY = "your key"
$env:HANDSFREE_PROVIDER = "openai:model-name"
.venv\Scripts\python -m handsfree.cli serve
```

Then, in a second window:

```powershell
cargo run --locked --manifest-path clients/Cargo.toml -p handsfree-windows --bin handsfree-windows -- --text "what is on my screen?"
```

`--fake` uses a made-up screen, so it works on any computer and shares nothing.

## Tests

```
python -m pytest
cargo test --locked --manifest-path clients/Cargo.toml
```

Set `HANDSFREE_PYTHON` to the Python of your `.venv` to include the client tests that run the real engine.

## Build the installer

| On | Run | Needs |
|---|---|---|
| Windows | `pwsh clients/windows/packaging/build-msi.ps1 -HostPython python` | Rust, Python 3.13, the .NET SDK |
| Linux | `python3 clients/windows/packaging/build_msi.py` | Rust with the `x86_64-pc-windows-gnu` target, mingw-w64, msitools, wixl 0.103, uv, Python 3.13 |

The result is in `clients/windows/packaging/out`. The Windows script bundles python.org's signed Python. The Linux one
bundles the unsigned one from python-build-standalone.

## What is where

| | |
|---|---|
| `src/handsfree/` | The engine (Python): prompts, models, safety checks, memory. Some parts are for the Mac only |
| `clients/windows/` | The Windows app (Rust): bar, Home, screen capture, accessibility, keyboard, and the installer in `packaging/` |
| `clients/core/` | The app's session, safety and privacy rules, the same on any system |
| `clients/protocol/`, `protocol/` | The messages between the two, and their specification. The code calls the engine "brain" |
| `scripts/` | The locked list of engine packages, and the checks the installer build runs |

## License

MIT, see `LICENSE`. The keyboard and pointer mapping in `clients/windows/src/keys.rs` is ported from
[aievolutionpl/Voice-control-agent](https://github.com/aievolutionpl/Voice-control-agent), also MIT.
