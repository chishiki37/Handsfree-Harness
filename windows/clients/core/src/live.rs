//! Live: one connection that stays open. The microphone and the screen go to
//! the engine until the user stops it, and what the engine asks for is done
//! meanwhile. There is no window: lines typed in the terminal mute, unmute,
//! ask or stop.
//!
//! The sound passes `voice::Gate` first, so only a voice near enough leaves
//! this process; muted, the microphone is closed.

use std::sync::mpsc::{Receiver, TryRecvError};
use std::time::{Duration, Instant};

use crate::protocol::Mode;
use crate::session::Client;
use crate::transport::Transport;
use crate::voice::{Gate, Microphone, Reach};

/// The Live model the engine is asked for, as the engine's own default is.
pub const MODEL_ENV: &str = "HANDSFREE_LIVE_PROVIDER";
const DEFAULT_MODEL: &str = "gemini-live:gemini-live-1";
/// A Live model may take a while to answer the first time.
const START_WAIT: Duration = Duration::from_secs(45);
/// Pictures a second, whatever the model says it can take.
const MOST_FPS: f64 = 2.0;
const LISTEN: Duration = Duration::from_millis(15);

pub const HOW: &str = "Live is on: just talk. Press Enter to mute or unmute. Or type a request, \"new topic\", or \"stop\". \
     Esc twice stops everything.";

/// The Live model: the one named in the environment, else the engine's default.
pub fn model(env: Option<String>) -> String {
    env.map(|m| m.trim().to_string())
        .filter(|m| !m.is_empty())
        .unwrap_or_else(|| DEFAULT_MODEL.into())
}

struct Show {
    /// What the user is heard to say, while it is not final yet.
    heard: String,
    last: String,
    results: usize,
}

impl Show {
    fn line(&mut self, line: String, output: &mut dyn FnMut(String)) {
        if line != self.last {
            output(line.clone());
            self.last = line;
        }
    }

    fn heard(&mut self, output: &mut dyn FnMut(String)) {
        let text = std::mem::take(&mut self.heard);
        if !text.trim().is_empty() {
            self.line(format!("You: {}", text.trim()), output);
        }
    }

    /// Everything that came in since the last call.
    fn news<T: Transport>(&mut self, c: &mut Client<T>, output: &mut dyn FnMut(String)) {
        for t in std::mem::take(&mut c.transcripts) {
            let done = t.is_final == Some(true);
            if t.role == "user" {
                self.heard = t.text;
                if done {
                    self.heard(output);
                }
            } else if done && !t.text.trim().is_empty() {
                self.heard(output);
                self.line(format!("Handsfree: {}", t.text.trim()), output);
            }
        }
        for text in std::mem::take(&mut c.said) {
            self.heard(output);
            self.line(format!("Handsfree: {}", text.trim()), output);
        }
        for r in &c.results[self.results..] {
            if let Some(error) = &r.error {
                output(format!("{} not done: {error}", r.cmd_id));
            } else if c.cfg.mode == Mode::DryRun
                && let Some(planned) = r.observed.as_ref().and_then(|o| o["planned"].as_array())
            {
                let planned: Vec<&str> = planned.iter().filter_map(|p| p.as_str()).collect();
                output(format!("{} would do: {}", r.cmd_id, planned.join(", ")));
            }
        }
        self.results = c.results.len();
        for line in std::mem::take(&mut c.log) {
            self.line(format!("log: {line}"), output);
        }
    }
}

enum Typed {
    Mute,
    Stop,
    Fresh,
    Ask(String),
}

fn typed(line: &str) -> Typed {
    let line = line.trim();
    match line.to_lowercase().trim_end_matches(['.', '!']) {
        "" | "mute" | "unmute" => Typed::Mute,
        "stop" | "quit" | "exit" | "live off" | "turn off live" => Typed::Stop,
        "new topic" => Typed::Fresh,
        _ => Typed::Ask(line.to_string()),
    }
}

/// Turn Live on and stay until the user stops it. The microphone is closed
/// again however this ends.
pub fn run<T: Transport>(
    c: &mut Client<T>,
    mic: &mut dyn Microphone,
    reach: Reach,
    model: &str,
    words: fn() -> Receiver<String>,
    output: &mut dyn FnMut(String),
) -> Result<(), String> {
    output(format!("Starting Live with {model}..."));
    c.start_live(model)?;
    let end = Instant::now() + START_WAIT;
    while c.live.is_none() {
        c.poll_user()?;
        if c.stopped() {
            return Ok(());
        }
        if Instant::now() >= end {
            return Err("Live did not start: the engine did not answer in time".into());
        }
        c.pump(Duration::from_millis(100))?;
    }
    if !c.live_on() {
        return Err(format!(
            "Live did not start: {}",
            c.live_error().unwrap_or("the engine gave no reason")
        ));
    }
    let result = stay(c, mic, reach, words, output);
    mic.stop();
    if result.is_ok() && !c.stopped() && c.live_on() {
        c.stop_live()?;
    }
    output("Live is off. The microphone is closed.".into());
    result
}

fn stay<T: Transport>(
    c: &mut Client<T>,
    mic: &mut dyn Microphone,
    reach: Reach,
    words: fn() -> Receiver<String>,
    output: &mut dyn FnMut(String),
) -> Result<(), String> {
    let fps = c.live.as_ref().and_then(|l| l.fps).unwrap_or(1.0).clamp(0.1, MOST_FPS);
    let gap = Duration::from_secs_f64(1.0 / fps);
    let mut show = Show {
        heard: String::new(),
        last: String::new(),
        results: c.results.len(),
    };
    let mut gate = Gate::new(reach);
    let mut muted = false;
    let mut last_frame: Option<Instant> = None;
    mic.start()?;
    output(HOW.into());
    let words = words();
    let mut nobody_types = false;
    loop {
        c.poll_user()?;
        let mut mute = None;
        match words.try_recv() {
            _ if nobody_types => {}
            Ok(line) => match typed(&line) {
                Typed::Mute => mute = Some(!muted),
                Typed::Stop => return Ok(()),
                Typed::Fresh => c.fresh_topic()?,
                Typed::Ask(text) => {
                    picture(c, &mut last_frame); // also while muted: the question is about the screen
                    c.send_text(&text)?;
                }
            },
            // Without a terminal, Esc twice still stops it.
            Err(TryRecvError::Disconnected) => nobody_types = true,
            Err(TryRecvError::Empty) => {}
        }
        // Said out loud: "mute", "listen again", "turn Live off".
        match c.live_switch.take().as_deref() {
            Some("mute") => mute = Some(true),
            Some("on") => mute = Some(false),
            Some("off") => return Ok(()),
            _ => {}
        }
        if let Some(to) = mute.filter(|to| *to != muted) {
            muted = to;
            if muted {
                mic.stop();
            } else {
                gate = Gate::new(reach);
                mic.start()?;
            }
            c.mute_live(muted)?;
            output(if muted {
                "Muted: the microphone is closed. Press Enter to unmute.".into()
            } else {
                "Unmuted: it hears you again.".into()
            });
        }
        if !muted {
            let sound = mic.read()?;
            let passed = gate.pass(&sound);
            if !passed.is_empty() {
                c.send_sound(&passed)?;
            }
        }
        // Muted and at rest, no picture leaves either.
        if (!muted || c.working()) && last_frame.is_none_or(|t| t.elapsed() >= gap) {
            picture(c, &mut last_frame);
        }
        c.pump(LISTEN)?;
        show.news(c, output);
        if c.stopped() {
            output("stopped: Esc pressed twice".into());
            return Ok(());
        }
        if !c.live_on() {
            return match c.live_error() {
                Some(why) => Err(format!("Live ended: {why}")),
                None => Ok(()),
            };
        }
    }
}

/// One screen that cannot be read (a locked PC, a closing window) does not end
/// Live; a lost connection shows at the next read.
fn picture<T: Transport>(c: &mut Client<T>, last: &mut Option<Instant>) {
    if let Err(e) = c.capture_once() {
        c.log.push(format!("no frame: {e}"));
    }
    *last = Some(Instant::now());
}
