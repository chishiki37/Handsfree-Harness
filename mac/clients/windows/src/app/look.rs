//! What the bar says and where its parts are, as numbers. The rules are the
//! Mac bar's (HandsfreeClient/UI/StatusBox.swift): what it is doing, Stop
//! while there is something to stop, the microphone, and Home.

use handsfree_client_core::app::{Cmd, State};
use serde_json::json;

pub const HEIGHT: f32 = 34.0;
pub const WIDTH: f32 = 280.0;
pub const TYPING: f32 = 460.0;
pub const CAPTION: f32 = 388.0;
const BUTTON: f32 = 24.0;
const GAP: f32 = 7.0;
const RIGHT: f32 = 5.0;
/// Where the words begin.
pub const TEXT: f32 = 31.0;

pub type Color = u32; // ARGB

/// The Mac app's colours, light and dark.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Palette {
    pub surface: Color,
    pub ink: Color,
    pub ink2: Color,
    pub ink3: Color,
    pub edge: Color,
    pub soft: Color,
    pub canopy: Color,
    pub canopy_soft: Color,
    pub hold: Color,
    pub cutaway: Color,
    pub cutaway_soft: Color,
}

pub const LIGHT: Palette = Palette {
    surface: 0xF7FFFFFF,
    ink: 0xFF1A1A1A,
    ink2: 0xFF666666,
    ink3: 0xFF8F8F8F,
    edge: 0x2915171C,
    soft: 0x141A1A1A,
    canopy: 0xFF3B7DED,
    canopy_soft: 0x293B7DED,
    hold: 0xFFF2A600,
    cutaway: 0xFFE3365A,
    cutaway_soft: 0x24E3365A,
};

pub const DARK: Palette = Palette {
    surface: 0xF7262626,
    ink: 0xFFF2F2F2,
    ink2: 0xFFA8A8A8,
    ink3: 0xFF7A7A7A,
    edge: 0x33FFFFFF,
    soft: 0x1FF2F2F2,
    canopy: 0xFF5B95F5,
    canopy_soft: 0x385B95F5,
    hold: 0xFFFFBB2E,
    cutaway: 0xFFFF5577,
    cutaway_soft: 0x2EFF5577,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Icon {
    Stop,
    Mic,
    MicOff,
    Up,
    House,
    Check,
    Cross,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Button {
    pub icon: Icon,
    pub tip: String,
    pub on: bool,
    pub warn: bool,
    /// Something new behind it.
    pub badge: bool,
    pub does: Does,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Does {
    Send(Cmd),
    Home,
    /// Start typing, or send what is typed.
    Type,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Bar {
    pub text: String,
    /// The text says what it could do, not what it does.
    pub quiet: bool,
    pub dot: Color,
    /// It grows with the voice.
    pub pulse: bool,
    /// Three dots that take turns.
    pub busy: bool,
    pub can_type: bool,
    pub tip: String,
    pub buttons: Vec<Button>,
    /// Why it cannot be closed now, or what closing does.
    pub close: String,
}

fn cmd(v: serde_json::Value) -> Does {
    Does::Send(serde_json::from_value(v).expect("a command of the app"))
}

fn with(text: &str, keys: &str) -> String {
    if keys.is_empty() {
        text.into()
    } else {
        format!("{text}  {keys}")
    }
}

pub fn bar(s: &State, p: &Palette) -> Bar {
    let keys = |n: &str| {
        let all = s.settings.as_ref().map(|s| &s.shortcuts);
        all.and_then(|m| m.get(n)).cloned().unwrap_or_default()
    };
    let notes = s.meeting.phase == "recording";
    let busy = matches!(s.doing.as_str(), "thinking" | "working");
    let can_stop = busy || s.doing == "waiting";
    let standing = if notes {
        Some("Taking notes")
    } else if s.live.on {
        Some(if s.live.muted {
            "Live is on, muted"
        } else {
            "Live is on"
        })
    } else {
        None
    };
    let resting = matches!(s.doing.as_str(), "idle" | "") || (s.doing == "listening" && !s.talking);
    let (text, quiet) = match (s.watch.as_str(), s.status.as_str()) {
        ("watching", _) => ("Watching you do it".to_string(), false),
        ("review", _) => ("Save these steps?".into(), false),
        _ if s.doing == "error" => (s.text.clone(), false),
        _ if !resting => (s.text.clone(), false),
        (_, "connecting") => ("Starting".into(), false),
        (_, "failed") => ("Not connected".into(), false),
        _ if !s.needed.is_empty() => ("Set it up on Home".into(), false),
        _ => match standing {
            Some(t) => (t.into(), false),
            None => ("Type a command".into(), true),
        },
    };
    let dot = if notes || !s.watch.is_empty() || s.doing == "error" || s.status == "failed" {
        p.cutaway
    } else if s.doing == "waiting" || s.status == "connecting" {
        p.hold
    } else if s.talking || busy || (s.live.on && !s.live.muted) {
        p.canopy
    } else {
        (p.ink & 0x00FF_FFFF) | 0x5900_0000
    };
    let mut buttons = Vec::new();
    let button = |icon, tip: String, does| Button {
        icon,
        tip,
        on: false,
        warn: false,
        badge: false,
        does,
    };
    if !s.watch.is_empty() {
        let review = s.watch == "review";
        let (yes, tip) = if review {
            ("save it", "Save these steps as a skill")
        } else {
            ("done", "Done: show me what you saw")
        };
        buttons.push(Button {
            on: true,
            ..button(Icon::Check, tip.into(), cmd(json!({"do": "ask", "text": yes})))
        });
        let no = cmd(json!({"do": "ask", "text": "never mind"}));
        buttons.push(button(Icon::Cross, "Never mind: keep nothing".into(), no));
    } else {
        if can_stop {
            let tip = "Stop what it is doing  (or press Esc twice)";
            buttons.push(button(Icon::Stop, tip.into(), cmd(json!({"do": "stop"}))));
        }
        buttons.push(if s.live.on {
            Button {
                on: !s.live.muted,
                warn: s.live.muted,
                ..if s.live.muted {
                    let tip = with("Unmute, so it hears you again", &keys("mute"));
                    button(Icon::MicOff, tip, cmd(json!({"do": "mute", "on": false})))
                } else {
                    let tip = with("Mute, so it stops listening", &keys("mute"));
                    button(Icon::Mic, tip, cmd(json!({"do": "mute", "on": true})))
                }
            }
        } else if s.talking {
            Button {
                on: true,
                ..button(
                    Icon::Up,
                    "Send what you said".into(),
                    cmd(json!({"do": "talk", "on": false})),
                )
            }
        } else {
            let hold = keys("talk");
            let tip = if hold.is_empty() {
                "Talk, then click again to send".to_string()
            } else {
                format!("Talk, then click again to send  (or hold {hold})")
            };
            button(Icon::Mic, tip, cmd(json!({"do": "talk", "on": true})))
        });
        let home = if s.missed {
            "Open Home. Turn captions on there to see the reply you missed"
        } else {
            "Open Home: the other options are there"
        };
        buttons.push(Button {
            badge: s.missed,
            ..button(Icon::House, with(home, &keys("open")), Does::Home)
        });
    }
    let can_type = !notes && !s.talking && !can_stop && s.watch != "watching";
    Bar {
        text,
        quiet,
        dot,
        pulse: s.talking || (s.live.on && !s.live.muted),
        busy,
        can_type,
        tip: if s.status == "failed" && !s.note.is_empty() {
            s.note.chars().take(300).collect() // why
        } else if s.doing == "error" {
            s.text.chars().take(300).collect() // all of it: the bar may cut it
        } else if !can_type {
            String::new()
        } else if s.live.on {
            "Type a command, then press Enter. Turn Live off on Home".into()
        } else {
            "Type a command, then press Enter".into()
        },
        buttons,
        close: if notes {
            String::new()
        } else if s.live.on {
            "Close, and turn Live off".into()
        } else if can_stop || s.talking {
            "Close, and stop what it is doing".into()
        } else {
            "Close. Show the bar on Home brings it back".into()
        },
    }
}

/// x, y, w, h.
pub type Rect = [f32; 4];

/// Where button `i` of `n` is, in a bar this wide.
pub fn button_rect(i: usize, n: usize, width: f32) -> Rect {
    let from_right = (n - 1 - i) as f32;
    let x = width - RIGHT - BUTTON - from_right * (BUTTON + GAP);
    [x, (HEIGHT - BUTTON) / 2.0, BUTTON, BUTTON]
}

/// Where the close button is, over the dot.
pub const CLOSE: Rect = [6.0, 6.0, 22.0, 22.0];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Hit {
    Button(usize),
    Close,
    Text,
    Nothing,
}

pub fn hit(b: &Bar, width: f32, x: f32, y: f32) -> Hit {
    let inside = |r: Rect| x >= r[0] && x < r[0] + r[2] && y >= r[1] && y < r[1] + r[3];
    if !(0.0..HEIGHT).contains(&y) || !(0.0..width).contains(&x) {
        return Hit::Nothing;
    }
    if let Some(i) = (0..b.buttons.len()).find(|i| inside(button_rect(*i, b.buttons.len(), width))) {
        return Hit::Button(i);
    }
    if !b.close.is_empty() && inside(CLOSE) {
        return Hit::Close;
    }
    Hit::Text
}

/// The bar on its screen: `at` is the middle of its top edge, kept so that
/// all of it can be seen. Everything in pixels.
pub fn place(at: Option<[i32; 2]>, work: [i32; 4], size: (i32, i32), gap: i32) -> [i32; 2] {
    let [left, top, right, bottom] = work;
    let [cx, y] = at.unwrap_or([(left + right) / 2, top + gap]);
    let x = (cx - size.0 / 2).clamp(left, (right - size.0).max(left));
    [x, y.clamp(top, (bottom - size.1).max(top))]
}

/// Under the bar, or over it when there is no room below.
pub fn under(bar: [i32; 2], bar_size: (i32, i32), size: (i32, i32), work: [i32; 4], gap: i32) -> [i32; 2] {
    let x = (bar[0] + bar_size.0 / 2 - size.0 / 2).clamp(work[0], (work[2] - size.0).max(work[0]));
    let below = bar[1] + bar_size.1 + gap;
    let y = if below + size.1 <= work[3] {
        below
    } else {
        bar[1] - gap - size.1
    };
    [x, y.max(work[1])]
}

/// How long words stay on the screen, in seconds.
pub fn stays(text: &str) -> f64 {
    (3.0 + text.chars().count() as f64 / 14.0).clamp(4.0, 30.0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use handsfree_client_core::app::{Live, Meeting};
    use handsfree_client_core::settings::Settings;

    fn at_rest() -> State {
        State {
            status: "ready".into(),
            doing: "idle".into(),
            settings: Some(Settings::default()),
            meeting: Meeting {
                phase: "off".into(),
                ..Default::default()
            },
            ..Default::default()
        }
    }

    fn icons(s: &State) -> Vec<Icon> {
        bar(s, &LIGHT).buttons.iter().map(|b| b.icon).collect()
    }

    #[test]
    fn at_rest_it_takes_a_command_talks_and_opens_home() {
        let b = bar(&at_rest(), &LIGHT);
        assert_eq!((b.text.as_str(), b.quiet, b.can_type), ("Type a command", true, true));
        assert_eq!(icons(&at_rest()), [Icon::Mic, Icon::House]);
        assert!(b.buttons[0].tip.contains("hold Ctrl+Alt+Space") && b.buttons[1].tip.ends_with("Ctrl+Alt+H"));
        assert_eq!(b.buttons[1].does, Does::Home);
    }

    #[test]
    fn it_says_why_it_is_not_connected() {
        let s = State {
            status: "failed".into(),
            note: "the engine did not start".into(),
            ..at_rest()
        };
        assert_eq!(bar(&s, &LIGHT).text, "Not connected");
        assert_eq!(bar(&s, &LIGHT).tip, "the engine did not start");
    }

    #[test]
    fn stop_shows_only_while_there_is_something_to_stop() {
        for (doing, stop) in [
            ("thinking", true),
            ("working", true),
            ("waiting", true),
            ("idle", false),
            ("listening", false),
            ("error", false),
        ] {
            let s = State {
                doing: doing.into(),
                text: "Click".into(),
                ..at_rest()
            };
            assert_eq!(icons(&s).contains(&Icon::Stop), stop, "{doing}");
        }
    }

    #[test]
    fn it_always_says_when_the_microphone_is_open_or_notes_are_taken() {
        let live = |muted| State {
            live: Live {
                on: true,
                starting: false,
                muted,
            },
            doing: if muted { "idle" } else { "listening" }.into(),
            ..at_rest()
        };
        assert_eq!(bar(&live(false), &LIGHT).text, "Live is on");
        assert_eq!(bar(&live(false), &LIGHT).dot, LIGHT.canopy);
        let muted = bar(&live(true), &LIGHT);
        assert_eq!(
            (muted.text.as_str(), muted.buttons[0].icon),
            ("Live is on, muted", Icon::MicOff)
        );
        assert!(muted.buttons[0].warn && muted.dot != LIGHT.canopy);
        let mut notes = live(false);
        notes.meeting.phase = "recording".into();
        let b = bar(&notes, &LIGHT);
        assert_eq!(
            (b.text.as_str(), b.dot, b.can_type),
            ("Taking notes", LIGHT.cutaway, false)
        );
        assert!(b.close.is_empty(), "it stays while notes are taken");
        assert_eq!(hit(&b, WIDTH, 10.0, 10.0), Hit::Text);
    }

    #[test]
    fn a_job_that_is_shown_has_its_own_buttons() {
        let s = State {
            watch: "review".into(),
            ..at_rest()
        };
        assert_eq!(icons(&s), [Icon::Check, Icon::Cross]);
    }

    #[test]
    fn a_missed_reply_shows_on_the_house() {
        let s = State {
            missed: true,
            ..at_rest()
        };
        let b = bar(&s, &DARK);
        assert!(b.buttons[1].badge && b.buttons[1].tip.contains("the reply you missed"));
    }

    #[test]
    fn clicks_land_on_what_is_drawn_there() {
        let b = bar(&at_rest(), &LIGHT);
        for i in 0..2 {
            let r = button_rect(i, 2, WIDTH);
            assert_eq!(hit(&b, WIDTH, r[0] + 12.0, r[1] + 12.0), Hit::Button(i));
        }
        assert_eq!(hit(&b, WIDTH, 10.0, 10.0), Hit::Close);
        assert_eq!(hit(&b, WIDTH, 100.0, 17.0), Hit::Text);
        assert_eq!(hit(&b, WIDTH, 281.0, 17.0), Hit::Nothing);
    }

    #[test]
    fn the_bar_and_its_words_stay_on_the_screen() {
        let work = [0, 0, 1000, 700];
        assert_eq!(place(None, work, (280, 34), 12), [360, 12]);
        assert_eq!(place(Some([5000, 9000]), work, (280, 34), 12), [720, 666]);
        assert_eq!(under([360, 12], (280, 34), (388, 60), work, 8), [306, 54]);
        assert_eq!(under([360, 666], (280, 34), (388, 60), work, 8), [306, 598], "over it");
        assert_eq!(under([720, 12], (280, 34), (388, 60), work, 8), [612, 54]);
    }
}
