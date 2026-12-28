//! The command line both client binaries share.
//!
//! ```text
//! handsfree-windows --fake [--brain ws://127.0.0.1:8885/v1/session] [--text "..."]
//!                  [--mode dry-run|background|drive] [--private NAME] [--seconds N]
//! ```
//!
//! Dry-run is the default. `--fake` uses the fake backends (fixture frame,
//! scripted accessibility tree, input recorder): nothing on this machine is
//! captured or touched. Without `--fake` the OS backends are used once they
//! exist. A headless client denies every confirmation.

use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::time::{Duration, Instant};

use crate::backend::Backends;
use crate::consent;
use crate::demonstration::{Recorder, about_steps};
use crate::disclosure;
use crate::fakes;
use crate::live;
use crate::owner;
use crate::privacy::{CaptureScope, TargetBinding, private_display};
use crate::protocol::{BrainEvent, DEFAULT_BRAIN_URL, Mode, SessionCreated};
use crate::session::{ANOTHER_HANDSFREE, Client, ClientConfig, Confirm, UserMonitor};
use crate::transport::{Transport, WsTransport};
use crate::voice::{self, Microphone, Reach};

#[derive(Debug, Clone, PartialEq)]
pub struct Args {
    pub brain: String,
    pub text: Option<String>,
    pub mode: Mode,
    pub private: Option<String>,
    pub fake: bool,
    pub seconds: u64,
    /// Accept the recipients the run names without being asked (real runs
    /// ask in the terminal before the first frame).
    pub yes: bool,
    /// Speak the request instead of typing it: one thing said, then the
    /// microphone closes (core `voice`).
    pub voice: bool,
    /// Stay on: listen and watch until the user stops it (core `live`).
    pub live: bool,
    /// Only say how loud the microphone is. Connects to nothing.
    pub mic_check: bool,
    /// How far away a voice may be.
    pub reach: Option<Reach>,
}

pub fn parse_args(args: &[String]) -> Result<Args, String> {
    let mut a = Args {
        brain: DEFAULT_BRAIN_URL.into(),
        text: None,
        mode: Mode::DryRun,
        private: None,
        fake: false,
        seconds: 30,
        yes: false,
        voice: false,
        live: false,
        mic_check: false,
        reach: None,
    };
    let mut it = args.iter();
    while let Some(flag) = it.next() {
        let mut value = || it.next().cloned().ok_or(format!("{flag} needs a value"));
        match flag.as_str() {
            "--brain" => a.brain = value()?,
            "--text" => a.text = Some(value()?),
            "--mode" => a.mode = Mode::parse(&value()?).ok_or("mode is dry-run, background, guide or drive")?,
            "--private" => a.private = Some(value()?),
            "--seconds" => a.seconds = value()?.parse().map_err(|_| "seconds must be a number")?,
            "--fake" => a.fake = true,
            "--yes" => a.yes = true,
            "--voice" => a.voice = true,
            "--live" => a.live = true,
            "--mic-check" => a.mic_check = true,
            "--reach" => a.reach = Some(Reach::parse(&value()?).ok_or("reach is near, normal or far")?),
            "--help" | "-h" => return Err(USAGE.into()),
            other => return Err(format!("unknown argument {other}\n{USAGE}")),
        }
    }
    // Drive has a consent step of its own (`consent::ask_drive`), and runs only
    // with hooks that see the user take over. Tested with fakes and in Wine;
    // not yet on a real Windows desktop.
    if a.mode == Mode::Drive && a.text.is_none() && !a.voice && !a.live && !a.mic_check {
        return Err("drive mode needs something to do: add --text \"...\", --voice or --live".into());
    }
    // Background acts only on a bound app, and only --private binds one: a full
    // screen session would answer every acting line with no_target_app (#1155).
    if a.mode == Mode::Background && a.private.is_none() {
        return Err("background mode acts on one app: add --private APP, for example --private notepad".into());
    }
    if a.text.as_ref().is_some_and(|text| text.trim().is_empty()) {
        return Err("--text needs a non-empty request".into());
    }
    if a.voice && a.text.is_some() {
        return Err("--voice is said and --text is typed: give one of them".into());
    }
    if a.live && (a.voice || a.text.is_some()) {
        return Err(
            "--live keeps listening, so it takes no --voice or --text: say or type the request once it is on".into(),
        );
    }
    Ok(a)
}

pub const USAGE: &str = "usage: --fake [--brain URL] [--text TEXT] [--mode dry-run|background|guide|drive] [--private NAME] [--seconds N] [--yes] [--voice] [--live] [--mic-check] [--reach near|normal|far]";

/// The fake app instance `--private` binds to in fake runs.
pub const FAKE_TARGET: TargetBinding = TargetBinding {
    pid: 4242,
    start_time: 1,
};
const TASK_TIMEOUT: &str = "timed out before the task ended";
/// Brain errors that refuse the request itself: the model has no key, or a
/// scripted demo model was asked to act outside dry-run.
const REFUSED_REQUEST: [&str; 5] = ["missing_key", "dry_run_only", "audio", "audio_empty", "audio_busy"];
/// What a run without `--text` prints: it captured nothing.
pub const NO_SCREEN_SENT: &str = "connected, no screen sent (no --text: connection check only)";
/// Printed for a brain this launch did not start: it holds no token we
/// gave it, so it cannot prove what it is.
pub const NOT_VERIFIED: &str = "brain not verified: this launch did not start the brain";

/// The binaries' exit code for a run: 0 when the task finished (or there was
/// no task, only a connection check), 3 when another Handsfree's brain refused
/// the run, 1 with the reason on stderr otherwise.
/// Lines already went to stdout, so a failed task still shows its results.
pub fn exit_code(result: Result<(), String>) -> i32 {
    match result {
        Ok(()) => 0,
        Err(e) => {
            eprintln!("error: {e}");
            if e.starts_with(ANOTHER_HANDSFREE) {
                ANOTHER_HANDSFREE_EXIT
            } else {
                1
            }
        }
    }
}

/// The exit code when another Handsfree's brain refused this run: the Start
/// menu entry tells the user to close that Handsfree instead of starting a
/// second brain that cannot get the port.
pub const ANOTHER_HANDSFREE_EXIT: i32 = 3;

pub fn main(client_name: &str, real: fn() -> Result<Backends, String>) -> i32 {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let a = match parse_args(&args) {
        Ok(a) => a,
        Err(e) => {
            eprintln!("{e}");
            return 2;
        }
    };
    let backends = if a.fake {
        fakes::backends(a.private.as_ref().map(|_| FAKE_TARGET)).0
    } else {
        match real() {
            Ok(b) => b,
            Err(e) => {
                eprintln!("{e}");
                return 2;
            }
        }
    };
    let mut hooks = RunHooks::fake();
    if !a.fake {
        hooks.consent = Some(consent::Gate::terminal(a.yes));
    }
    exit_code(run_with_output(client_name, &a, backends, hooks, |line| {
        println!("{line}")
    }))
}

/// What an OS binary adds to [`run`]: the real Private-mode target and the
/// user-input monitor (low-level hooks on Windows).
pub struct RunHooks {
    /// The app instance `--private NAME` binds to.
    pub target: TargetBinding,
    /// User input from the OS monitor. The session owns it and polls it
    /// between brain messages and before every command (Esc twice stops
    /// everything, other input takes over).
    pub user_events: UserMonitor,
    /// The consent step before the first frame. None only for `--fake`
    /// runs, which send the fixture frame, never this computer's screen.
    pub consent: Option<consent::Gate>,
    /// The owner token of the brain this run started itself (Windows starts
    /// the bundled brain). None: the token a launcher put in the environment
    /// for this brain URL, if any (`owner::from_env`).
    pub owner_token: Option<String>,
    /// Sees a job the user shows ("watch me do this"). None: this run cannot watch.
    pub recorder: Option<Box<dyn Recorder>>,
    /// Lines typed in the terminal, asked for only while a job is shown.
    pub words: fn() -> Receiver<String>,
    /// For `--voice`, `--live` and `--mic-check`. None: this run has no microphone.
    pub microphone: Option<Box<dyn Microphone>>,
    /// What Drive mode needs. None: this run cannot drive.
    pub drive: Option<Drive>,
}

/// Drive mode moves the user's real mouse, so it starts only when they said
/// yes to that, and only while they can stop it.
pub struct Drive {
    /// Asks for the yes (`consent::ask_drive`).
    pub ask: consent::Ask,
    /// The takeover hooks work: they saw the user type that yes. Without
    /// them, Esc twice and taking over would do nothing.
    pub sees_user: Box<dyn Fn() -> bool>,
    /// Asks before a step the safety check stopped.
    pub confirm: Confirm,
}

/// The lines typed in this terminal, from now on.
pub fn typed_lines() -> Receiver<String> {
    let (tx, rx) = channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lines() {
            let Ok(line) = line else { break };
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    rx
}

/// Nobody types: a line that never comes.
fn no_lines() -> Receiver<String> {
    channel().1
}

impl RunHooks {
    /// The hooks of a `--fake` run: the fake target, no user input, no
    /// consent step.
    pub fn fake() -> Self {
        RunHooks {
            target: FAKE_TARGET,
            user_events: Box::new(Vec::new),
            consent: None,
            owner_token: None,
            recorder: None,
            words: no_lines,
            microphone: None,
            drive: None,
        }
    }
}

/// The user asked for this one request to be heard, and accepted who writes it down.
fn voice_reach(asked: Option<Reach>, _elsewhere: bool) -> Result<Reach, String> {
    Ok(asked.unwrap_or(Reach::Normal))
}

/// What to do when no model writes down what is said.
const NO_LISTENING: &str = "no speech model is set, so the microphone stays closed. Set HANDSFREE_STT, for example to \
    openai:gpt-4o-mini-transcribe, close the brain's window, and start Handsfree again";

const NO_MICROPHONE: &str = "this run has no microphone";
const CHECK_SECONDS: usize = 15;

/// Who gets the sound of the request to write it down: None, this computer.
fn voice_goes_to(created: &SessionCreated) -> Result<Option<String>, String> {
    if created.voice_local == Some(true) {
        return Ok(None);
    }
    match created.stt.as_deref().map(str::trim) {
        Some("" | "off") | None => Err(NO_LISTENING.into()),
        Some(spec) => Ok(Some(
            disclosure::recipient(spec, &disclosure::env_base_url).unwrap_or_else(|| spec.to_string()),
        )),
    }
}

const NO_DRIVE: &str = "drive mode runs only in the installed Windows app, on the real screen: this run has no way to ask \
    you or to see you take over";
const DRIVE_NOT_OURS: &str = "drive mode needs the brain this launch starts itself, and another one is running. Close its \
    window, then start Handsfree again";
const DRIVE_BLIND: &str = "drive mode is off: Handsfree did not see you type that, so it would not see you take over or \
    press Esc twice either. Nothing was clicked or typed. If this window runs as administrator, start it normally";

/// The user's yes to Drive, then a check that the hooks saw them give it.
fn allow_drive(mut drive: Drive, verified: bool, app: Option<&str>) -> Result<Confirm, String> {
    if !verified {
        return Err(DRIVE_NOT_OURS.into());
    }
    consent::ask_drive(&mut drive.ask, app)?;
    if !(drive.sees_user)() {
        return Err(DRIVE_BLIND.into());
    }
    Ok(drive.confirm)
}

/// Wait for the user to say one thing. The sound is judged here, and is sent
/// to the engine only once someone spoke.
fn one_request<T: Transport>(
    c: &mut Client<T>,
    mic: &mut dyn Microphone,
    reach: Reach,
    output: &mut dyn FnMut(String),
) -> Result<Option<Vec<i16>>, String> {
    output("Listening. Say your request. It ends when you stop talking; Esc twice cancels.".into());
    let said = voice::listen(mic, reach, || {
        c.poll_user()?;
        Ok(c.stopped())
    })?;
    output(match &said {
        Some(sound) => format!(
            "Heard {:.1} s. The microphone is closed.",
            sound.len() as f32 / voice::RATE as f32
        ),
        None if c.stopped() => "stopped: Esc pressed twice. Nothing was sent.".into(),
        None => "No voice was heard, so nothing was sent. Try --mic-check to see how loud you are.".into(),
    });
    Ok(said)
}

/// Connect, send one request, answer the brain until the task ends or time is up.
/// A timeout or a task the brain stopped is an error; its lines are dropped
/// (the binaries use [`run_with_output`], which prints them first).
pub fn run(client_name: &str, a: &Args, backends: Backends) -> Result<Vec<String>, String> {
    run_with(client_name, a, backends, RunHooks::fake())
}

/// [`run`] with a real target and a user-input monitor.
pub fn run_with(client_name: &str, a: &Args, backends: Backends, hooks: RunHooks) -> Result<Vec<String>, String> {
    let mut lines = Vec::new();
    run_with_output(client_name, a, backends, hooks, |line| lines.push(line))?;
    Ok(lines)
}

/// [`run_with`] that hands each line to `output` as it comes, so command
/// results and replies stay visible even when the task fails.
pub fn run_with_output(
    client_name: &str,
    a: &Args,
    backends: Backends,
    mut hooks: RunHooks,
    mut output: impl FnMut(String),
) -> Result<(), String> {
    // Don't submit a task the client would abandon at once.
    if a.mic_check {
        let mic = hooks.microphone.as_mut().ok_or(NO_MICROPHONE)?;
        return voice::check(
            mic.as_mut(),
            a.reach.unwrap_or(Reach::Normal),
            CHECK_SECONDS,
            &mut output,
        );
    }
    if (a.text.is_some() || a.voice) && a.seconds == 0 {
        return Err(TASK_TIMEOUT.into());
    }
    let mut cfg = ClientConfig::new(client_name);
    // A brain this launch started proves its token before anything is sent
    // (Session::start fails otherwise); any other brain is named unverified.
    cfg.owner_token = hooks.owner_token.clone().or_else(|| owner::from_env(&a.brain));
    let verified = cfg.owner_token.is_some();
    cfg.mode = a.mode;
    cfg.live = a.live;
    cfg.can_watch = hooks.recorder.is_some();
    if a.live
        && let Some(who) = disclosure::brain_recipient(&a.brain)
    {
        // A microphone that stays open goes to the engine on this computer only.
        return Err(format!("Live needs the brain on this computer, and this is {who}"));
    }
    let mut confirm = None;
    if a.mode == Mode::Drive {
        let drive = hooks.drive.take().ok_or(NO_DRIVE)?;
        confirm = Some(allow_drive(drive, verified, a.private.as_deref())?);
        cfg.drive_consent = true;
    }
    if let Some(name) = &a.private {
        // Select once. Capture still checks the bound instance on every frame.
        let display = if cfg.platform.as_deref() == Some("windows") {
            match backends.capture.displays().as_slice() {
                [] => return Err("no display".into()),
                [only] => only.id,
                displays => private_display(hooks.target, displays, &backends.capture.windows())
                    .ok_or_else(|| format!("no visible window of {name:?} on any display"))?,
            }
        } else {
            1
        };
        cfg.scope = CaptureScope::Private {
            display,
            binding: hooks.target,
            name: name.clone(),
        };
    }
    let t = WsTransport::connect(&a.brain, Duration::from_secs(5))?;
    let mut c = Client::new(cfg, t, backends);
    c.set_user_monitor(hooks.user_events);
    if let Some(ask) = confirm {
        c.set_confirm(ask);
    }
    let created = c.start(Duration::from_secs(5))?;
    output(format!("session {} with {}", created.session, created.brain));
    if verified {
        output("brain verified: it is the brain this launch started".into());
    } else {
        output(format!("{NOT_VERIFIED} at {}", a.brain));
    }
    output(disclosure::line(&created, &disclosure::env_base_url));
    // No request, no frame: a bare launch (the Linux menu entry, the Windows
    // Start menu check) only checks the connection and sends no frame. The
    // binaries give such a run the fake backends, so no screen backend (on
    // Wayland, the screen-share dialog) is even opened.
    if a.text.is_none() && !a.voice && !a.live {
        output(NO_SCREEN_SENT.into());
        return Ok(());
    }
    // Said before the microphone opens: where the voice would go, or that it cannot.
    let heard_by = if a.voice { Some(voice_goes_to(&created)?) } else { None };
    let live_model = live::model(std::env::var(live::MODEL_ENV).ok());
    let live_to = disclosure::recipient(&live_model, &disclosure::env_base_url);
    // Real runs: the user accepts the recipients before the first frame.
    if let Some(gate) = &mut hooks.consent {
        // A brain on another machine receives the screen itself.
        let mut recipients = disclosure::recipients(&created, &disclosure::env_base_url);
        recipients.extend(disclosure::brain_recipient(&a.brain));
        if let Some(Some(name)) = &heard_by {
            recipients.push(format!("your voice: {name}"));
        }
        if a.live {
            recipients.push(match &live_to {
                Some(name) => format!("Live, which stays on until you stop it (your screen, and any voice near the microphone): {name}"),
                None => "Live, which stays on until you stop it (your screen, and any voice near the microphone): this computer".into(),
            });
        }
        gate.check(&recipients, &mut output)?;
    }
    if a.live {
        let mic = hooks.microphone.as_mut().ok_or(NO_MICROPHONE)?;
        let reach = voice_reach(a.reach, live_to.is_some() || created.voice_local != Some(true))?;
        let ended = live::run(&mut c, mic.as_mut(), reach, &live_model, hooks.words, &mut output);
        let released = c.release_input();
        if !released.is_empty() {
            output(format!("released: {}", released.join(", ")));
        }
        return ended;
    }
    let mut spoken = None;
    if let Some(elsewhere) = &heard_by {
        let mic = hooks.microphone.as_mut().ok_or(NO_MICROPHONE)?;
        spoken = one_request(
            &mut c,
            mic.as_mut(),
            voice_reach(a.reach, elsewhere.is_some())?,
            &mut output,
        )?;
        if spoken.is_none() {
            return Ok(());
        }
    }
    let sent = c.capture_once()?;
    for line in log_lines("capture", c.log.drain(..)) {
        output(line);
    }
    if !sent {
        // A refused first capture (Private-mode plan or guard) used to leave
        // no trace: the run exited 0 with nothing on screen (#793).
        output("first capture sent no frame".into());
    }
    match (&spoken, &a.text) {
        (Some(sound), _) => c.send_voice(sound)?,
        (None, Some(text)) => c.send_text(text)?,
        (None, None) => {}
    }
    let start = Instant::now();
    let mut outcome = wait_for_task(&mut c, Duration::from_secs(a.seconds), || start.elapsed());
    if outcome.is_ok()
        && c.watch.is_some()
        && let Some(recorder) = &mut hooks.recorder
    {
        outcome = show_job(&mut c, recorder.as_mut(), hooks.words, &mut output);
        c.said.clear(); // each was printed as it came
    }
    // Exit: let go of anything the agent still holds (the Drop does it too,
    // for error paths; this one reports what was released).
    let released = c.release_input();
    for r in &c.results {
        output(format!(
            "{} ok={} {}",
            r.cmd_id,
            r.ok,
            r.error.as_deref().unwrap_or_default()
        ));
    }
    for s in &c.said {
        output(format!("say: {s}"));
    }
    if c.stopped() {
        output("stopped: Esc pressed twice".into());
    }
    if !released.is_empty() {
        output(format!("released: {}", released.join(", ")));
    }
    // Windows Background input refusals, one hint per command (public #900).
    for hint in c.refusal_hints() {
        output(hint);
    }
    // The rest of the session log: capture refusals, brain errors,
    // confirmations and release failures (public #907, #806).
    for line in log_lines("log", c.log.drain(..)) {
        output(line);
    }
    outcome
}

/// The user shows a job: send what they do until they say it is done, then
/// what they say about the steps, until those are saved or dropped. The
/// engine ends it by itself when nothing happens for a while.
fn show_job<T: Transport>(
    c: &mut Client<T>,
    recorder: &mut dyn Recorder,
    words: fn() -> Receiver<String>,
    output: &mut dyn FnMut(String),
) -> Result<(), String> {
    recorder.start()?;
    let words = words();
    let mut watching = true;
    let mut gone = false;
    output("Watching. When you have finished, come back here and press Enter. Esc twice keeps nothing.".into());
    let result = loop {
        if let Err(e) = c.poll_user() {
            break Err(e);
        }
        if c.stopped() {
            break Ok(());
        }
        let mut sent = Ok(());
        for step in recorder.drain() {
            sent = sent.and_then(|()| c.send_watch_step(&step));
        }
        match words.try_recv() {
            Ok(line) if watching => {
                let line = line.trim();
                sent = sent.and_then(|()| c.send_text(if line.is_empty() { "done" } else { line }));
            }
            Ok(line) if about_steps(&line) => sent = sent.and_then(|()| c.send_text(line.trim())),
            Ok(_) => output("Type: save it, leave out step 2, call it NAME, or never mind.".into()),
            // Nobody can answer: what is not saved is not kept.
            Err(TryRecvError::Disconnected) if !gone && !watching => {
                gone = true;
                sent = sent.and_then(|()| c.send_text("never mind"));
            }
            Err(_) => {}
        }
        if let Err(e) = sent.and_then(|()| c.pump(Duration::from_millis(40)).map(|_| ())) {
            break Err(e);
        }
        for text in c.said.drain(..) {
            output(text);
        }
        match c.watch.as_deref() {
            None => {
                last_said(c, output);
                break Ok(());
            }
            Some("watching") => {}
            Some(_) if watching => {
                watching = false;
                recorder.stop();
            }
            Some(_) => {}
        }
    };
    recorder.stop();
    result
}

/// The engine's answer can come just after the state it is about.
fn last_said<T: Transport>(c: &mut Client<T>, output: &mut dyn FnMut(String)) {
    let end = Instant::now() + Duration::from_millis(400);
    while c.said.is_empty() && Instant::now() < end && c.pump(Duration::from_millis(50)).is_ok() {}
    for text in c.said.drain(..) {
        output(text);
    }
}

/// Session log lines for the terminal, each with `prefix`. A run whose
/// target stays hidden logs the same refusal on every capture, so repeats
/// in a row print once with a count.
pub fn log_lines(prefix: &str, log: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut runs: Vec<(String, usize)> = Vec::new();
    for line in log {
        match runs.last_mut() {
            Some((last, n)) if *last == line => *n += 1,
            _ => runs.push((line, 1)),
        }
    }
    runs.into_iter()
        .map(|(line, n)| match n {
            1 => format!("{prefix}: {line}"),
            n => format!("{prefix}: {line} (x{n})"),
        })
        .collect()
}

/// Answer the brain until the task ends. `Ok` when it is done or the user
/// pressed Esc twice (their own stop, reported as a line); an error when the
/// brain stopped it or `budget` ran out. Polls take the remaining budget, so a
/// huge `--seconds` never overflows an `Instant`.
fn wait_for_task<T: Transport>(
    c: &mut Client<T>,
    budget: Duration,
    mut elapsed: impl FnMut() -> Duration,
) -> Result<(), String> {
    let mut last_frame = Duration::ZERO;
    loop {
        let remaining = budget.saturating_sub(elapsed());
        if remaining.is_zero() {
            break;
        }
        c.poll_user()?;
        if c.stopped() {
            return Ok(());
        }
        let event = c.pump(remaining.min(Duration::from_millis(100)))?;
        if c.stopped() {
            return Ok(()); // Esc twice while a batch ran
        }
        match event {
            Some(BrainEvent::TaskUpdated(t)) => match t.state.as_str() {
                "done" => return Ok(()),
                "stopped" => return Err("task stopped".into()),
                _ => {}
            },
            // The brain refused the request before any task existed: no task
            // will ever end, so stop now with its words instead of waiting
            // out --seconds and saying "timed out".
            Some(BrainEvent::Error(e)) if REFUSED_REQUEST.contains(&e.code.as_str()) => return Err(e.message),
            _ => {}
        }
        // A read can cross both the refresh interval and the task timeout.
        let now = elapsed();
        if now >= budget {
            break;
        }
        if now.saturating_sub(last_frame) >= Duration::from_secs(1) {
            c.capture_once()?;
            last_frame = elapsed();
        }
    }
    Err(TASK_TIMEOUT.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What a test puts there, once it is started.
    struct Seen(
        Vec<crate::protocol::WatchStep>,
        std::rc::Rc<std::cell::RefCell<Vec<&'static str>>>,
    );
    impl Recorder for Seen {
        fn start(&mut self) -> Result<(), String> {
            self.1.borrow_mut().push("start");
            Ok(())
        }
        fn stop(&mut self) {
            self.1.borrow_mut().push("stop");
        }
        fn drain(&mut self) -> Vec<crate::protocol::WatchStep> {
            std::mem::take(&mut self.0)
        }
    }

    /// Typed a moment apart: Enter, something else, then "save it".
    fn typed() -> Receiver<String> {
        let (tx, rx) = channel();
        std::thread::spawn(move || {
            for line in ["", "open Notepad", "save it"] {
                std::thread::sleep(Duration::from_millis(250));
                let _ = tx.send(line.into());
            }
            std::thread::sleep(Duration::from_secs(5));
        });
        rx
    }

    /// An engine that answers "done" with the steps, and "save it" with the end. Returns what it was sent.
    fn engine_for_a_job(
        mut brain: crate::transport::MemTransport,
    ) -> std::thread::JoinHandle<Vec<(String, serde_json::Value)>> {
        use crate::protocol::{encode, ev};
        use crate::transport::Incoming;
        use serde_json::{Value, json};
        std::thread::spawn(move || {
            let mut got = Vec::new();
            let end = Instant::now() + Duration::from_secs(8);
            while Instant::now() < end {
                let Ok(Some(Incoming::Text(text))) = brain.recv(Duration::from_millis(100)) else {
                    continue;
                };
                let env: Value = serde_json::from_str(&text).unwrap();
                let kind = env["type"].as_str().unwrap().to_string();
                let said = env["data"]["text"].as_str().unwrap_or_default().to_string();
                got.push((kind, env["data"].clone()));
                let phase = match said.as_str() {
                    "done" => "review",
                    "save it" | "never mind" => "off",
                    _ => continue,
                };
                let mut send = |kind, data: Value| brain.send_text(encode(kind, Some("s"), 0.0, 1, &data)).unwrap();
                send(
                    ev::WATCH_STATE,
                    json!({"phase": phase, "steps": 1, "lines": ["click \"Send\" (button)"]}),
                );
                send(ev::SAY, json!({ "text": format!("answer to {said}") }));
                if phase == "off" {
                    break;
                }
            }
            got
        })
    }

    #[test]
    fn a_job_is_shown_then_saved_and_nothing_else_is_sent_meanwhile() {
        use crate::transport::mem_pair;
        let (transport, brain) = mem_pair();
        let engine = engine_for_a_job(brain);
        let mut c = Client::new(ClientConfig::new("test"), transport, fakes::backends(None).0);
        c.watch = Some("watching".into());
        let log = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let step = crate::protocol::WatchStep {
            kind: "click".into(),
            name: Some("Send".into()),
            ..Default::default()
        };
        let mut lines = Vec::new();
        show_job(&mut c, &mut Seen(vec![step], log.clone()), typed, &mut |l| {
            lines.push(l)
        })
        .unwrap();
        let got = engine.join().unwrap();
        let kinds: Vec<_> = got
            .iter()
            .map(|(k, d)| format!("{k} {}", d["text"].as_str().or(d["name"].as_str()).unwrap_or_default()))
            .collect();
        assert_eq!(
            kinds,
            ["watch.step Send", "input.text.append done", "input.text.append save it"],
            "\"open Notepad\" is not sent"
        );
        assert_eq!(log.borrow()[..2], ["start", "stop"]);
        let at = |t: &str| {
            lines
                .iter()
                .position(|l| l.contains(t))
                .unwrap_or_else(|| panic!("{t}: {lines:?}"))
        };
        assert!(at("press Enter") < at("answer to done") && at("answer to done") < at("answer to save it"));
        assert!(lines.iter().any(|l| l.contains("Type: save it")));
    }

    #[test]
    fn steps_nobody_can_save_are_dropped() {
        use crate::transport::mem_pair;
        fn enter_then_gone() -> Receiver<String> {
            let (tx, rx) = channel();
            let _ = tx.send(String::new());
            rx
        }
        let (transport, brain) = mem_pair();
        let engine = engine_for_a_job(brain);
        let mut c = Client::new(ClientConfig::new("test"), transport, fakes::backends(None).0);
        c.watch = Some("watching".into());
        let mut seen = Seen(Vec::new(), Default::default());
        show_job(&mut c, &mut seen, enter_then_gone, &mut |_| {}).unwrap();
        let said: Vec<_> = engine
            .join()
            .unwrap()
            .into_iter()
            .map(|(_, d)| d["text"].clone())
            .collect();
        assert_eq!(said, ["done", "never mind"]);
    }

    #[test]
    fn log_lines_prefix_each_line_and_count_repeats() {
        // public #907: a hidden Private-mode target logs one refusal per
        // capture; the exit print says it once with a count.
        let log = [
            "no frame: NoTargetWindow",
            "no frame: NoTargetWindow",
            "brain error x: y",
            "no frame: NoTargetWindow",
        ];
        assert_eq!(
            log_lines("log", log.map(String::from)),
            [
                "log: no frame: NoTargetWindow (x2)",
                "log: brain error x: y",
                "log: no frame: NoTargetWindow",
            ]
        );
        assert!(log_lines("capture", Vec::new()).is_empty());
    }

    #[test]
    fn a_session_with_an_owner_token_needs_the_brains_matching_proof() {
        use crate::protocol::{encode, ev};
        use crate::transport::{Incoming, mem_pair};
        use serde_json::{Value, json};

        let token = "k".repeat(64);
        // `answer`: what the brain puts in owner_proof for the nonce it got.
        let start = |answer: fn(&str, &str) -> Option<String>| {
            let (transport, mut brain) = mem_pair();
            let brain_token = token.clone();
            let brain_side = std::thread::spawn(move || {
                let Ok(Some(Incoming::Text(create))) = brain.recv(Duration::from_secs(5)) else {
                    panic!("no session.create");
                };
                let create: Value = serde_json::from_str(&create).unwrap();
                let data = &create["data"];
                let nonce = data["owner_nonce"].as_str().unwrap().to_string();
                assert_eq!(nonce.len(), 64);
                assert_eq!(
                    data["owner_proof"].as_str().unwrap(),
                    owner::proof(&brain_token, owner::Role::App, &nonce),
                    "the client proves the token, never sends it"
                );
                assert!(!create.to_string().contains(&brain_token));
                let mut created = json!({"session": "s_1", "brain": "test"});
                if let Some(p) = answer(&brain_token, &nonce) {
                    created["owner_proof"] = p.into();
                }
                brain
                    .send_text(encode(ev::SESSION_CREATED, Some("s_1"), 0.0, 1, &created))
                    .unwrap();
            });
            let mut cfg = ClientConfig::new("test");
            cfg.owner_token = Some(token.clone());
            let mut c = Client::new(cfg, transport, fakes::backends(None).0);
            let result = c.start(Duration::from_secs(5)).map(|_| ());
            brain_side.join().unwrap();
            result
        };
        assert_eq!(start(|t, n| Some(owner::proof(t, owner::Role::Brain, n))), Ok(()));
        let not_ours = Err(crate::session::NOT_OURS.to_string());
        assert_eq!(start(|_, _| None), not_ours, "a brain without the token");
        // The app's proof sent back (a replay) is not the brain's.
        assert_eq!(start(|t, n| Some(owner::proof(t, owner::Role::App, n))), not_ours);
    }

    #[test]
    fn nothing_the_brain_sends_before_its_proof_is_acted_on() {
        use crate::protocol::{encode, ev};
        use crate::transport::{Incoming, mem_pair};
        use serde_json::{Value, json};

        let token = "k".repeat(64);
        let (transport, mut brain) = mem_pair();
        let brain_token = token.clone();
        let brain_side = std::thread::spawn(move || {
            let Ok(Some(Incoming::Text(create))) = brain.recv(Duration::from_secs(5)) else {
                panic!("no session.create");
            };
            let create: Value = serde_json::from_str(&create).unwrap();
            let nonce = create["data"]["owner_nonce"].as_str().unwrap().to_string();
            // Before session.created: a click, an element query and a
            // confirmation. A brain that is not ours must not get any of them run.
            let click = json!({"cmds": [{"cmd_id": "c_1", "line": "click 10 10", "mode": "background"}]});
            brain
                .send_text(encode(ev::COMMANDS, Some("s_1"), 0.0, 1, &click))
                .unwrap();
            let query = json!({"query_id": "q_1"});
            brain
                .send_text(encode(ev::AX_QUERY, Some("s_1"), 0.0, 2, &query))
                .unwrap();
            let confirm = json!({"confirm_id": "k_1", "summary": "send it", "countdown_s": 5.0});
            brain
                .send_text(encode(ev::CONFIRM_REQUEST, Some("s_1"), 0.0, 3, &confirm))
                .unwrap();
            let proof = owner::proof(&brain_token, owner::Role::Brain, &nonce);
            let created = json!({"session": "s_1", "brain": "test", "owner_proof": proof});
            brain
                .send_text(encode(ev::SESSION_CREATED, Some("s_1"), 0.0, 4, &created))
                .unwrap();
            // Everything the client sent after its session.create.
            let mut sent = Vec::new();
            while let Ok(Some(Incoming::Text(t))) = brain.recv(Duration::from_millis(300)) {
                sent.push(t);
            }
            sent
        });
        let (backends, h) = fakes::backends(Some(FAKE_TARGET));
        let mut cfg = ClientConfig::new("test");
        cfg.owner_token = Some(token);
        cfg.mode = Mode::Background;
        cfg.confirm = crate::safety::ConfirmPolicy::Approve;
        let mut c = Client::new(cfg, transport, backends);
        let created = c.start(Duration::from_secs(5)).unwrap();
        assert_eq!(created.session, "s_1");
        drop(c);
        let sent = brain_side.join().unwrap();
        assert!(sent.is_empty(), "nothing went back to the brain: {sent:?}");
        assert!(h.posted.borrow().is_empty(), "no input was posted");
        assert!(h.ax_reads.borrow().is_empty(), "no element table was read");
    }

    #[test]
    fn a_brain_that_serves_another_handsfree_is_named_plainly() {
        use crate::session::ANOTHER_HANDSFREE;
        assert_eq!(exit_code(Err(ANOTHER_HANDSFREE.into())), ANOTHER_HANDSFREE_EXIT);
        assert_eq!(exit_code(Err("cannot reach the brain: refused".into())), 1);
    }

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    /// What a stub brain received: frames, and the kinds of text messages.
    struct Received {
        frames: usize,
        kinds: Vec<String>,
    }

    /// A WebSocket brain on a free loopback port that answers
    /// `session.created` with `created` and ends any task at once.
    fn stub_brain(created: serde_json::Value) -> (String, std::thread::JoinHandle<Received>) {
        use crate::protocol::{encode, ev};
        use tungstenite::Message;

        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("ws://{}/v1/session", listener.local_addr().unwrap());
        let handle = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            stream.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            let mut got = Received {
                frames: 0,
                kinds: Vec::new(),
            };
            while let Ok(msg) = ws.read() {
                match msg {
                    Message::Binary(_) => got.frames += 1,
                    Message::Text(text) => {
                        let v: serde_json::Value = serde_json::from_str(&text).unwrap();
                        let kind = v["type"].as_str().unwrap_or_default().to_string();
                        let reply = match kind.as_str() {
                            ev::SESSION_CREATE => Some(encode(ev::SESSION_CREATED, Some("s_1"), 0.0, 1, &created)),
                            ev::INPUT_TEXT_APPEND => {
                                let task = serde_json::json!({"task_id": 1, "state": "done", "title": "t"});
                                Some(encode(ev::TASK_UPDATED, Some("s_1"), 1.0, 2, &task))
                            }
                            _ => None,
                        };
                        got.kinds.push(kind);
                        if let Some(reply) = reply {
                            ws.send(Message::text(reply)).unwrap();
                        }
                    }
                    Message::Close(_) => break,
                    _ => {}
                }
            }
            got
        });
        (url, handle)
    }

    fn anthropic_brain() -> serde_json::Value {
        serde_json::json!({
            "session": "s_1", "brain": "handsfree/0.2",
            "provider": "anthropic:claude-sonnet-5", "decider": "local", "stt": "off", "voice_local": false
        })
    }

    /// The hooks of a real run, with a consent gate that answers `answers`
    /// in order and records each question.
    fn real_hooks(
        path: &std::path::Path,
        answers: &[Option<&str>],
    ) -> (RunHooks, std::rc::Rc<std::cell::RefCell<Vec<String>>>) {
        let asked = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let log = asked.clone();
        let mut answers: Vec<Option<String>> = answers.iter().rev().map(|a| a.map(String::from)).collect();
        let gate = consent::Gate::new(
            Some(path.to_path_buf()),
            false,
            Box::new(move |q: &str| {
                log.borrow_mut().push(q.to_string());
                answers.pop().flatten()
            }),
        );
        let hooks = RunHooks {
            consent: Some(gate),
            ..RunHooks::fake()
        };
        (hooks, asked)
    }

    fn consent_file(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("handsfree-runner-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        dir.join(consent::FILE)
    }

    #[test]
    fn a_bare_launch_connects_and_sends_no_frame() {
        // The Linux menu entry runs `handsfree` with no arguments: it used to
        // send one full-screen frame before looking at --text.
        let (url, brain) = stub_brain(anthropic_brain());
        let a = parse_args(&s(&["--brain", &url])).unwrap();
        let path = consent_file("bare");
        let (hooks, asked) = real_hooks(&path, &[]);
        let mut out = Vec::new();
        run_with_output("test", &a, fakes::backends(None).0, hooks, |l| out.push(l)).unwrap();
        let got = brain.join().unwrap();
        assert_eq!(got.frames, 0, "{out:?}");
        assert_eq!(got.kinds, [crate::protocol::ev::SESSION_CREATE]);
        assert!(
            out.iter().any(|l| l.starts_with("connected, no screen sent")),
            "{out:?}"
        );
        assert!(asked.borrow().is_empty(), "nothing to consent to");
    }

    #[test]
    fn a_real_run_names_the_recipients_and_waits_for_a_yes_before_the_first_frame() {
        let path = consent_file("ask");
        let args = |url: &str| parse_args(&s(&["--brain", url, "--text", "hi", "--seconds", "5"])).unwrap();

        // No one answers (no terminal): no frame, no request.
        let (url, brain) = stub_brain(anthropic_brain());
        let (hooks, asked) = real_hooks(&path, &[None]);
        let err = run_with_output("test", &args(&url), fakes::backends(None).0, hooks, |_| {}).unwrap_err();
        let got = brain.join().unwrap();
        assert!(err.starts_with("no screen sent"), "{err}");
        assert_eq!(got.frames, 0);
        assert_eq!(got.kinds, [crate::protocol::ev::SESSION_CREATE]);
        assert!(asked.borrow()[0].contains("to Anthropic"), "{:?}", asked.borrow());
        assert!(!path.exists());

        // Enter: the frame and the request go out, and the yes is kept.
        let (url, brain) = stub_brain(anthropic_brain());
        let (hooks, _) = real_hooks(&path, &[Some("\n")]);
        let mut out = Vec::new();
        run_with_output("test", &args(&url), fakes::backends(None).0, hooks, |l| out.push(l)).unwrap();
        let got = brain.join().unwrap();
        assert!(got.frames >= 1, "{out:?}");
        assert!(out.contains(&"consent: accepted for Anthropic".to_string()), "{out:?}");

        // The same recipients on the next run: no question.
        let (url, brain) = stub_brain(anthropic_brain());
        let (hooks, asked) = real_hooks(&path, &[]);
        run_with_output("test", &args(&url), fakes::backends(None).0, hooks, |_| {}).unwrap();
        assert!(brain.join().unwrap().frames >= 1);
        assert!(asked.borrow().is_empty());

        // A hosted safety check adds OpenAI: ask again before any frame.
        let mut more = anthropic_brain();
        more["decider"] = "openai:gpt-6-luna".into();
        let (url, brain) = stub_brain(more);
        let (hooks, asked) = real_hooks(&path, &[Some("n\n")]);
        let err = run_with_output("test", &args(&url), fakes::backends(None).0, hooks, |_| {}).unwrap_err();
        assert_eq!(err, "no screen sent: you did not accept");
        assert_eq!(brain.join().unwrap().frames, 0);
        assert!(asked.borrow()[0].contains("OpenAI is new"), "{:?}", asked.borrow());
        let _ = std::fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn yes_is_a_flag() {
        assert!(parse_args(&s(&["--yes"])).unwrap().yes);
        assert!(!parse_args(&s(&[])).unwrap().yes);
    }

    #[test]
    fn a_refused_request_ends_at_once_with_the_brains_words() {
        use crate::protocol::{encode, ev};
        use crate::transport::mem_pair;
        use serde_json::json;

        let cases = [
            (
                "handsfree-windows/0.2",
                "missing_key",
                "No key for OpenRouter. Run setx OPENROUTER_API_KEY <your key> in a terminal, then start Handsfree again.",
            ),
            (
                "handsfree-linux/0.2",
                "missing_key",
                "No key for OpenRouter. Run export OPENROUTER_API_KEY=<your key>, then start Handsfree from that terminal.",
            ),
            (
                "handsfree-linux/0.2",
                "dry_run_only",
                "The demo model only runs in dry run.",
            ),
        ];
        for (client, code, message) in cases {
            let (transport, mut brain) = mem_pair();
            let mut c = Client::new(ClientConfig::new(client), transport, fakes::backends(None).0);
            let created = json!({"session": "s_1", "brain": "test"});
            brain
                .send_text(encode(ev::SESSION_CREATED, Some("s_1"), 0.0, 1, &created))
                .unwrap();
            c.start(Duration::from_secs(1)).unwrap();
            let error = json!({"code": code, "message": message});
            brain.send_text(encode(ev::ERROR, Some("s_1"), 1.0, 2, &error)).unwrap();
            // The clock stands still for a few reads: without the fix the
            // loop waits out the whole budget and says "timed out".
            let budget = Duration::from_secs(30);
            let mut clock = [0, 0, 0, 0].into_iter().map(Duration::from_secs);
            let outcome = wait_for_task(&mut c, budget, || clock.next().unwrap_or(budget));
            assert_eq!(outcome, Err(message.to_string()), "{client} {code}");
        }
    }

    #[test]
    fn refresh_only_while_the_task_is_pending() {
        use crate::protocol::{encode, ev};
        use crate::transport::mem_pair;
        use serde_json::json;

        let check = |states: &[&str], seconds, expected, frames| {
            let (transport, mut brain) = mem_pair();
            let (backends, h) = fakes::backends(Some(FAKE_TARGET));
            let mut cfg = ClientConfig::new("test");
            cfg.scope = CaptureScope::Private {
                display: 1,
                binding: FAKE_TARGET,
                name: "Fixture".into(),
            };
            let mut c = Client::new(cfg, transport, backends);
            let created = json!({"session": "s_1", "brain": "test"});
            brain
                .send_text(encode(ev::SESSION_CREATED, Some("s_1"), 0.0, 1, &created))
                .unwrap();
            c.start(Duration::from_secs(1)).unwrap();
            c.capture_once().unwrap();
            for (i, state) in states.iter().enumerate() {
                let task = json!({"task_id": 1, "state": state, "title": "test"});
                brain
                    .send_text(encode(ev::TASK_UPDATED, Some("s_1"), 1.0, i as u64 + 2, &task))
                    .unwrap();
            }
            // The first read reaches the one-second refresh boundary.
            let budget = Duration::from_secs(seconds);
            let mut clock = [0, 1, 1, 1].into_iter().map(Duration::from_secs);
            let outcome = wait_for_task(&mut c, budget, || clock.next().unwrap_or(budget));
            assert_eq!(outcome, expected);
            assert_eq!(*h.grabs.borrow(), frames);
            assert_eq!(h.ax_reads.borrow().len(), frames as usize);
        };
        check(&["done"], u64::MAX, Ok(()), 1);
        check(&["stopped"], 2, Err("task stopped".into()), 1);
        check(&["active"], 1, Err(TASK_TIMEOUT.into()), 1);
        check(&["active", "done"], 2, Ok(()), 2);
    }

    #[test]
    fn dry_run_is_the_default_and_drive_needs_something_to_do() {
        let a = parse_args(&s(&["--fake", "--text", "hi"])).unwrap();
        assert_eq!(
            (a.mode, a.fake, a.brain.as_str()),
            (Mode::DryRun, true, DEFAULT_BRAIN_URL)
        );
        assert!(parse_args(&s(&["--text", "  "])).is_err());
        assert!(parse_args(&s(&["--mode", "drive"])).is_err());
        assert!(parse_args(&s(&["--mode", "drive", "--text", "hi"])).is_ok());
        assert!(parse_args(&s(&["--mode", "drive", "--live"])).unwrap().live);
        assert!(parse_args(&s(&["--live", "--text", "hi"])).is_err());
        assert!(
            parse_args(&s(&["--mode", "background"]))
                .unwrap_err()
                .contains("--private"),
            "full screen binds no app, so background could never act"
        );
        for mode in ["dry-run", "guide"] {
            assert!(parse_args(&s(&["--mode", mode])).is_ok(), "{mode} needs no --private");
        }
        assert!(parse_args(&s(&["--mode"])).is_err());
        assert!(parse_args(&s(&["--bogus"])).is_err());
        assert_eq!(
            parse_args(&s(&["--mode", "background", "--private", "FixtureApp"]))
                .unwrap()
                .private
                .as_deref(),
            Some("FixtureApp")
        );
    }
}
