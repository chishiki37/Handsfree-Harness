//! The Windows app without its windows: one connection to the engine that
//! stays open, and everything the bar and Home can ask of it. The windows
//! send [`Cmd`]s and draw the [`State`]; what only Windows can do is behind
//! [`Platform`]. So all of this runs, and is tested, on any OS.
//!
//! Nothing is captured before the user accepted who receives it, Drive needs
//! their yes each time the app opens, and the microphone is open only for a
//! request, for Live, for meeting notes everyone was told of, or for a check.

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::mpsc::{Receiver, TryRecvError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::backend::Backends;
use crate::consent::Gate as Consent;
use crate::demonstration::Recorder;
use crate::draw::Canvas;
use crate::history::{History, Task};
use crate::media::MediaKind;
use crate::privacy::{CaptureScope, TargetBinding, private_display};
use crate::product;
use crate::protocol::{BrainEvent, Mode, SessionCreated};
use crate::session::{Client, ClientConfig, Confirm, UserMonitor};
use crate::settings::Settings;
use crate::transport::Transport;
use crate::voice::{Ear, Gate, Microphone, Reach};
use crate::{disclosure, lines, meetings};

/// What the windows, the tray and the shortcuts ask for.
#[derive(Deserialize, Debug, Clone, PartialEq)]
#[serde(tag = "do", rename_all = "snake_case")]
pub enum Cmd {
    Ask {
        text: String,
    },
    Stop,
    Live {
        on: bool,
    },
    ToggleLive,
    /// Live's microphone.
    Mute {
        on: bool,
    },
    ToggleMute,
    /// Stop the reply that is being read out. The next one is read again.
    Hush,
    /// One spoken request: open the microphone, then close it and send.
    Talk {
        on: bool,
    },
    Fresh,
    /// A change to the settings, by name.
    Set {
        to: Value,
    },
    /// A key or token; empty: forget it.
    Secret {
        name: String,
        value: String,
    },
    MeetingStart {
        title: String,
        anyone: bool,
    },
    /// Everyone was told.
    MeetingTold,
    MeetingAsk {
        text: String,
    },
    MeetingStop,
    Meetings,
    Meeting {
        id: String,
    },
    MicCheck {
        on: bool,
    },
    DismissAnswer,
    ClearHistory,
    /// Select a part of the screen for the next request, or forget the one selected.
    Part,
    /// The part the user drew, `[x, y, w, h]` in screen pixels.
    PartAt {
        area: [i32; 4],
    },
    PartClear,
    /// The guide showed who receives what, and the user accepted it.
    Accept,
    /// The window opened: say everything again.
    Hello,
    Retry,
    Quit,
}

/// Something the windows show once, next to the state.
#[derive(Serialize, Debug, Clone, PartialEq)]
#[serde(tag = "is", rename_all = "snake_case")]
pub enum News {
    History {
        tasks: Vec<Task>,
    },
    Meetings {
        list: Vec<meetings::Past>,
    },
    Meeting {
        id: String,
        notes: String,
        lines: Vec<meetings::Line>,
    },
    /// A request that acts was sent from Home: get out of the way.
    Aside,
    /// Let the user draw a part of this display, `[x, y, w, h]` in screen pixels.
    Pick {
        screen: [i32; 4],
    },
}

#[derive(Serialize, Debug, Clone, PartialEq, Default)]
pub struct Live {
    pub on: bool,
    pub starting: bool,
    pub muted: bool,
}

#[derive(Serialize, Debug, Clone, PartialEq, Default)]
pub struct Meeting {
    /// off, starting, tell, recording or writing.
    pub phase: String,
    pub note: String,
    pub title: String,
}

#[derive(Serialize, Debug, Clone, PartialEq)]
pub struct Caption {
    /// "you" or "handsfree".
    pub who: String,
    pub text: String,
    /// Counts up, so the same words said again show again.
    pub n: u64,
}

#[derive(Serialize, Debug, Clone, PartialEq, Default)]
pub struct Answer {
    pub text: String,
    pub problem: bool,
}

#[derive(Serialize, Debug, Clone, PartialEq, Default)]
pub struct Check {
    pub on: bool,
    pub level: f32,
    /// A voice is heard now, near enough to count.
    pub heard: bool,
    pub times: u32,
}

/// Everything the bar and Home show.
#[derive(Serialize, Debug, Clone, PartialEq, Default)]
pub struct State {
    pub name: String,
    /// off, connecting, ready or failed.
    pub status: String,
    pub note: String,
    /// What must be set up before anything can run.
    pub needed: String,
    /// idle, listening, thinking, working, waiting or error.
    pub doing: String,
    pub text: String,
    pub live: Live,
    pub talking: bool,
    /// How loud the microphone is, 0 to 10.
    pub level: u8,
    pub meeting: Meeting,
    pub modes: Value,
    pub now: Option<Task>,
    pub recent: Vec<Task>,
    pub answer: Option<Answer>,
    pub caption: Option<Caption>,
    /// A reply came while captions were off.
    pub missed: bool,
    /// The user shows a job: watching or review.
    pub watch: String,
    /// Who receives what is shared.
    pub sending: String,
    /// The same, one by one, and whether the user accepted them.
    pub recipients: Vec<String>,
    pub accepted: bool,
    /// The part of the screen selected for the next request, in screen pixels.
    pub part: Option<[i32; 4]>,
    pub settings: Option<Settings>,
    /// The keys that are set, never their values.
    pub keys: Vec<String>,
    pub check: Check,
    /// Speech is turned into text on this computer.
    pub hears_here: bool,
}

/// An engine that answers, and the token it must prove.
pub struct Engine {
    pub url: String,
    pub token: Option<String>,
}

/// What a session needs of the OS.
pub struct Seams {
    pub backends: Backends,
    /// The app instance shared, in Private mode.
    pub target: Option<TargetBinding>,
}

pub trait Platform {
    /// The engine, started with `env` if it does not run yet. May take a minute.
    fn engine(&mut self, env: &[(String, String)]) -> Result<Engine, String>;
    /// Stop the engine this app started, if it did.
    fn stop_engine(&mut self);
    fn connect(&mut self, url: &str) -> Result<Box<dyn Transport>, String>;
    fn seams(&mut self, share: Option<&str>, mode: Mode) -> Result<Seams, String>;
    fn user_monitor(&mut self) -> UserMonitor;
    fn microphone(&mut self, id: &str) -> Box<dyn Microphone>;
    /// Everything this computer plays, for meeting notes.
    fn playback(&mut self) -> Option<Box<dyn Microphone>>;
    fn canvas(&mut self) -> Option<Box<dyn Canvas>>;
    fn recorder(&mut self, target: Option<TargetBinding>) -> Option<Box<dyn Recorder>>;
    /// Asks before a step the safety check stopped.
    fn confirm(&mut self) -> Confirm;
    /// A question with yes and no; no answer is a no.
    fn ask(&mut self, question: &str) -> bool;
    /// The hooks saw the user press something: they can take over and stop.
    fn sees_user(&mut self) -> bool;
    fn speak(&mut self, text: &str);
    fn hush(&mut self);
    fn speaking(&mut self) -> bool;
    fn secret(&mut self, name: &str) -> Option<String>;
    fn set_secret(&mut self, name: &str, value: &str) -> Result<(), String>;
    fn show(&mut self, state: &State);
    fn news(&mut self, news: &News);
}

/// Where this app keeps its own files.
#[derive(Debug, Clone)]
pub struct Paths {
    pub settings: PathBuf,
    pub history: PathBuf,
    pub meetings: PathBuf,
    pub consent: Option<PathBuf>,
}

impl Paths {
    pub fn new(home: &Path) -> Self {
        let data = home.join(product::DATA_DIR);
        Paths {
            settings: data.join("windows-app.json"),
            history: data.join("windows-history.json"),
            meetings: data.join("meetings"),
            consent: crate::consent::default_path(),
        }
    }
}

const PIECE: Duration = Duration::from_millis(15);
const FRAME_GAP: Duration = Duration::from_secs(1);
const SHOW_GAP: Duration = Duration::from_millis(60);
const LIVE_WAIT: Duration = Duration::from_secs(45);
/// A request that never gets an answer stops being waited for.
const PATIENCE: Duration = Duration::from_secs(180);
/// Seconds until the engine is tried again.
const RETRIES: [u64; 4] = [2, 5, 15, 30];

/// One spoken request while its microphone is open.
struct Talk {
    ear: Ear,
    heard: bool,
    sound: Vec<i16>,
}

pub struct App<P: Platform> {
    pub p: P,
    paths: Paths,
    settings: Settings,
    cmds: Receiver<Cmd>,
    client: Option<Client<Box<dyn Transport>>>,
    created: Option<SessionCreated>,
    recorder: Option<Box<dyn Recorder>>,
    watching: bool,
    status: &'static str,
    note: String,
    tries: usize,
    retry_at: Option<Instant>,
    /// The recipients of this session were accepted.
    accepted: bool,
    /// The user said yes to Drive since the app opened.
    drive_ok: bool,
    /// The keys that are set.
    have: Vec<String>,
    /// Esc twice was seen, and its end was handled.
    stop_seen: bool,
    /// When the user stopped it: what ends then is no problem.
    stopped_at: Option<Instant>,
    /// Requests asked before the engine was there.
    pending: VecDeque<String>,
    /// A request was sent and has not ended yet.
    waiting: Option<Instant>,
    want_live: bool,
    live_since: Option<Instant>,
    live: bool,
    muted: bool,
    gate: Gate,
    mic: Option<Box<dyn Microphone>>,
    playback: Option<Box<dyn Microphone>>,
    talk: Option<Talk>,
    check: Option<(Ear, u32)>,
    level: f32,
    meeting: Meeting,
    meeting_wanted: Option<(String, bool)>,
    /// Live was off before the notes.
    live_for_notes: bool,
    last_frame: Option<Instant>,
    history: History,
    answer: Option<Answer>,
    caption: Option<Caption>,
    captions: u64,
    missed: bool,
    heard: String,
    error_until: Option<Instant>,
    error: String,
    shown: State,
    shown_at: Option<Instant>,
    quit: bool,
}

fn off() -> Meeting {
    Meeting {
        phase: "off".into(),
        ..Default::default()
    }
}

fn keys_set<P: Platform>(p: &mut P) -> Vec<String> {
    let set = |id: &str, p: &mut P| p.secret(id).is_some_and(|v| !v.is_empty());
    let ids = product::KEYS.iter().map(|(id, _, _)| id);
    ids.filter(|id| set(id, p)).map(|id| id.to_string()).collect()
}

/// The engine's words are written for its Mac app.
fn here(text: &str) -> String {
    text.replace("this Mac", "this PC").replace("your Mac", "your PC")
}

pub fn now() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64())
}

impl<P: Platform> App<P> {
    pub fn new(mut p: P, paths: Paths, cmds: Receiver<Cmd>) -> Self {
        let settings = Settings::load(&paths.settings);
        let have = keys_set(&mut p);
        App {
            have,
            stop_seen: false,
            stopped_at: None,
            history: History::load(&paths.history),
            gate: Gate::new(Reach::Near),
            p,
            paths,
            settings,
            cmds,
            client: None,
            created: None,
            recorder: None,
            watching: false,
            status: "off",
            note: String::new(),
            tries: 0,
            retry_at: Some(Instant::now()),
            accepted: false,
            drive_ok: false,
            pending: VecDeque::new(),
            waiting: None,
            want_live: false,
            live_since: None,
            live: false,
            muted: false,
            mic: None,
            playback: None,
            talk: None,
            check: None,
            level: 0.0,
            meeting: off(),
            meeting_wanted: None,
            live_for_notes: false,
            last_frame: None,
            answer: None,
            caption: None,
            captions: 0,
            missed: false,
            heard: String::new(),
            error_until: None,
            error: String::new(),
            shown: State::default(),
            shown_at: None,
            quit: false,
        }
    }

    pub fn settings(&self) -> &Settings {
        &self.settings
    }

    /// Run until the user quits.
    pub fn run(&mut self) {
        while self.tick() {}
        self.close_microphones();
        self.p.hush();
        self.client = None; // lets go of anything held
        self.p.stop_engine();
    }

    /// One round: what was asked, what was heard, what the engine said.
    pub fn tick(&mut self) -> bool {
        loop {
            match self.cmds.try_recv() {
                Ok(cmd) => self.handle(cmd),
                Err(TryRecvError::Empty) => break,
                Err(TryRecvError::Disconnected) => self.quit = true,
            }
            if self.quit {
                return false;
            }
        }
        if self.client.is_none() && self.retry_at.is_some_and(|t| Instant::now() >= t) {
            self.connect();
        }
        if let Err(why) = self.listen() {
            self.close_microphones();
            self.want_live = false;
            self.drop_live();
            self.problem(&why);
        }
        if self.client.is_some() {
            if let Err(why) = self.talk_to_engine() {
                self.lost(&why);
            }
        } else {
            std::thread::sleep(PIECE);
        }
        self.show();
        true
    }

    // -------------------------------------------------------------- the engine

    fn environment(&mut self) -> Vec<(String, String)> {
        let keys: Vec<(String, Option<String>)> = product::KEYS
            .iter()
            .map(|(id, _, _)| (id.to_string(), self.p.secret(id)))
            .collect();
        product::environment(&self.settings, &|k| {
            keys.iter().find(|(id, _)| id == k).and_then(|(_, v)| v.clone())
        })
    }

    fn needed(&self) -> Option<String> {
        product::setup_needed(&self.settings, &|k| self.have.iter().any(|x| x == k))
    }

    fn connect(&mut self) {
        self.retry_at = None;
        self.client = None;
        self.created = None;
        self.accepted = false;
        if self.needed().is_some() {
            self.status = "off";
            self.note.clear();
            return;
        }
        self.status = "connecting";
        self.note = "Starting the engine".into();
        self.show_now();
        match self.open() {
            Ok(()) => {
                self.status = "ready";
                self.note.clear();
                self.tries = 0;
            }
            Err(why) => self.failed(&why),
        }
    }

    fn failed(&mut self, why: &str) {
        self.status = "failed";
        self.note = here(why);
        let wait = RETRIES[self.tries.min(RETRIES.len() - 1)];
        self.tries += 1;
        self.retry_at = Some(Instant::now() + Duration::from_secs(wait));
        if !self.pending.is_empty() {
            self.pending.clear();
            self.problem(&format!("Not sent: {}", here(why)));
        }
    }

    fn open(&mut self) -> Result<(), String> {
        let env = self.environment();
        let engine = self.p.engine(&env)?;
        let mode = self.settings.mode();
        let share = (!self.settings.share_app.is_empty()).then(|| self.settings.share_app.clone());
        if mode == Mode::Background && share.is_none() {
            return Err("Background works in one app: pick it under Settings > Privacy, or pick another mode".into());
        }
        if mode == Mode::Drive && engine.token.is_none() {
            return Err("Drive needs the engine Handsfree starts itself, and another one is running. Close it, then press Retry".into());
        }
        let seams = self.p.seams(share.as_deref(), mode)?;
        let mut cfg = ClientConfig::new(if cfg!(windows) {
            "handsfree-windows/0.3"
        } else {
            "handsfree-test/0.3"
        });
        cfg.owner_token = engine.token.clone();
        cfg.mode = mode;
        cfg.live = true;
        cfg.drive_consent = mode == Mode::Drive && self.drive_ok;
        self.recorder = self.p.recorder(seams.target);
        cfg.can_watch = self.recorder.is_some();
        if let (Some(name), Some(binding)) = (&share, seams.target) {
            let displays = seams.backends.capture.displays();
            let display = match displays.as_slice() {
                [] => return Err("no display".into()),
                [only] => only.id,
                all => private_display(binding, all, &seams.backends.capture.windows())
                    .ok_or_else(|| format!("no visible window of {name} on any display"))?,
            };
            cfg.scope = CaptureScope::Private {
                display,
                binding,
                name: name.clone(),
            };
        }
        let canvas = if self.settings.draw { self.p.canvas() } else { None };
        cfg.can_draw = canvas.is_some();
        let t = self.p.connect(&engine.url)?;
        let mut c = Client::new(cfg, t, seams.backends);
        c.set_user_monitor(self.p.user_monitor());
        c.set_confirm(self.p.confirm());
        if let Some(canvas) = canvas {
            c.set_canvas(canvas);
        }
        self.created = Some(c.start(Duration::from_secs(10))?);
        self.client = Some(c);
        self.watching = false;
        // Accepted before: a job the engine starts by its clock can see the screen too.
        self.accepted = self.recipients().is_some_and(|r| self.consent().accepted_already(&r));
        Ok(())
    }

    /// The connection is gone: nothing more is captured, and it is tried again.
    fn lost(&mut self, why: &str) {
        self.client = None;
        self.close_microphones();
        self.drop_live();
        self.want_live = false;
        self.waiting = None;
        self.history.end_all(now());
        if !matches!(self.meeting.phase.as_str(), "off") {
            self.meeting = Meeting {
                note: "Handsfree lost its engine. What was written down up to then was kept.".into(),
                ..off()
            };
        }
        self.failed(why);
    }

    /// Start over with the settings as they are now.
    fn reconnect(&mut self, engine_too: bool) {
        self.close_microphones();
        self.drop_live();
        self.waiting = None;
        self.history.end_all(now());
        self.client = None;
        if engine_too {
            self.p.stop_engine();
        }
        self.tries = 0;
        self.retry_at = Some(Instant::now());
    }

    /// The user accepts who receives the screen, text and voice, once for each
    /// set of recipients, before anything is captured.
    fn accept(&mut self, live: bool) -> Result<(), String> {
        let mut recipients = self.recipients().ok_or("Handsfree is not connected")?;
        if self.accepted && !live {
            return Ok(());
        }
        if live {
            let model = product::live_model(&self.settings);
            let to = disclosure::recipient(&model, &|v| self.base_url(v)).unwrap_or_else(|| "this computer".into());
            recipients.push(format!(
                "Live, which stays on until you stop it (your screen, and any voice near the microphone): {to}"
            ));
        }
        if !self.consent().accepted_already(&recipients) {
            let question = crate::consent::question(&recipients);
            if !self.may(&question) {
                return Err("Nothing was sent: you did not accept who receives it.".into());
            }
            Consent::new(self.paths.consent.clone(), true, Box::new(|_| None)).check(&recipients, &mut |_| {})?;
        }
        self.accepted = true;
        Ok(())
    }

    /// The guide's page showed the recipients themselves, so nothing is asked again.
    /// Live, which hears the room, still asks when it is first turned on.
    fn accept_shown(&mut self) -> Result<(), String> {
        let recipients = self
            .recipients()
            .ok_or("Handsfree is not connected yet, so there is nothing to accept.")?;
        Consent::new(self.paths.consent.clone(), true, Box::new(|_| None)).check(&recipients, &mut |_| {})?;
        self.accepted = true;
        Ok(())
    }

    fn recipients(&self) -> Option<Vec<String>> {
        let created = self.created.as_ref()?;
        Some(disclosure::recipients(created, &|v| self.base_url(v)))
    }

    /// What the user accepted so far.
    fn consent(&self) -> Consent {
        Consent::new(self.paths.consent.clone(), false, Box::new(|_| None))
    }

    /// The address of a server of the user's own, as the engine was given it.
    fn base_url(&self, vendor: &str) -> Option<String> {
        if vendor == "whisper-local" && !self.settings.whisper_url.trim().is_empty() {
            return Some(product::whisper_url(&self.settings.whisper_url));
        }
        disclosure::env_base_url(vendor)
    }

    // -------------------------------------------------------------- requests

    fn handle(&mut self, cmd: Cmd) {
        let done = match cmd {
            Cmd::Ask { text } => self.ask(&text),
            Cmd::Stop => self.stop(),
            Cmd::Live { on } => self.set_live(on),
            Cmd::ToggleLive => self.set_live(!(self.live || self.live_since.is_some())),
            Cmd::Mute { on } => self.mute(on),
            Cmd::ToggleMute => self.mute(!self.muted),
            Cmd::Hush => {
                self.p.hush();
                Ok(())
            }
            Cmd::Talk { on } => self.set_talk(on),
            Cmd::Fresh => match (&mut self.client, self.live) {
                (Some(c), true) => c.fresh_topic(),
                _ => Ok(()),
            },
            Cmd::Set { to } => self.set(&to),
            Cmd::Secret { name, value } => self.set_secret(&name, &value),
            Cmd::MeetingStart { title, anyone } => self.start_meeting(title, anyone),
            Cmd::MeetingTold => match (&mut self.client, self.meeting.phase.as_str()) {
                (Some(c), "tell") => c.meeting_told(),
                _ => Ok(()),
            },
            Cmd::MeetingAsk { text } => match (&mut self.client, self.meeting.phase.as_str()) {
                (Some(c), "recording") => c.ask_meeting(&text.chars().take(500).collect::<String>()),
                _ => Ok(()),
            },
            Cmd::MeetingStop => self.stop_meeting(),
            Cmd::Meetings => {
                let list = meetings::all(&self.paths.meetings);
                self.p.news(&News::Meetings { list });
                Ok(())
            }
            Cmd::Meeting { id } => {
                if let Some((notes, lines)) = meetings::read(&self.paths.meetings, &id) {
                    self.p.news(&News::Meeting { id, notes, lines });
                }
                Ok(())
            }
            Cmd::MicCheck { on } => self.set_check(on),
            Cmd::Part => self.pick_part(),
            Cmd::PartAt { area } => self.part_at(area),
            Cmd::PartClear => self.client.as_mut().map_or(Ok(()), |c| c.clear_part()),
            Cmd::Accept => self.accept_shown(),
            Cmd::DismissAnswer => {
                self.answer = None;
                Ok(())
            }
            Cmd::ClearHistory => {
                self.history.clear();
                self.say_history();
                Ok(())
            }
            Cmd::Hello => {
                self.shown = State::default();
                self.shown_at = None;
                self.say_history();
                Ok(())
            }
            Cmd::Retry => {
                self.tries = 0;
                self.retry_at = Some(Instant::now());
                Ok(())
            }
            Cmd::Quit => {
                self.quit = true;
                Ok(())
            }
        };
        if let Err(why) = done {
            self.problem(&why);
        }
    }

    fn say_history(&mut self) {
        let tasks = self.history.tasks().to_vec();
        self.p.news(&News::History { tasks });
    }

    fn problem(&mut self, why: &str) {
        let text = here(why);
        self.error = text.clone();
        self.error_until = Some(Instant::now() + Duration::from_secs(6));
        self.say_caption("handsfree", &text);
        self.answer = Some(Answer { text, problem: true });
    }

    fn say_caption(&mut self, who: &str, text: &str) {
        if text.trim().is_empty() {
            return;
        }
        self.captions += 1;
        self.caption = Some(Caption {
            who: who.into(),
            text: text.trim().into(),
            n: self.captions,
        });
        self.missed = !self.settings.captions && who == "handsfree";
    }

    fn ask(&mut self, text: &str) -> Result<(), String> {
        let text = text.trim();
        if text.is_empty() {
            return Ok(());
        }
        if let Some(needed) = self.needed() {
            return Err(needed);
        }
        self.p.hush();
        if self.client.is_none() {
            self.pending.push_back(text.to_string());
            self.retry_at = Some(Instant::now());
            return Ok(());
        }
        self.send(text)
    }

    fn send(&mut self, text: &str) -> Result<(), String> {
        self.accept(false)?;
        self.missed = false;
        self.say_caption("you", text);
        self.answer = None;
        self.error_until = None;
        let acts = !self.settings.mode().posts_nothing();
        if acts {
            self.p.news(&News::Aside);
        }
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        c.resume();
        c.capture_once()?;
        self.last_frame = Some(Instant::now());
        c.send_text(text)?;
        self.waiting = Some(Instant::now());
        Ok(())
    }

    // -------------------------------------------------------------- a part of the screen

    fn pick_part(&mut self) -> Result<(), String> {
        if let Some(needed) = self.needed() {
            return Err(needed);
        }
        let connecting = "Handsfree is still connecting. Try again in a moment.";
        let c = self.client.as_mut().ok_or(connecting)?;
        if c.part().is_some() {
            return c.clear_part();
        }
        let screen = c.shown_display().ok_or("The screen cannot be seen now.")?;
        self.accept(false)?;
        let screen = screen.map(|v| v.round() as i32);
        self.p.news(&News::Pick { screen });
        Ok(())
    }

    fn part_at(&mut self, area: [i32; 4]) -> Result<(), String> {
        if !self.accepted {
            return Ok(()); // only after `pick_part`, which asks
        }
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        if c.stopped() {
            c.resume(); // selecting is asking for something new
        }
        c.select_part(area.map(f64::from))?;
        self.last_frame = Some(Instant::now());
        Ok(())
    }

    /// Everything stops: what runs, what waits, what is said, and Live. Notes
    /// of a meeting are written up, not lost.
    fn stop(&mut self) -> Result<(), String> {
        self.stopped_at = Some(Instant::now());
        self.pending.clear();
        self.p.hush();
        if self.talk.take().is_some() {
            self.close_microphones();
        }
        self.waiting = None;
        match &mut self.client {
            Some(c) => c.stop_now().and_then(|()| c.clear_part()),
            None => Ok(()),
        }
    }

    // -------------------------------------------------------------- settings

    fn set(&mut self, to: &Value) -> Result<(), String> {
        let was = self.settings.clone();
        let mut new = was.with(to)?;
        if new.mode() == Mode::Drive && was.mode() != Mode::Drive && !self.drive_ok {
            if !self.p.sees_user() {
                return Err(
                    "Drive is off: Handsfree cannot see your mouse and keyboard, so you could not take over or \
                            stop it with Esc. If Handsfree runs as administrator, start it normally."
                        .into(),
                );
            }
            let whose = match new.share_app.as_str() {
                "" => "in any window on your screen".to_string(),
                app => format!("only in the windows of {app}"),
            };
            if !self.may(&format!(
                "Let Handsfree use your mouse and keyboard?\n\nIt will move your real mouse and type, {whose}. Move the \
                 mouse or press a key while it works, and it stops what it is doing. Esc twice stops everything. It asks \
                 before anything its safety check finds risky.\n\nThis holds until you close Handsfree."
            )) {
                return Ok(()); // still in the mode it was in
            }
            self.drive_ok = true;
        }
        if new.mode() == Mode::Background && new.share_app.is_empty() {
            return Err("Background works in one app: pick it under Settings > Privacy first.".into());
        }
        if new.share_app.is_empty() && was.mode() == Mode::Background && to.get("share_app").is_some() {
            new.mode = Mode::Guide.as_str().into();
        }
        if was.bar && !new.bar {
            // Closed, it leaves nothing running out of sight.
            if self.live || self.live_since.is_some() {
                self.set_live(false)?;
            }
            if self.waiting.is_some() || self.talk.is_some() {
                self.stop()?;
            }
        }
        let before = self.environment();
        self.settings = new;
        self.settings.save(&self.paths.settings)?;
        if self.settings.captions && !was.captions {
            if self.missed {
                self.captions += 1;
                if let Some(c) = &mut self.caption {
                    c.n = self.captions; // the reply that was missed
                }
            }
            self.missed = false;
        }
        if !self.settings.aloud && was.aloud {
            self.p.hush();
        }
        if self.settings.reach != was.reach {
            self.gate = Gate::new(self.live_reach());
        }
        let engine_too = self.environment() != before;
        let s = &self.settings;
        if engine_too || s.mode != was.mode || s.share_app != was.share_app || s.draw != was.draw {
            self.reconnect(engine_too);
        } else if s.microphone != was.microphone && self.mic.is_some() {
            self.close_microphones();
            if self.live && !self.muted {
                self.open_microphone()?;
            }
        }
        Ok(())
    }

    fn set_secret(&mut self, name: &str, value: &str) -> Result<(), String> {
        if !product::KEYS.iter().any(|(id, _, _)| *id == name) {
            return Err("unknown key".into());
        }
        self.p.set_secret(name, value.trim())?;
        self.have = keys_set(&mut self.p);
        self.reconnect(true);
        Ok(())
    }

    // -------------------------------------------------------------- the microphone

    fn open_microphone(&mut self) -> Result<(), String> {
        if self.mic.is_none() {
            let id = self.settings.microphone.clone();
            let mut mic = self.p.microphone(&id);
            mic.start()?;
            self.mic = Some(mic);
        }
        Ok(())
    }

    fn close_microphones(&mut self) {
        for m in [&mut self.mic, &mut self.playback] {
            if let Some(mut m) = m.take() {
                m.stop();
            }
        }
        self.talk = None;
        self.check = None;
        self.level = 0.0;
    }

    /// Speech is written down on this computer, so no sound leaves it.
    fn hears_here(&self) -> bool {
        self.created.as_ref().is_some_and(|c| c.voice_local == Some(true))
    }

    /// How far away the user may be for Live to take their voice.
    fn live_reach(&self) -> Reach {
        self.settings.reach()
    }

    fn set_talk(&mut self, on: bool) -> Result<(), String> {
        if !on {
            return self.end_talk();
        }
        if self.talk.is_some() || self.live {
            return Ok(());
        }
        if let Some(needed) = self.needed() {
            return Err(needed);
        }
        if self.client.is_none() {
            return Err("Handsfree is still connecting. Try again in a moment.".into());
        }
        if !self.hears_here()
            && matches!(
                self.created.as_ref().and_then(|c| c.stt.as_deref()),
                None | Some("" | "off")
            )
        {
            return Err(
                "No speech model is picked, so the microphone stays closed. Pick one under Settings > Models.".into(),
            );
        }
        self.accept(false)?;
        self.p.hush();
        self.set_check(false)?;
        self.open_microphone()?;
        self.talk = Some(Talk {
            ear: Ear::new(self.live_reach()),
            heard: false,
            sound: Vec::new(),
        });
        Ok(())
    }

    /// The sound leaves only now, and only when somebody spoke.
    fn end_talk(&mut self) -> Result<(), String> {
        let Some(talk) = self.talk.take() else { return Ok(()) };
        self.close_microphones();
        if !talk.heard {
            self.say_caption(
                "handsfree",
                "No voice was heard, so nothing was sent. Settings > Voice shows how loud you are.",
            );
            return Ok(());
        }
        let acts = !self.settings.mode().posts_nothing();
        self.answer = None;
        if acts {
            self.p.news(&News::Aside);
        }
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        c.resume();
        c.capture_once()?;
        self.last_frame = Some(Instant::now());
        c.send_voice(&talk.sound)?;
        self.waiting = Some(Instant::now());
        Ok(())
    }

    fn set_check(&mut self, on: bool) -> Result<(), String> {
        if on == self.check.is_some() || (on && (self.live || self.talk.is_some())) {
            return Ok(());
        }
        if on {
            self.open_microphone()?;
            self.check = Some((Ear::new(self.live_reach()), 0));
        } else {
            self.close_microphones();
        }
        Ok(())
    }

    /// What the microphones heard since the last round, to where it belongs.
    fn listen(&mut self) -> Result<(), String> {
        let recording = self.meeting.phase == "recording";
        if recording && let Some(p) = &mut self.playback {
            let sound = p.read()?;
            if !sound.is_empty()
                && let Some(c) = &mut self.client
            {
                c.send_sound_as(MediaKind::MeetingSound, &sound)?;
            }
        }
        let Some(mic) = &mut self.mic else { return Ok(()) };
        let sound = mic.read()?;
        if sound.is_empty() {
            return Ok(());
        }
        self.level = self.level * 0.7 + crate::voice::loudness(&sound) * 0.3;
        if let Some(t) = &mut self.talk {
            t.sound.extend_from_slice(&sound);
            let _ = t.ear.feed(&sound);
            t.heard |= t.ear.speaking();
            if t.sound.len() >= crate::voice::MOST * crate::voice::RATE / 25 {
                return self.end_talk();
            }
        } else if let Some((ear, times)) = &mut self.check {
            let was = ear.speaking();
            let _ = ear.feed(&sound);
            *times += (!was && ear.speaking()) as u32;
        } else if self.live && !self.muted {
            // Its own voice is not a request: silence while it speaks.
            let own = self.p.speaking();
            let passed = if own {
                self.gate = Gate::new(if recording { Reach::Far } else { self.live_reach() });
                vec![0; sound.len()]
            } else {
                self.gate.pass(&sound)
            };
            if !passed.is_empty()
                && let Some(c) = &mut self.client
            {
                c.send_sound(&passed)?;
            }
        }
        Ok(())
    }

    // -------------------------------------------------------------- Live

    fn set_live(&mut self, on: bool) -> Result<(), String> {
        if !on {
            self.want_live = false;
            if self.meeting.phase != "off" && self.meeting.phase != "writing" {
                return Err("Notes are being taken, and they are part of Live. Stop them under Meetings first.".into());
            }
            self.meeting_wanted = None;
            if self.live || self.live_since.is_some() {
                if let Some(c) = &mut self.client {
                    c.stop_live()?;
                }
                self.close_microphones();
                self.drop_live();
            }
            return Ok(());
        }
        if self.live || self.live_since.is_some() {
            return Ok(());
        }
        if let Some(needed) = self.needed() {
            return Err(needed);
        }
        if let Some(needed) = product::live_needed(&self.settings, &|k| self.have.iter().any(|x| x == k)) {
            return Err(needed);
        }
        if self.client.is_none() {
            self.want_live = true;
            self.retry_at = Some(Instant::now());
            return Ok(());
        }
        self.accept(true)?;
        self.close_microphones();
        let model = product::live_model(&self.settings);
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        c.resume();
        c.start_live(&model)?;
        self.live_since = Some(Instant::now());
        self.muted = false;
        self.missed = false;
        Ok(())
    }

    fn drop_live(&mut self) {
        self.live = false;
        self.live_since = None;
        self.muted = false;
    }

    fn mute(&mut self, on: bool) -> Result<(), String> {
        if !self.live || on == self.muted {
            return Ok(());
        }
        self.muted = on;
        if on {
            if let Some(mut m) = self.mic.take() {
                m.stop();
            }
            self.level = 0.0;
        } else {
            self.gate = Gate::new(if self.meeting.phase == "recording" {
                Reach::Far
            } else {
                self.live_reach()
            });
            self.open_microphone()?;
        }
        match &mut self.client {
            Some(c) => c.mute_live(on),
            None => Ok(()),
        }
    }

    /// The engine's answer to `live.start`, or Live ended by itself.
    fn live_changed(&mut self) -> Result<(), String> {
        let Some(c) = &mut self.client else { return Ok(()) };
        let (on, why) = (c.live_on(), c.live_error().map(str::to_string));
        if on && !self.live && self.live_since.is_some() {
            self.live = true;
            self.live_since = None;
            self.gate = Gate::new(self.live_reach());
            self.open_microphone()?;
            if let Some((title, anyone)) = self.meeting_wanted.take() {
                self.begin_meeting(&title, anyone)?;
            }
        } else if !on && (self.live || (self.live_since.is_some() && why.is_some())) {
            self.close_microphones();
            self.drop_live();
            if self.meeting_wanted.take().is_some() {
                self.meeting = off();
            }
            if let Some(why) = why {
                self.problem(&format!("Live is off: {why}"));
            }
        } else if self.live_since.is_some_and(|t| t.elapsed() > LIVE_WAIT) {
            self.drop_live();
            self.meeting_wanted = None;
            self.meeting = off();
            return Err("Live did not start: the engine did not answer in time.".into());
        }
        Ok(())
    }

    // -------------------------------------------------------------- meeting notes

    fn start_meeting(&mut self, title: String, anyone: bool) -> Result<(), String> {
        if self.meeting.phase != "off" {
            return Ok(());
        }
        let title: String = title.trim().chars().take(200).collect();
        self.live_for_notes = !self.live;
        self.meeting = Meeting {
            phase: "starting".into(),
            note: "Nothing is recorded yet.".into(),
            title: title.clone(),
        };
        let done = if self.live {
            self.begin_meeting(&title, anyone)
        } else {
            self.meeting_wanted = Some((title, anyone));
            self.set_live(true).map(|()| {
                if !self.want_live && self.live_since.is_none() {
                    self.meeting = off();
                }
            })
        };
        if done.is_err() {
            self.meeting = off();
            self.meeting_wanted = None;
        }
        done
    }

    /// `room`: the microphone and everything this PC plays, so it covers an
    /// online meeting too. The user tells everyone; nothing is posted for them.
    fn begin_meeting(&mut self, title: &str, anyone: bool) -> Result<(), String> {
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        c.start_meeting(title, anyone)
    }

    fn stop_meeting(&mut self) -> Result<(), String> {
        if self.meeting.phase == "starting" {
            self.meeting_wanted = None;
            self.meeting = off();
            return self.set_live(false);
        }
        match &mut self.client {
            Some(c) => c.stop_meeting(),
            None => Ok(()),
        }
    }

    fn meeting_changed(&mut self) -> Result<(), String> {
        let Some(m) = self.client.as_mut().and_then(|c| c.meeting.take()) else {
            return Ok(());
        };
        let was = std::mem::replace(&mut self.meeting.phase, m.phase.clone());
        self.meeting.note = here(m.note.as_deref().unwrap_or_default());
        match m.phase.as_str() {
            "recording" if was != "recording" => {
                self.p.hush();
                // Everyone was told: the engine decides how far it listens.
                self.gate = Gate::new(Reach::Far);
                if let Some(mut p) = self.p.playback() {
                    match p.start() {
                        Ok(()) => self.playback = Some(p),
                        Err(e) => self.meeting.note = format!("Only the microphone is heard: {e}"),
                    }
                }
            }
            "recording" => {}
            _ => {
                if let Some(mut p) = self.playback.take() {
                    p.stop();
                }
                if was == "recording" {
                    self.gate = Gate::new(self.live_reach());
                }
                if m.phase == "off" {
                    let list = meetings::all(&self.paths.meetings);
                    self.p.news(&News::Meetings { list });
                    if std::mem::take(&mut self.live_for_notes) && self.live {
                        let note = std::mem::take(&mut self.meeting.note);
                        self.set_live(false)?;
                        self.meeting.note = note;
                    }
                }
            }
        }
        Ok(())
    }

    // -------------------------------------------------------------- the engine's side

    fn talk_to_engine(&mut self) -> Result<(), String> {
        while let Some(text) = self.pending.pop_front() {
            if let Err(why) = self.send(&text) {
                self.problem(&why);
            }
        }
        if std::mem::take(&mut self.want_live)
            && let Err(why) = self.set_live(true)
        {
            self.meeting = off();
            self.meeting_wanted = None;
            self.problem(&why);
        }
        self.job()?;
        let c = self.client.as_mut().ok_or("Handsfree is not connected")?;
        c.poll_user()?;
        if c.stopped() && !self.stop_seen {
            // Esc twice: the engine ends Live and what runs; nothing here goes on either.
            self.waiting = None;
            self.pending.clear();
            self.p.hush();
            if self.talk.is_some() {
                self.close_microphones();
            }
            self.stop_seen = true;
            self.stopped_at = Some(Instant::now());
            return self.after();
        }
        self.stop_seen = c.stopped();
        // A picture a second while there is something to see it for.
        let watching =
            (self.live && !self.muted && self.meeting.phase != "recording") || c.working() || self.waiting.is_some();
        if watching && self.accepted && self.last_frame.is_none_or(|t| t.elapsed() >= FRAME_GAP) {
            if let Err(e) = c.capture_once() {
                c.log.push(format!("no frame: {e}"));
            }
            self.last_frame = Some(Instant::now());
        }
        if self.waiting.is_some_and(|t| t.elapsed() > PATIENCE) {
            self.waiting = None;
        }
        // One message, or a moment's rest.
        let event = c.pump(PIECE)?;
        if let Some(e) = event {
            self.event(e)?;
        }
        self.after()
    }

    fn event(&mut self, e: BrainEvent) -> Result<(), String> {
        let mode = self.settings.mode.clone();
        match e {
            BrainEvent::TaskUpdated(t) => {
                let over = matches!(t.state.as_str(), "done" | "stopped");
                self.history.update(&t, &mode, now());
                if over {
                    self.waiting = None;
                    self.save_history();
                }
            }
            BrainEvent::Commands(batch) => {
                for cmd in &batch.cmds {
                    // Shown only when nothing else is said about the task.
                    if let Some(text) = lines::done_text(&cmd.line) {
                        self.history.note(&text);
                    }
                    self.history.step(&cmd.cmd_id, &cmd.line, now());
                }
            }
            BrainEvent::Error(e) => {
                self.waiting = None;
                let by_user = self.stopped_at.is_some_and(|t| t.elapsed() < Duration::from_secs(4));
                if by_user && e.message.starts_with("Task stopped") {
                    self.say_caption("handsfree", "Stopped.");
                } else {
                    self.problem(&e.message);
                }
            }
            BrainEvent::Switch(s) => match s.to.as_str() {
                "mute" => self.mute(true)?,
                "on" => self.mute(false)?,
                "off" => {
                    if let Err(why) = self.set_live(false) {
                        self.problem(&why);
                    }
                }
                _ => {}
            },
            _ => {}
        }
        Ok(())
    }

    /// What the engine said and did since the last round.
    fn after(&mut self) -> Result<(), String> {
        let Some(c) = &mut self.client else { return Ok(()) };
        let results = std::mem::take(&mut c.results);
        let said = std::mem::take(&mut c.said);
        let transcripts = std::mem::take(&mut c.transcripts);
        c.log.clear();
        if c.labels.len() > 1 {
            let last = c.labels.pop();
            c.labels.clear();
            c.labels.extend(last);
        }
        for r in &results {
            self.history.result(r, now());
        }
        for t in transcripts {
            let done = t.is_final == Some(true);
            if t.role == "user" {
                self.heard = t.text.clone();
                self.say_caption("you", &t.text);
            } else {
                self.say_caption("handsfree", &here(&t.text));
                if done {
                    self.reply(&t.text);
                }
            }
        }
        for text in said {
            self.say_caption("handsfree", &here(&text));
            self.reply(&text);
        }
        self.live_changed()?;
        self.meeting_changed()
    }

    fn reply(&mut self, text: &str) {
        let text = here(text.trim());
        if text.is_empty() {
            return;
        }
        if self.settings.aloud && self.meeting.phase == "off" {
            self.p.speak(&text);
        }
        self.answer = Some(Answer { text, problem: false });
    }

    /// The user shows a job: what they do goes to the engine until it is done.
    fn job(&mut self) -> Result<(), String> {
        let Some(c) = &mut self.client else { return Ok(()) };
        let watching = c.watch.as_deref() == Some("watching");
        let Some(recorder) = &mut self.recorder else {
            return Ok(());
        };
        if watching && !self.watching {
            recorder.start()?;
        } else if !watching && self.watching {
            recorder.stop();
        }
        self.watching = watching;
        if watching {
            for step in recorder.drain() {
                c.send_watch_step(&step)?;
            }
        }
        Ok(())
    }

    fn save_history(&mut self) {
        if let Err(why) = self.history.save(&self.paths.history) {
            self.error = why;
        }
        self.say_history();
    }

    // -------------------------------------------------------------- what is shown

    fn doing(&self) -> (&'static str, String) {
        if self.error_until.is_some_and(|t| Instant::now() < t) {
            return ("error", self.error.clone());
        }
        if self.talk.is_some() {
            return ("listening", "Listening".into());
        }
        let c = self.client.as_ref();
        match c.and_then(|c| c.labels.last()).map(String::as_str) {
            Some("Thinking") => return ("thinking", "Thinking".into()),
            Some("Working") => return ("working", self.history.doing().unwrap_or_else(|| "Working".into())),
            Some("Waiting for you") => return ("waiting", "Waiting for you".into()),
            _ if self.waiting.is_some() || !self.pending.is_empty() => return ("thinking", "Thinking".into()),
            _ => {}
        }
        if self.live_since.is_some() || self.want_live {
            return ("thinking", "Starting Live".into());
        }
        if self.live && !self.muted && self.meeting.phase == "off" {
            return ("listening", String::new());
        }
        ("idle", String::new())
    }

    fn state(&self) -> State {
        let (doing, text) = self.doing();
        let modes = product::MODES
            .iter()
            .map(|m| json!({"id": m.mode.as_str(), "title": m.title, "short": m.short, "note": m.note}))
            .collect::<Vec<_>>();
        let sending = match &self.created {
            Some(c) => {
                let what = match self.settings.share_app.as_str() {
                    "" => "Your whole screen".to_string(),
                    app => format!("Only {app}"),
                };
                let to = disclosure::recipients(c, &|v| self.base_url(v));
                if to.is_empty() {
                    format!("{what} stays on this PC")
                } else {
                    format!("{what} goes to {} while Handsfree works", to.join(", "))
                }
            }
            None => String::new(),
        };
        State {
            name: product::NAME.into(),
            status: self.status.into(),
            note: self.note.clone(),
            needed: self.needed().unwrap_or_default(),
            doing: doing.into(),
            text,
            live: Live {
                on: self.live,
                starting: self.live_since.is_some() || self.want_live,
                muted: self.muted,
            },
            talking: self.talk.is_some(),
            level: ((20.0 * self.level.max(1e-4).log10() + 60.0) / 5.0).clamp(0.0, 10.0) as u8,
            meeting: self.meeting.clone(),
            modes: Value::from(modes),
            now: self.history.now().cloned(),
            recent: self.history.recent(3),
            answer: self.answer.clone(),
            caption: self.caption.clone(),
            missed: self.missed,
            watch: self.client.as_ref().and_then(|c| c.watch.clone()).unwrap_or_default(),
            sending,
            recipients: self.recipients().unwrap_or_default(),
            accepted: self.accepted,
            part: self
                .client
                .as_ref()
                .and_then(|c| c.part())
                .map(|a| a.map(|v| v.round() as i32)),
            settings: Some(self.settings.clone()),
            keys: self.have.clone(),
            check: match &self.check {
                Some((ear, times)) => Check {
                    on: true,
                    level: (self.level * 200.0).round() / 200.0,
                    heard: ear.voice || ear.speaking(),
                    times: *times,
                },
                None => Check::default(),
            },
            hears_here: self.hears_here(),
        }
    }

    fn show(&mut self) {
        if self.shown_at.is_none_or(|t| t.elapsed() >= SHOW_GAP) {
            self.show_now();
        }
    }

    /// The windows are up to date first: nothing moves until the user answers.
    fn may(&mut self, question: &str) -> bool {
        self.show_now();
        self.p.ask(question)
    }

    fn show_now(&mut self) {
        let s = self.state();
        self.shown_at = Some(Instant::now());
        if s != self.shown {
            self.p.show(&s);
            self.shown = s;
        }
    }
}
