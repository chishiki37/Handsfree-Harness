//! The Windows app without its windows, with made-up seams, against the real
//! Python engine and a made-up model server. No sound is recorded on this machine,
//! nothing is clicked on it, and nothing leaves 127.0.0.1.
//!
//! Runs when HANDSFREE_PYTHON points at a Python with the engine's packages;
//! skipped otherwise.

use std::cell::RefCell;
use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{Sender, channel};
use std::time::{Duration, Instant};

use handsfree_client_core::app::{App, Cmd, Engine, News, Paths, Platform, Seams, State};
use handsfree_client_core::demonstration::Recorder;
use handsfree_client_core::draw::{Canvas, Draw, Shape};
use handsfree_client_core::fakes::{self, FakeHandles};
use handsfree_client_core::privacy::TargetBinding;
use handsfree_client_core::protocol::Mode;
use handsfree_client_core::safety::{UserEvent, UserEventKind};
use handsfree_client_core::session::{Confirm, UserMonitor};
use handsfree_client_core::transport::{Transport, WsTransport};
use handsfree_client_core::voice::Microphone;
use handsfree_client_core::{media, product};
use serde_json::{Value, json};

const TOKEN: &str = "0123456789abcdef0123456789abcdef";
const ENGINE: &str = r###"
import asyncio, http.server, importlib.util, json, os, sys, tempfile, threading
heard, plan, data = sys.argv[1:4]
class ModelServer(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    planned = False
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
        sent = json.loads(body)
        if sent["model"] == "live-model":
            words = "Open the Format menu."
        elif sent["model"] == "notes":
            words = "## Decisions\n\n- Ship it on Friday"
        else:
            words = 'done "All finished."\n' if ModelServer.planned else plan
            ModelServer.planned = True
        print("ASKED " + sent["model"], flush=True)
        if not sent.get("stream"):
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
from handsfree.audio import stt
from handsfree.config import Config
from handsfree.server import Hub
ears = "openai-compatible:listener"
if importlib.util.find_spec("handsfree.live.fake"):
    # The personal engine writes speech down on this computer when Live runs on a server of your own.
    ears = "whisper-local"
    class Here:
        name = "whisper-local"
        async def transcribe(self, pcm, rate, *a, **k):
            print(f"UPLOAD {len(pcm)}", flush=True)
            return heard
    import handsfree.server.meeting as meeting
    stt.make_stt = meeting.make_stt = lambda *a, **k: Here()
    import handsfree.server.session as session
    if hasattr(session, "make_stt"): session.make_stt = stt.make_stt
async def main():
    cfg = Config(provider="openai-compatible:planner", decider="local", stt=ears, meeting_model="openai-compatible:notes",
        live_provider="local-omni:live-model", local_omni_hears="stt", data_dir=data)
    async with serve(Hub(cfg, "0123456789abcdef0123456789abcdef").websocket, "127.0.0.1", 0, max_size=8 << 20, origins=[None]) as s:
        print(f"PORT {s.sockets[0].getsockname()[1]}", flush=True)
        await asyncio.get_running_loop().run_in_executor(None, sys.stdin.read)
asyncio.run(main())
"###;

struct Python {
    child: Child,
    out: BufReader<std::process::ChildStdout>,
    url: String,
}

impl Python {
    fn start(heard: &str, plan: &str, data: &str) -> Option<Python> {
        let Ok(python) = std::env::var("HANDSFREE_PYTHON") else {
            eprintln!("skipped: set HANDSFREE_PYTHON to a Python with the engine's packages");
            return None;
        };
        let mut child = Command::new(python)
            .args(["-c", ENGINE, heard, plan, data])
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
        Some(Python { child, out, url })
    }

    fn log(mut self) -> Vec<String> {
        drop(self.child.stdin.take());
        let got = (&mut self.out).lines().map_while(Result::ok).collect();
        let _ = self.child.wait();
        got
    }
}

/// What the made-up computer saw and was told.
#[derive(Default)]
struct World {
    /// The answer to every question.
    yes: bool,
    sees: bool,
    asked: Vec<String>,
    said: Vec<String>,
    news: Vec<News>,
    drawn: Vec<Draw>,
    events: Vec<UserEvent>,
    handles: Option<FakeHandles>,
    sound: Vec<i16>,
    plays: Vec<i16>,
    open: i32,
    opened: u32,
    engines: u32,
    kinds: Vec<u8>,
    secrets: Vec<(String, String)>,
}

type Shared = Rc<RefCell<World>>;

struct Tape(Shared, bool);

impl Microphone for Tape {
    fn start(&mut self) -> Result<(), String> {
        if !self.1 {
            self.0.borrow_mut().open += 1;
            self.0.borrow_mut().opened += 1;
        }
        Ok(())
    }
    fn read(&mut self) -> Result<Vec<i16>, String> {
        let mut w = self.0.borrow_mut();
        let from = if self.1 { &mut w.plays } else { &mut w.sound };
        let n = from.len().min(960);
        let mut out: Vec<i16> = from.drain(..n).collect();
        out.resize(960, 0);
        Ok(out)
    }
    fn stop(&mut self) {
        if !self.1 {
            self.0.borrow_mut().open -= 1;
        }
    }
}

struct Pad(Shared);

impl Canvas for Pad {
    fn draw(&mut self, what: Draw) -> Result<(), String> {
        self.0.borrow_mut().drawn.push(what);
        Ok(())
    }
    fn clear(&mut self) -> Vec<String> {
        self.0.borrow_mut().drawn.drain(..).map(|_| "a".to_string()).collect()
    }
}

/// Counts what kinds of media go out.
struct Wire(WsTransport, Shared);

impl Transport for Wire {
    fn send_text(&mut self, text: String) -> Result<(), String> {
        self.0.send_text(text)
    }
    fn send_binary(&mut self, bytes: Vec<u8>) -> Result<(), String> {
        let (kind, _, _, payload) = media::decode(&bytes)?;
        if payload.iter().any(|b| *b != 0) {
            self.1.borrow_mut().kinds.push(kind as u8);
        }
        self.0.send_binary(bytes)
    }
    fn recv(&mut self, t: Duration) -> Result<Option<handsfree_client_core::transport::Incoming>, String> {
        self.0.recv(t)
    }
}

struct Pc {
    w: Shared,
    url: String,
    state: Rc<RefCell<State>>,
}

impl Platform for Pc {
    fn engine(&mut self, _: &[(String, String)]) -> Result<Engine, String> {
        self.w.borrow_mut().engines += 1;
        Ok(Engine {
            url: self.url.clone(),
            token: Some(TOKEN.into()),
        })
    }
    fn stop_engine(&mut self) {}
    fn connect(&mut self, url: &str) -> Result<Box<dyn Transport>, String> {
        Ok(Box::new(Wire(
            WsTransport::connect(url, Duration::from_secs(5))?,
            self.w.clone(),
        )))
    }
    fn seams(&mut self, _: Option<&str>, _: Mode) -> Result<Seams, String> {
        let (backends, handles) = fakes::backends(None);
        self.w.borrow_mut().handles = Some(handles);
        Ok(Seams { backends, target: None })
    }
    fn user_monitor(&mut self) -> UserMonitor {
        let w = self.w.clone();
        Box::new(move || std::mem::take(&mut w.borrow_mut().events))
    }
    fn microphone(&mut self, _: &str) -> Box<dyn Microphone> {
        Box::new(Tape(self.w.clone(), false))
    }
    fn playback(&mut self) -> Option<Box<dyn Microphone>> {
        Some(Box::new(Tape(self.w.clone(), true)))
    }
    fn canvas(&mut self) -> Option<Box<dyn Canvas>> {
        Some(Box::new(Pad(self.w.clone())))
    }
    fn recorder(&mut self, _: Option<TargetBinding>) -> Option<Box<dyn Recorder>> {
        None
    }
    fn confirm(&mut self) -> Confirm {
        Box::new(|_, _| false)
    }
    fn ask(&mut self, question: &str) -> bool {
        let mut w = self.w.borrow_mut();
        w.asked.push(question.into());
        w.yes
    }
    fn sees_user(&mut self) -> bool {
        self.w.borrow().sees
    }
    fn speak(&mut self, text: &str) {
        self.w.borrow_mut().said.push(text.into());
    }
    fn hush(&mut self) {}
    fn speaking(&mut self) -> bool {
        false
    }
    fn secret(&mut self, name: &str) -> Option<String> {
        let w = self.w.borrow();
        w.secrets.iter().rev().find(|(n, _)| n == name).map(|(_, v)| v.clone())
    }
    fn set_secret(&mut self, name: &str, value: &str) -> Result<(), String> {
        self.w.borrow_mut().secrets.push((name.into(), value.into()));
        Ok(())
    }
    fn show(&mut self, s: &State) {
        *self.state.borrow_mut() = s.clone();
    }
    fn news(&mut self, n: &News) {
        self.w.borrow_mut().news.push(n.clone());
    }
}

struct Rig {
    app: App<Pc>,
    w: Shared,
    state: Rc<RefCell<State>>,
    tx: Sender<Cmd>,
    home: PathBuf,
    python: Option<Python>,
}

impl Rig {
    fn new(name: &str, heard: &str, plan: &str) -> Option<Rig> {
        let home = std::env::temp_dir().join(format!("handsfree-app-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&home);
        let mut paths = Paths::new(&home);
        paths.consent = Some(home.join("consent.json"));
        let data = paths.meetings.parent().unwrap().to_path_buf();
        std::fs::create_dir_all(&data).unwrap();
        let python = Python::start(heard, plan, data.to_str().unwrap())?;
        let picks =
            json!({"model": "openai-compatible:planner", "live_model": "local-omni:live-model", "listening": "whisper-local"});
        std::fs::write(&paths.settings, picks.to_string()).unwrap();
        let w = Rc::new(RefCell::new(World {
            yes: true,
            sees: true,
            ..Default::default()
        }));
        let state = Rc::new(RefCell::new(State::default()));
        let pc = Pc {
            w: w.clone(),
            url: python.url.clone(),
            state: state.clone(),
        };
        let (tx, rx) = channel();
        Some(Rig {
            app: App::new(pc, paths, rx),
            w,
            state,
            tx,
            home,
            python: Some(python),
        })
    }

    fn go(&self, cmd: Value) {
        self.tx.send(serde_json::from_value(cmd).unwrap()).unwrap();
    }

    /// Run until the state is so.
    fn until(&mut self, what: &str, so: impl Fn(&State, &World) -> bool) {
        let end = Instant::now() + Duration::from_secs(20);
        loop {
            self.app.tick();
            if so(&self.state.borrow(), &self.w.borrow()) {
                return;
            }
            assert!(Instant::now() < end, "{what}: {:#?}", self.state.borrow());
        }
    }

    fn a_while(&mut self, ms: u64) {
        let end = Instant::now() + Duration::from_millis(ms);
        while Instant::now() < end {
            self.app.tick();
        }
    }

    fn ready(mut self) -> Self {
        self.until("ready", |s, _| s.status == "ready");
        self
    }

    fn grabs(&self) -> u32 {
        *self.w.borrow().handles.as_ref().unwrap().grabs.borrow()
    }

    fn end(mut self) -> Vec<String> {
        let _ = self.tx.send(Cmd::Quit);
        while self.app.tick() {}
        let log = self.python.take().unwrap().log();
        let _ = std::fs::remove_dir_all(&self.home);
        log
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
    std::iter::repeat_n(0, 12_000).chain(word).collect()
}

const SAY: &str = "say \"Open the Format menu.\"\ndone \"explained\"\n";

#[test]
fn a_typed_request_waits_for_a_yes_then_is_answered_and_kept() {
    let Some(mut r) = Rig::new("ask", "", SAY) else { return };
    r.w.borrow_mut().yes = false;
    r.go(json!({"do": "ask", "text": "How do I change the font?"})); // before it is connected
    r.until("refused", |s, _| s.answer.as_ref().is_some_and(|a| a.problem));
    assert_eq!(r.grabs(), 0, "no picture before the yes");
    r.w.borrow_mut().yes = true;
    r.go(json!({"do": "ask", "text": "How do I change the font?"}));
    r.until("answered", |s, _| {
        s.answer.as_ref().is_some_and(|a| !a.problem) && !s.recent.is_empty() && s.now.is_none()
    });
    let s = r.state.borrow().clone();
    assert_eq!(s.answer.unwrap().text, "Open the Format menu.");
    assert_eq!(
        (s.recent[0].title.as_str(), s.recent[0].state.as_str()),
        ("How do I change the font?", "done")
    );
    assert_eq!(s.caption.unwrap().who, "handsfree");
    assert!(r.grabs() >= 1);
    {
        let w = r.w.borrow();
        assert_eq!(w.asked.len(), 2, "asked again after the no: {:?}", w.asked);
        assert!(w.asked[0].contains("sends your screen"));
        assert!(!w.news.contains(&News::Aside), "guide leaves Home open");
    }
    // Accepted once: the next one just goes. It is in the file too.
    r.go(json!({"do": "ask", "text": "And the size?"}));
    r.until("the second", |s, _| s.recent.len() == 2);
    assert_eq!(r.w.borrow().asked.len(), 2);
    let kept = std::fs::read_to_string(Paths::new(&r.home).history).unwrap();
    assert!(kept.contains("And the size?"));
    r.end();
}

#[test]
fn live_hears_answers_mutes_and_ends() {
    let Some(r) = Rig::new("live", "Where do I change the font size", SAY) else {
        return;
    };
    let mut r = r.ready();
    r.go(json!({"do": "set", "to": {"aloud": true}}));
    r.w.borrow_mut().sound = clip("en_open_type.wav");
    r.go(json!({"do": "toggle_live"}));
    r.until("on", |s, _| s.live.on);
    assert!(
        r.w.borrow()
            .asked
            .iter()
            .any(|q| q.contains("Live, which stays on until you stop it"))
    );
    r.until("answered", |s, _| {
        s.answer.as_ref().is_some_and(|a| a.text == "Open the Format menu.")
    });
    assert_eq!(
        r.w.borrow().said,
        ["Open the Format menu."],
        "turning it on says nothing"
    );
    r.go(json!({"do": "toggle_mute"}));
    r.until("muted", |s, _| s.live.muted);
    assert_eq!(r.w.borrow().open, 0, "muted, the microphone is closed");
    r.a_while(200);
    let before = r.grabs();
    r.a_while(1500);
    assert_eq!(r.grabs(), before, "muted and at rest, no picture is sent");
    r.go(json!({"do": "mute", "on": false}));
    r.until("unmuted", |s, w| !s.live.muted && w.open == 1);
    // Esc twice ends Live and closes the microphone.
    let esc = |t| UserEvent {
        kind: UserEventKind::KeyDown { escape: true },
        tag: 0,
        t,
    };
    r.w.borrow_mut().events = vec![esc(1.0), esc(1.2)];
    r.until("off", |s, w| !s.live.on && w.open == 0);
    // And it can come back.
    r.go(json!({"do": "live", "on": true}));
    r.until("on again", |s, w| s.live.on && w.open == 1);
    r.go(json!({"do": "live", "on": false}));
    r.until("off again", |s, w| !s.live.on && w.open == 0);
    let log = r.end();
    assert_eq!(log.iter().filter(|l| l.starts_with("UPLOAD")).count(), 1, "{log:?}");
}

#[test]
fn talk_sends_one_request_and_silence_sends_nothing() {
    let Some(r) = Rig::new("talk", "How do I change the font?", SAY) else {
        return;
    };
    let mut r = r.ready();
    r.w.borrow_mut().sound = clip("cough.wav");
    r.go(json!({"do": "talk", "on": true}));
    r.until("listening", |s, _| s.talking && s.doing == "listening");
    r.until("played", |_, w| w.sound.is_empty());
    r.go(json!({"do": "talk", "on": false}));
    r.until("nothing", |s, _| {
        s.caption
            .as_ref()
            .is_some_and(|c| c.text.contains("No voice was heard"))
    });
    assert!(!r.w.borrow().kinds.contains(&2), "no sound left");
    r.w.borrow_mut().sound = clip("en_open_type.wav");
    r.go(json!({"do": "talk", "on": true}));
    r.until("played", |s, w| s.talking && w.sound.is_empty());
    assert!(
        !r.w.borrow().kinds.contains(&2),
        "it leaves only once the keys are let go"
    );
    r.go(json!({"do": "talk", "on": false}));
    r.until("answered", |s, _| {
        s.answer.as_ref().is_some_and(|a| a.text == "Open the Format menu.")
    });
    assert_eq!((r.w.borrow().open, r.w.borrow().opened), (0, 2));
    r.end();
}

#[test]
fn drive_needs_a_yes_and_eyes_on_the_user_then_acts() {
    let Some(r) = Rig::new("drive", "", "scroll 600 400 0 3\n") else {
        return;
    };
    let mut r = r.ready();
    r.w.borrow_mut().sees = false;
    r.go(json!({"do": "set", "to": {"mode": "drive"}}));
    r.until("blind", |s, _| {
        s.answer
            .as_ref()
            .is_some_and(|a| a.text.contains("cannot see your mouse"))
    });
    r.w.borrow_mut().sees = true;
    r.w.borrow_mut().yes = false;
    r.go(json!({"do": "set", "to": {"mode": "drive"}}));
    r.until("asked", |_, w| {
        w.asked.iter().any(|q| q.contains("use your mouse and keyboard?"))
    });
    r.a_while(200);
    assert_eq!(r.state.borrow().settings.as_ref().unwrap().mode, "guide");
    r.w.borrow_mut().yes = true;
    r.go(json!({"do": "set", "to": {"mode": "drive"}}));
    r.until("drive", |s, _| {
        s.settings.as_ref().unwrap().mode == "drive" && s.status == "ready"
    });
    r.go(json!({"do": "ask", "text": "go a bit further down"}));
    r.until("done", |s, _| s.recent.first().is_some_and(|t| t.state == "done"));
    let w = r.w.borrow();
    assert!(w.news.contains(&News::Aside), "Home gets out of the way");
    let posted = w.handles.as_ref().unwrap().posted.borrow().clone();
    assert!(!posted.is_empty() && posted.iter().all(|(m, _)| *m == Mode::Drive));
    let steps: Vec<_> = w
        .news
        .iter()
        .rev()
        .find_map(|n| match n {
            News::History { tasks } => Some(
                tasks[0]
                    .steps
                    .iter()
                    .map(|s| (s.text.clone(), s.state.clone()))
                    .collect(),
            ),
            _ => None,
        })
        .unwrap();
    assert_eq!(steps, [("Scroll".to_string(), "done".to_string())]);
    drop(w);
    // The file never says drive: it is asked again next time.
    let file = Paths::new(&r.home).settings;
    assert_eq!(
        handsfree_client_core::settings::Settings::load(&file).mode(),
        Mode::Guide
    );
    r.end();
}

#[test]
fn drawings_show_over_the_screen_and_esc_clears_them() {
    let Some(r) = Rig::new(
        "draw",
        "",
        "box 100 100 50 40 \"Click here\" @a keep\nsay \"There.\"\ndone \"shown\"\n",
    ) else {
        return;
    };
    let mut r = r.ready();
    r.go(json!({"do": "ask", "text": "Where is the button?"}));
    r.until("drawn", |s, w| !w.drawn.is_empty() && !s.recent.is_empty());
    {
        let w = r.w.borrow();
        let Draw::Put(d) = &w.drawn[0] else {
            panic!("{:?}", w.drawn)
        };
        assert!(matches!(d.shape, Shape::Box(_)) && d.text == "Click here" && d.keep);
        assert!(w.handles.as_ref().unwrap().posted.borrow().is_empty());
    }
    r.w.borrow_mut().events = vec![UserEvent {
        kind: UserEventKind::KeyDown { escape: true },
        tag: 0,
        t: 1.0,
    }];
    r.until("cleared", |_, w| w.drawn.is_empty());
    r.end();
}

#[test]
fn a_meeting_is_written_down_only_after_everyone_was_told() {
    let Some(r) = Rig::new("meeting", "We ship it on Friday", SAY) else {
        return;
    };
    let mut r = r.ready();
    r.go(json!({"do": "meeting_start", "title": "Weekly sync", "anyone": true}));
    r.until("tell", |s, _| s.meeting.phase == "tell");
    assert!(r.state.borrow().live.on, "notes are part of Live");
    r.w.borrow_mut().sound = clip("en_open_type.wav");
    r.w.borrow_mut().plays = clip("en_open_type.wav");
    r.a_while(300);
    assert!(!r.w.borrow().kinds.contains(&4), "nothing it plays leaves before that");
    r.go(json!({"do": "live", "on": false}));
    r.until("part of Live", |s, _| {
        s.answer
            .as_ref()
            .is_some_and(|a| a.text.contains("Stop them under Meetings"))
    });
    r.go(json!({"do": "meeting_told"}));
    r.until("recording", |s, _| s.meeting.phase == "recording");
    r.w.borrow_mut().sound = clip("en_open_type.wav");
    r.w.borrow_mut().plays = clip("en_open_type.wav");
    r.until("both sides", |_, w| {
        w.kinds.contains(&4) && w.kinds.contains(&2) && w.sound.is_empty() && w.plays.is_empty()
    });
    r.a_while(2500);
    r.go(json!({"do": "meeting_stop"}));
    r.until("written", |s, _| s.meeting.phase == "off" && !s.live.on);
    assert_eq!(r.w.borrow().open, 0);
    r.go(json!({"do": "meetings"}));
    r.until(
        "listed",
        |_, w| matches!(w.news.last(), Some(News::Meetings { list }) if list.len() == 1),
    );
    let id = match r.w.borrow().news.last() {
        Some(News::Meetings { list }) => {
            assert_eq!(list[0].title, "Weekly sync");
            list[0].id.clone()
        }
        _ => unreachable!(),
    };
    r.go(json!({"do": "meeting", "id": id}));
    r.until("read", |_, w| matches!(w.news.last(), Some(News::Meeting { .. })));
    match r.w.borrow().news.last() {
        Some(News::Meeting { notes, lines, .. }) => {
            assert!(notes.contains("Ship it on Friday"), "{notes}");
            assert!(
                lines.iter().any(|l| l.text.contains("We ship it on Friday")),
                "{lines:?}"
            );
        }
        _ => unreachable!(),
    }
    r.end();
}

#[test]
fn a_part_of_the_screen_goes_with_the_next_request_only() {
    let Some(r) = Rig::new("part", "", SAY) else { return };
    let mut r = r.ready();
    r.w.borrow_mut().yes = false;
    r.go(json!({"do": "part"}));
    r.until("refused", |s, _| s.answer.as_ref().is_some_and(|a| a.problem));
    r.go(json!({"do": "part_at", "area": [10, 10, 200, 100]}));
    r.a_while(100);
    assert_eq!(r.grabs(), 0, "no picture before the yes");
    r.w.borrow_mut().yes = true;
    r.go(json!({"do": "part"}));
    let screen = [0, 0, 1280, 800];
    r.until("asked to draw", |_, w| w.news.contains(&News::Pick { screen }));
    r.go(json!({"do": "part_at", "area": [10, 10, 200, 100]}));
    r.until("selected", |s, _| s.part == Some([10, 10, 200, 100]));
    // Asked again: it is let go. Then once more, and a request takes it.
    r.go(json!({"do": "part"}));
    r.until("let go", |s, _| s.part.is_none());
    r.go(json!({"do": "part_at", "area": [20, 20, 200, 100]}));
    r.until("selected again", |s, _| s.part.is_some());
    r.go(json!({"do": "ask", "text": "What is this?"}));
    r.until("used", |s, _| {
        s.part.is_none() && s.recent.len() == 1 && s.now.is_none()
    });
    let sent = r.w.borrow().kinds.iter().filter(|k| **k == 6).count();
    assert_eq!(sent, 2);
    assert!(!r.end().is_empty());
}

#[test]
fn what_the_guide_showed_and_the_user_accepted_is_not_asked_again() {
    let Some(r) = Rig::new("guide", "", SAY) else { return };
    let mut r = r.ready();
    {
        let s = r.state.borrow();
        assert!(!s.accepted && !s.recipients.is_empty(), "{:?}", s.recipients);
    }
    r.go(json!({"do": "set", "to": {"setup_at": 2}}));
    r.go(json!({"do": "accept"}));
    r.until("accepted", |s, _| {
        s.accepted && s.settings.as_ref().unwrap().setup_at == 2
    });
    assert_eq!(r.grabs(), 0, "accepting sends nothing");
    r.go(json!({"do": "ask", "text": "How do I change the font?"}));
    r.until("answered", |s, _| s.answer.as_ref().is_some_and(|a| !a.problem));
    assert!(r.w.borrow().asked.is_empty());
    // Live hears the room: that is a question of its own.
    r.w.borrow_mut().yes = false;
    r.go(json!({"do": "live", "on": true}));
    r.until("asked for Live", |_, w| {
        w.asked.len() == 1 && w.asked[0].contains("any voice near")
    });
    r.end();
}

#[test]
fn an_engine_that_goes_away_is_said_and_found_again() {
    let Some(r) = Rig::new("lost", "", SAY) else { return };
    let mut r = r.ready();
    r.go(json!({"do": "live", "on": true}));
    r.until("on", |s, w| s.live.on && w.open == 1);
    let old = r.python.take().unwrap();
    old.log();
    r.until("failed", |s, w| s.status == "failed" && !s.live.on && w.open == 0);
    assert!(!r.state.borrow().note.is_empty());
    let data = r.home.join(product::DATA_DIR);
    let new = Python::start("", SAY, data.to_str().unwrap()).unwrap();
    r.app.p.url = new.url.clone();
    r.python = Some(new);
    r.go(json!({"do": "retry"}));
    r.until("back", |s, _| s.status == "ready");
    r.end();
}

#[test]
fn without_a_model_nothing_starts_and_home_says_what_is_missing() {
    let Some(mut r) = Rig::new("setup", "", SAY) else {
        return;
    };
    r.go(json!({"do": "set", "to": {"model": ""}}));
    r.until("needs", |s, _| s.needed.contains("Pick a model") && s.status == "off");
    r.go(json!({"do": "ask", "text": "hi"}));
    r.until("said", |s, _| s.answer.as_ref().is_some_and(|a| a.problem));
    assert_eq!(r.w.borrow().engines, 0);
    r.go(json!({"do": "set", "to": {"model": "openai-compatible:planner"}}));
    r.until("ready", |s, _| s.status == "ready");
    r.end();
}
