//! A request spoken into a made-up microphone, through the runner, to the
//! real Python engine with a scripted model and a scripted transcriber. No
//! sound is recorded on this machine and nothing leaves 127.0.0.1.
//!
//! Runs when HANDSFREE_PYTHON points at a Python with the engine's packages;
//! skipped otherwise.

use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};

use handsfree_client_core::consent::Gate;
use handsfree_client_core::fakes;
use handsfree_client_core::runner::{RunHooks, parse_args, run_with};
use handsfree_client_core::voice::Microphone;

const ENGINE: &str = r#"
import asyncio, http.server, json, os, re, sys, tempfile, threading
ASKED = "Where do I change the font size"
class ModelServer(http.server.BaseHTTPRequestHandler):
    # /audio/transcriptions and /chat/completions, as a model server serves them.
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers["content-length"]))
        if self.path.endswith("/audio/transcriptions"):
            print(f"UPLOAD {body.count(b'RIFF')} {len(body)}", flush=True)
            kind, out = "application/json", json.dumps({"text": ASKED}).encode()
        else:
            sent = json.loads(body)
            pictures = 0
            for m in sent["messages"]:
                if isinstance(m["content"], list):
                    pictures += sum(c["type"] == "image_url" for c in m["content"])
                    m["content"] = [c for c in m["content"] if c["type"] != "image_url"]
            assert "input_audio" not in json.dumps(sent)
            told = json.dumps([pictures, sent], sort_keys=True)
            # The only two things that differ between any two runs: a task's random number, and the clock.
            told = re.sub(r'#\d{9,} ', '#N ', told)
            told = re.sub(r"captured at t=[\d.]+s", "captured at t=T", told)
            print("ASKED " + told, flush=True)
            kind = "text/event-stream"
            out = b"".join(b"data: " + json.dumps(d).encode() + b"\n\n" for d in (
                {"choices": [{"index": 0, "delta": {"content": 'say "Open the Format menu."\ndone "explained"\n'}}]},
                {"choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]})) + b"data: [DONE]\n\n"
        self.send_response(200)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
model_server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ModelServer)
model_server.daemon_threads = True
threading.Thread(target=model_server.serve_forever, daemon=True).start()
os.environ["HANDSFREE_OPENAI_COMPATIBLE_BASE_URL"] = f"http://127.0.0.1:{model_server.server_port}/v1"
os.environ["OPENAI_COMPATIBLE_API_KEY"] = "test"
from websockets.asyncio.server import serve
from handsfree.audio import stt
from handsfree.config import Config
from handsfree.server import Hub
async def heard(self, pcm, rate):
    print(f"HEARD {len(pcm) // 2} {rate}", flush=True)
    return self.text
stt.FakeSTT.transcribe = heard
async def main():
    with tempfile.TemporaryDirectory() as d:
        hub = Hub(Config(provider=sys.argv[2], decider="fake", stt=sys.argv[1], data_dir=d))
        async with serve(hub.websocket, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as s:
            print(f"PORT {s.sockets[0].getsockname()[1]}", flush=True)
            await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)
asyncio.run(main())
"#;

struct Engine {
    child: Child,
    out: BufReader<std::process::ChildStdout>,
    port: String,
}

impl Engine {
    fn start(stt: &str) -> Option<Engine> {
        Engine::with_model(stt, "fake:demo")
    }

    fn with_model(stt: &str, model: &str) -> Option<Engine> {
        let Ok(python) = std::env::var("HANDSFREE_PYTHON") else {
            eprintln!("skipped: set HANDSFREE_PYTHON to a Python with the engine's packages");
            return None;
        };
        let src = concat!(env!("CARGO_MANIFEST_DIR"), "/../../src");
        let mut child = Command::new(python)
            .args(["-c", ENGINE, stt, model])
            .env("PYTHONPATH", src)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut out = BufReader::new(child.stdout.take().unwrap());
        let mut line = String::new();
        out.read_line(&mut line).unwrap();
        let port = line.trim().strip_prefix("PORT ").expect("a port").to_string();
        Some(Engine { child, out, port })
    }

    /// What reached the transcriber.
    fn heard(self) -> Vec<String> {
        self.log("HEARD")
    }

    /// The lines the engine and its model server printed that begin with `what`.
    fn log(mut self, what: &str) -> Vec<String> {
        drop(self.child.stdin.take());
        let lines = (&mut self.out).lines().map_while(Result::ok);
        let got = lines.filter(|l| l.starts_with(what)).collect();
        let _ = self.child.wait();
        got
    }
}

/// Plays samples as fast as they are read.
struct Tape(Vec<i16>, bool);

impl Microphone for Tape {
    fn start(&mut self) -> Result<(), String> {
        self.1 = true;
        Ok(())
    }
    fn read(&mut self) -> Result<Vec<i16>, String> {
        assert!(self.1, "read while closed");
        let n = self.0.len().min(960);
        if n == 0 {
            Err("the tape ended".into())
        } else {
            Ok(self.0.drain(..n).collect())
        }
    }
    fn stop(&mut self) {
        self.1 = false;
    }
}

fn clip(name: &str, loud: f32) -> Vec<i16> {
    let path = format!("{}/../../tests/fixtures/voice/{name}", env!("CARGO_MANIFEST_DIR"));
    let b = std::fs::read(path).unwrap();
    let data = b.windows(4).position(|w| w == b"data").unwrap() + 8;
    let a: Vec<f32> = b[data..]
        .chunks_exact(2)
        .map(|s| i16::from_le_bytes([s[0], s[1]]) as f32 * loud)
        .collect();
    let word = (0..a.len() * 3 / 2).map(|i| a[i * 2 / 3].round() as i16);
    std::iter::repeat_n(0, 24_000)
        .chain(word)
        .chain(std::iter::repeat_n(0, 24_000 * 12))
        .collect()
}

/// `ask`: `--voice` and what goes with it, or `--text` and the words.
fn run(engine: &Engine, sound: Vec<i16>, ask: &[&str]) -> Result<Vec<String>, String> {
    let url = format!("ws://127.0.0.1:{}/v1/session", engine.port);
    let mut args = vec!["--fake", "--brain", &url, "--seconds", "15", "--mode", "guide"];
    args.extend(ask);
    let args: Vec<String> = args.iter().map(|s| s.to_string()).collect();
    let hooks = RunHooks {
        microphone: Some(Box::new(Tape(sound, false))),
        ..RunHooks::fake()
    };
    run_with(
        "handsfree-test/0.1",
        &parse_args(&args)?,
        fakes::backends(None).0,
        hooks,
    )
}

fn speak(engine: &Engine, sound: Vec<i16>, more: &[&str]) -> Result<Vec<String>, String> {
    run(engine, sound, &[&["--voice"], more].concat())
}

/// What the user reads and what the server's model is asked, without the
/// words of a run that only tell how it was started.
fn route(ask: &[&str]) -> Option<(Vec<String>, Vec<String>, Vec<String>)> {
    let e = Engine::with_model("openai-compatible:listener", "openai-compatible:scripted")?;
    let sound = clip("en_open_type.wav", 0.3);
    let mut out = run(&e, sound, ask).unwrap();
    let own = ["session ", "brain ", "Listening.", "Heard "];
    out.retain(|l| !own.iter().any(|o| l.starts_with(o)));
    let (uploads, mut asked): (Vec<_>, Vec<_>) = e.log("").into_iter().partition(|l| l.starts_with("UPLOAD"));
    asked.retain(|l| l.starts_with("ASKED"));
    Some((out, asked, uploads))
}

/// The whole way, twice: microphone or keyboard, engine, model server, answer.
/// Only the sound may differ: one upload, and none for typed words.
#[test]
fn a_spoken_request_goes_the_way_of_a_typed_one() {
    let Some((typed, typed_asked, none)) = route(&["--text", "Where do I change the font size"]) else {
        return;
    };
    let (spoken, spoken_asked, uploads) = route(&["--voice"]).unwrap();
    assert!(none.is_empty(), "{none:?}");
    assert_eq!(uploads.len(), 1, "{uploads:?}");
    assert!(uploads[0].starts_with("UPLOAD 1 "), "one recording: {uploads:?}");
    assert!(!typed_asked.is_empty() && typed_asked[0].contains("Where do I change the font size"));
    assert!(
        typed_asked[0].starts_with("ASKED [1,"),
        "with the screen: {}",
        typed_asked[0]
    );
    assert_eq!(spoken_asked, typed_asked, "the model is asked the same");
    assert!(typed.iter().any(|l| l.contains("Open the Format menu.")), "{typed:?}");
    assert_eq!(spoken, typed, "the user reads the same");
}

#[test]
fn a_spoken_request_runs_like_a_typed_one() {
    let Some(e) = Engine::start("fake:show me a dry run") else {
        return;
    };
    let out = speak(&e, clip("en_open_type.wav", 0.3), &[]).unwrap();
    let all = out.join("\n");
    assert!(
        all.contains("Listening.") && all.contains("The microphone is closed."),
        "{all}"
    );
    let heard = e.heard();
    assert_eq!(heard.len(), 1, "{heard:?}");
    assert!(heard[0].ends_with(" 24000"));
}

#[test]
fn a_room_without_a_voice_sends_nothing() {
    let Some(e) = Engine::start("fake:show me a dry run") else {
        return;
    };
    let out = speak(&e, clip("cough.wav", 1.0), &[]).unwrap();
    assert!(out.iter().any(|l| l.contains("nothing was sent")), "{out:?}");
    assert!(e.heard().is_empty());
}

#[test]
fn without_a_speech_model_the_microphone_never_opens() {
    let Some(e) = Engine::start("off") else { return };
    let err = speak(&e, Vec::new(), &[]).unwrap_err();
    assert!(err.contains("the microphone stays closed"), "{err}");
}

#[test]
fn a_quiet_voice_is_heard() {
    let Some(e) = Engine::start("fake:show me a dry run") else {
        return;
    };
    speak(&e, clip("en_open_type.wav", 0.05), &[]).unwrap();
    assert_eq!(e.heard().len(), 1);
}

/// A microphone that must stay closed.
struct Closed;

impl Microphone for Closed {
    fn start(&mut self) -> Result<(), String> {
        panic!("the microphone was opened");
    }
    fn read(&mut self) -> Result<Vec<i16>, String> {
        unreachable!()
    }
    fn stop(&mut self) {}
}

#[test]
fn a_no_keeps_the_microphone_closed_and_the_question_names_who_gets_the_voice() {
    let Some(e) = Engine::with_model("openai-compatible:listener", "openai-compatible:scripted") else {
        return;
    };
    let asked = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
    let seen = std::rc::Rc::clone(&asked);
    let gate = Gate::new(
        None,
        false,
        Box::new(move |question| {
            seen.borrow_mut().push(question.to_string());
            Some("no".into())
        }),
    );
    let url = format!("ws://127.0.0.1:{}/v1/session", e.port);
    let args = ["--fake", "--brain", &url, "--voice", "--mode", "guide"].map(String::from);
    let hooks = RunHooks {
        consent: Some(gate),
        microphone: Some(Box::new(Closed)),
        ..RunHooks::fake()
    };
    let refused = run_with(
        "handsfree-test/0.1",
        &parse_args(&args).unwrap(),
        fakes::backends(None).0,
        hooks,
    );
    assert!(refused.is_err());
    let asked = asked.borrow();
    assert_eq!(asked.len(), 1);
    assert!(asked[0].contains("your voice: "), "{asked:?}");
    assert!(
        e.log("")
            .iter()
            .all(|l| !l.starts_with("UPLOAD") && !l.starts_with("ASKED"))
    );
}
