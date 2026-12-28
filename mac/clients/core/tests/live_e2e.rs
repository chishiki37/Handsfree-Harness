//! Live through the runner, with a made-up microphone, to the real Python
//! engine: its own Live backend, with a made-up model server that transcribes and
//! answers. No sound is recorded on this machine, nothing is clicked on it,
//! and nothing leaves 127.0.0.1.
//!
//! Runs when HANDSFREE_PYTHON points at a Python with the engine's packages;
//! skipped otherwise.

use std::cell::{Cell, RefCell};
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{Receiver, channel};
use std::time::{Duration, Instant};

use handsfree_client_core::consent::Gate;
use handsfree_client_core::fakes::{self, FakeHandles};
use handsfree_client_core::plan::PlannedEvent;
use handsfree_client_core::protocol::Mode;
use handsfree_client_core::runner::{Drive, RunHooks, parse_args, run_with_output};
use handsfree_client_core::safety::{UserEvent, UserEventKind};
use handsfree_client_core::voice::Microphone;

const MODEL: &str = "local-omni:live-model";
const TOKEN: &str = "0123456789abcdef0123456789abcdef";
const ENGINE: &str = r#"
import asyncio, http.server, json, os, sys, tempfile, threading
heard, token = sys.argv[1], sys.argv[2]
class ModelServer(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def answer(self, kind, out):
        self.send_response(200)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def do_GET(self):
        self.answer("application/json", json.dumps({"data": [{"id": "live-model"}]}).encode())
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        if self.path.endswith("/audio/transcriptions"):
            print(f"UPLOAD {len(body)}", flush=True)
            return self.answer("application/json", json.dumps({"text": heard}).encode())
        text = body.decode()
        assert "input_audio" not in text
        model = json.loads(body)["model"]
        # A typed request goes to the planner, which answers in command lines.
        words = "Open the Format menu." if model == "live-model" else 'say "Open the Format menu."\ndone "explained"\n'
        print("ASKED " + json.dumps([model, heard in text, "image_url" in text]), flush=True)
        if not json.loads(body).get("stream"):
            return self.answer("application/json", json.dumps({"choices": [{"index": 0, "finish_reason": "stop",
                "message": {"role": "assistant", "content": words}}]}).encode())
        self.answer("text/event-stream", b"".join(b"data: " + json.dumps(d).encode() + b"\n\n" for d in (
            {"choices": [{"index": 0, "delta": {"role": "assistant", "content": words}}]},
            {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})) + b"data: [DONE]\n\n")
model_server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ModelServer)
model_server.daemon_threads = True
threading.Thread(target=model_server.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{model_server.server_port}/v1"
os.environ["HANDSFREE_OPENAI_COMPATIBLE_BASE_URL"] = os.environ["HANDSFREE_LOCAL_OMNI_BASE_URL"] = url
os.environ["OPENAI_COMPATIBLE_API_KEY"] = os.environ["LOCAL_OMNI_API_KEY"] = "test"
from websockets.asyncio.server import serve
from handsfree.config import Config
from handsfree.server import Hub
from handsfree.audio import stt
class OnThisComputer:
    # The personal engine writes speech down on this computer when Live runs on a server of your own.
    name = "whisper-local"
    async def transcribe(self, pcm, rate, *a, **k):
        print(f"UPLOAD {len(pcm)}", flush=True)
        return heard
stt.make_stt = lambda *a, **k: OnThisComputer()
async def main():
    with tempfile.TemporaryDirectory() as d:
        cfg = Config(provider="openai-compatible:m", decider="local", stt="whisper-local",
            live_provider="local-omni:live-model", local_omni_hears="stt", data_dir=d)
        hub = Hub(cfg, token or None)
        async with serve(hub.websocket, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as s:
            print(f"PORT {s.sockets[0].getsockname()[1]}", flush=True)
            await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)
asyncio.run(main())
"#;

struct Engine {
    child: Child,
    out: BufReader<std::process::ChildStdout>,
    url: String,
}

impl Engine {
    /// `heard`: what the speech model writes down, whatever is said.
    fn start(heard: &str, token: &str) -> Option<Engine> {
        let Ok(python) = std::env::var("HANDSFREE_PYTHON") else {
            eprintln!("skipped: set HANDSFREE_PYTHON to a Python with the engine's packages");
            return None;
        };
        // SAFETY: every test of this file sets the same value, before its run reads it.
        unsafe { std::env::set_var("HANDSFREE_LIVE_PROVIDER", MODEL) };
        let mut child = Command::new(python)
            .args(["-c", ENGINE, heard, token])
            .env("PYTHONPATH", concat!(env!("CARGO_MANIFEST_DIR"), "/../../src"))
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        out.read_line(&mut line).unwrap();
        let port = line.trim().strip_prefix("PORT ").expect("a port").to_string();
        let url = format!("ws://127.0.0.1:{port}/v1/session");
        Some(Engine { child, out, url })
    }

    /// The lines its model server printed that begin with `what`.
    fn log(mut self, what: &str) -> Vec<String> {
        drop(self.child.stdin.take());
        let lines = (&mut self.out).lines().map_while(Result::ok);
        let got = lines.filter(|l| l.starts_with(what)).collect();
        let _ = self.child.wait();
        got
    }
}

/// Plays a recording once, faster than it was made, then silence. Counts how
/// often it was opened and closed.
struct Tape {
    sound: Vec<i16>,
    open: Rc<Cell<(u32, u32)>>,
}

impl Microphone for Tape {
    fn start(&mut self) -> Result<(), String> {
        let (o, c) = self.open.get();
        assert_eq!(o, c, "opened twice");
        self.open.set((o + 1, c));
        Ok(())
    }
    fn read(&mut self) -> Result<Vec<i16>, String> {
        let (o, c) = self.open.get();
        assert_eq!(o, c + 1, "read while closed");
        let n = self.sound.len().min(960);
        let mut out: Vec<i16> = self.sound.drain(..n).collect();
        out.resize(960, 0);
        Ok(out)
    }
    fn stop(&mut self) {
        let (o, _) = self.open.get();
        self.open.set((o, o));
    }
}

fn clip(name: &str) -> Vec<i16> {
    let path = format!("{}/../../tests/fixtures/voice/{name}", env!("CARGO_MANIFEST_DIR"));
    let b = std::fs::read(path).unwrap();
    let data = b.windows(4).position(|w| w == b"data").unwrap() + 8;
    let a: Vec<f32> = b[data..]
        .chunks_exact(2)
        .map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 * 0.3)
        .collect();
    let word = (0..a.len() * 3 / 2).map(|i| a[i * 2 / 3].round() as i16);
    std::iter::repeat_n(0, 24_000).chain(word).collect()
}

fn typed_after(wait: u64, lines: &'static [&'static str]) -> Receiver<String> {
    let (tx, rx) = channel();
    std::thread::spawn(move || {
        for line in lines {
            std::thread::sleep(Duration::from_millis(wait));
            let _ = tx.send(line.to_string());
        }
        std::thread::sleep(Duration::from_secs(60));
    });
    rx
}

struct Ran {
    result: Result<(), String>,
    out: Vec<String>,
    handles: FakeHandles,
    /// How often the microphone was opened and closed.
    mic: (u32, u32),
}

/// `until`: Esc twice once a line contains it (or after 25 s).
fn live(engine: &Engine, sound: Vec<i16>, args: &[&str], until: &'static str, mut hooks: RunHooks) -> Ran {
    let mut all = vec!["--fake", "--brain", &engine.url, "--live"];
    all.extend(args);
    let all: Vec<String> = all.iter().map(|s| s.to_string()).collect();
    let (backends, handles) = fakes::backends(None);
    let open = Rc::new(Cell::new((0, 0)));
    let out = Rc::new(RefCell::new(Vec::<String>::new()));
    hooks.microphone = Some(Box::new(Tape {
        sound,
        open: open.clone(),
    }));
    let (seen, begun, mut done) = (out.clone(), Instant::now(), false);
    let posted = handles.posted.clone();
    hooks.user_events = Box::new(move || {
        let there =
            seen.borrow().iter().any(|l| l.contains(until)) || (until == "posted" && !posted.borrow().is_empty());
        if done || !(there || begun.elapsed() > Duration::from_secs(25)) {
            return vec![];
        }
        done = true;
        let esc = |t| UserEvent {
            kind: UserEventKind::KeyDown { escape: true },
            tag: 0,
            t,
        };
        vec![esc(1.0), esc(1.3)]
    });
    let lines = out.clone();
    let result = parse_args(&all).and_then(|a| {
        run_with_output("handsfree-test/0.1", &a, backends, hooks, |l| {
            lines.borrow_mut().push(l)
        })
    });
    let out = out.borrow().clone();
    let mic = open.get();
    Ran {
        result,
        out,
        handles,
        mic,
    }
}

fn drive(answer: &'static str, sees: bool) -> Option<Drive> {
    Some(Drive {
        ask: Box::new(move |_| Some(answer.into())),
        sees_user: Box::new(move || sees),
        confirm: Box::new(|_, _| false),
    })
}

fn owned() -> RunHooks {
    RunHooks {
        owner_token: Some(TOKEN.into()),
        ..RunHooks::fake()
    }
}

#[test]
fn a_question_said_in_live_is_answered_and_the_microphone_stays_open() {
    let Some(e) = Engine::start("Where do I change the font size", "") else {
        return;
    };
    let r = live(
        &e,
        clip("en_open_type.wav"),
        &["--mode", "guide"],
        "Format menu",
        RunHooks::fake(),
    );
    let all = r.out.join("\n");
    assert_eq!(r.result, Ok(()), "{all}");
    let at = |t: &str| all.find(t).unwrap_or_else(|| panic!("{t}: {all}"));
    assert!(at("Live is on") < at("You: Where do I change the font size"));
    assert!(at("You: Where") < at("Handsfree: Open the Format menu."));
    assert!(at("Format menu.") < at("Live is off. The microphone is closed."));
    assert_eq!(r.mic, (1, 1));
    assert!(*r.handles.grabs.borrow() >= 1, "it sees the screen");
    assert!(r.handles.posted.borrow().is_empty(), "guide acts on nothing");
    let log = e.log("");
    assert_eq!(log.iter().filter(|l| l.starts_with("UPLOAD")).count(), 1, "{log:?}");
    assert!(
        log.iter().any(|l| l == "ASKED [\"live-model\", true, true]"),
        "with the screen: {log:?}"
    );
}

#[test]
fn live_in_drive_does_what_was_said() {
    let Some(e) = Engine::start("scroll down", TOKEN) else {
        return;
    };
    let hooks = RunHooks {
        drive: drive("yes", true),
        ..owned()
    };
    let r = live(&e, clip("en_open_type.wav"), &["--mode", "drive"], "posted", hooks);
    assert_eq!(r.result, Ok(()), "{:?}", r.out);
    let posted = r.handles.posted.borrow();
    assert!(
        posted
            .iter()
            .any(|(m, e)| *m == Mode::Drive && matches!(e, PlannedEvent::Scroll { .. })),
        "{posted:?} {:?}",
        r.out
    );
}

#[test]
fn drive_does_nothing_without_a_yes_hooks_and_an_engine_of_its_own() {
    let Some(e) = Engine::start("scroll down", TOKEN) else {
        return;
    };
    for (hooks, why) in [
        (
            RunHooks {
                drive: drive("", true),
                ..owned()
            },
            "did not type yes",
        ),
        (
            RunHooks {
                drive: drive("yes", false),
                ..owned()
            },
            "did not see you type",
        ),
        (
            RunHooks {
                drive: drive("yes", true),
                ..RunHooks::fake()
            },
            "the brain this launch starts",
        ),
        (owned(), "no way to ask"),
    ] {
        let r = live(&e, clip("en_open_type.wav"), &["--mode", "drive"], "nothing", hooks);
        assert!(r.result.as_ref().unwrap_err().contains(why), "{why}: {:?}", r.result);
        assert_eq!(
            (r.mic, r.handles.posted.borrow().len(), *r.handles.grabs.borrow()),
            ((0, 0), 0, 0)
        );
    }
    assert!(e.log("").is_empty());
}

#[test]
fn muted_and_typed() {
    let Some(e) = Engine::start("Where do I change the font size", "") else {
        return;
    };
    let hooks = RunHooks {
        // Muted at once, long before the tape's first word; asked by typing; stopped by typing.
        words: || typed_after(1500, &["", "how do I make this bold?", "unmute", "stop"]),
        ..RunHooks::fake()
    };
    // Only silence: what is heard must come from the keyboard.
    let r = live(&e, Vec::new(), &["--mode", "guide"], "never", hooks);
    let all = r.out.join("\n");
    assert_eq!(r.result, Ok(()), "{all}");
    assert!(
        all.contains("Muted: the microphone is closed.") && all.contains("Unmuted"),
        "{all}"
    );
    assert!(all.contains("Handsfree: Open the Format menu."), "{all}");
    assert_eq!(r.mic, (2, 2), "closed while muted, and at the end");
    let log = e.log("");
    assert!(log.iter().all(|l| !l.starts_with("UPLOAD")), "{log:?}");
}

#[test]
fn a_room_without_a_voice_sends_no_sound_on() {
    let Some(e) = Engine::start("Where do I change the font size", "") else {
        return;
    };
    let hooks = RunHooks {
        words: || typed_after(4000, &["stop"]),
        ..RunHooks::fake()
    };
    let r = live(&e, clip("cough.wav"), &["--mode", "guide"], "never", hooks);
    assert_eq!(r.result, Ok(()), "{:?}", r.out);
    let log = e.log("");
    // The engine says hello to its Live model once, with neither words nor picture.
    assert_eq!(log, ["ASKED [\"live-model\", false, false]"]);
}

#[test]
fn a_no_keeps_live_off_and_the_question_says_who_gets_what() {
    let Some(e) = Engine::start("scroll down", "") else {
        return;
    };
    let asked = Rc::new(RefCell::new(String::new()));
    let seen = asked.clone();
    let hooks = RunHooks {
        consent: Some(Gate::new(
            None,
            false,
            Box::new(move |q| {
                *seen.borrow_mut() = q.to_string();
                Some("n".into())
            }),
        )),
        ..RunHooks::fake()
    };
    let r = live(&e, clip("en_open_type.wav"), &["--mode", "guide"], "never", hooks);
    assert!(r.result.is_err());
    assert_eq!((r.mic, *r.handles.grabs.borrow()), ((0, 0), 0));
    let q = asked.borrow();
    assert!(q.contains("Live, which stays on until you stop it"), "{q}");
    assert!(!r.out.iter().any(|l| l.starts_with("Starting Live")));
    assert!(e.log("").is_empty());
}
