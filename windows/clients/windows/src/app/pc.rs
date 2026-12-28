//! What the app core needs of this PC (`core::app::Platform`). All of it runs
//! on the session's thread.

use std::rc::Rc;
use std::time::Duration;

use handsfree_client_core::app::{Engine, News, Platform, Seams, State};
use handsfree_client_core::demonstration::Recorder;
use handsfree_client_core::draw::Canvas;
use handsfree_client_core::privacy::TargetBinding;
use handsfree_client_core::protocol::{DEFAULT_BRAIN_URL, Mode};
use handsfree_client_core::session::{Confirm, UserMonitor};
use handsfree_client_core::transport::{Transport, WsTransport};
use handsfree_client_core::voice::Microphone;

use super::host::{self, Note};
use super::{ink, sound, system};
use crate::brain::{self, StartedBrain};
use crate::win::{self, mic::WinMicrophone, monitor};

pub struct Pc {
    /// Esc twice, and the user taking over.
    monitor: Rc<monitor::Monitor>,
    engine: Option<(StartedBrain, String, Option<String>)>,
    voice: sound::Voice,
}

impl Pc {
    pub fn new() -> Result<Pc, String> {
        // Which apps are here, for the engine: it matches what people call them.
        std::thread::spawn(|| win::apps::keep_list(&host::apps_file()));
        Ok(Pc {
            monitor: Rc::new(monitor::Monitor::start()?),
            engine: None,
            voice: sound::Voice::default(),
        })
    }
}

impl Platform for Pc {
    fn engine(&mut self, env: &[(String, String)]) -> Result<Engine, String> {
        if let Some((started, url, token)) = &mut self.engine {
            if started.exited().is_none() {
                return Ok(Engine {
                    url: url.clone(),
                    token: token.clone(),
                });
            }
            self.engine = None;
        }
        let exe = std::env::current_exe().map_err(|e| e.to_string())?;
        let mut env = env.to_vec();
        env.push(("HANDSFREE_APPS_FILE".into(), host::apps_file().display().to_string()));
        let up = brain::ensure_for_app(DEFAULT_BRAIN_URL, &exe, brain::START_WAIT, &env)?;
        let engine = Engine {
            url: up.url.clone(),
            token: up.owner_token.clone(),
        };
        if let Some(started) = up.started {
            self.engine = Some((started, up.url, up.owner_token));
        }
        Ok(engine)
    }

    fn stop_engine(&mut self) {
        self.engine = None;
    }

    fn connect(&mut self, url: &str) -> Result<Box<dyn Transport>, String> {
        Ok(Box::new(WsTransport::connect(url, Duration::from_secs(5))?))
    }

    fn seams(&mut self, share: Option<&str>, mode: Mode) -> Result<Seams, String> {
        let target = share.map(win::find_target).transpose()?;
        Ok(Seams {
            backends: win::app_backends(target, mode == Mode::Background)?,
            target,
        })
    }

    fn user_monitor(&mut self) -> UserMonitor {
        let monitor = self.monitor.clone();
        Box::new(move || monitor.drain())
    }

    fn microphone(&mut self, id: &str) -> Box<dyn Microphone> {
        Box::new(WinMicrophone::with_id(id))
    }

    fn playback(&mut self) -> Option<Box<dyn Microphone>> {
        Some(Box::new(WinMicrophone::playback()))
    }

    fn canvas(&mut self) -> Option<Box<dyn Canvas>> {
        Some(Box::new(ink::Pad::default()))
    }

    fn recorder(&mut self, target: Option<TargetBinding>) -> Option<Box<dyn Recorder>> {
        Some(Box::new(win::watch::WinRecorder::new(target)))
    }

    fn confirm(&mut self) -> Confirm {
        Box::new(win::ask::confirm)
    }

    fn ask(&mut self, question: &str) -> bool {
        win::ask::question(question)
    }

    fn sees_user(&mut self) -> bool {
        !matches!(monitor::user_input_count(), 0 | u64::MAX)
    }

    fn speak(&mut self, text: &str) {
        self.voice.say(text);
    }

    fn hush(&mut self) {
        self.voice.hush();
    }

    fn speaking(&mut self) -> bool {
        self.voice.speaking()
    }

    fn secret(&mut self, name: &str) -> Option<String> {
        system::secret(name)
    }

    fn set_secret(&mut self, name: &str, value: &str) -> Result<(), String> {
        system::set_secret(name, value)
    }

    fn show(&mut self, state: &State) {
        host::tell(Note::State(Box::new(state.clone())));
    }

    fn news(&mut self, news: &News) {
        host::tell(match news {
            News::Aside => Note::Aside,
            News::Pick { screen } => Note::Pick(*screen),
            _ => Note::News(serde_json::json!({ "news": news }).to_string()),
        });
    }
}
