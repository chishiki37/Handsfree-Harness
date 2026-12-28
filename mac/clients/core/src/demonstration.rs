//! The user shows a job by doing it once ("watch me do this"): what is kept
//! of it, decided without touching the screen. The engine makes a skill of
//! the steps. The same rules as the Mac app's `Demonstration.swift`.
//!
//! Controls are known by name, never by place, and a field by what it says,
//! never by the keys. A password field is reported as one, unread. Terminals,
//! password managers and Handsfree itself are not seen.

use crate::protocol::WatchStep;

/// Reports what the user does. It runs only between `start` and `stop`.
pub trait Recorder {
    fn start(&mut self) -> Result<(), String>;
    fn stop(&mut self);
    /// The steps since the last call.
    fn drain(&mut self) -> Vec<WatchStep>;
}

/// Programs nothing is seen in, by the name of their executable.
const CLOSED: [&str; 33] = [
    // terminals: every line can run, or hold a key
    "windowsterminal",
    "openconsole",
    "conhost",
    "cmd",
    "powershell",
    "pwsh",
    "wt",
    "alacritty",
    "wezterm-gui",
    "mintty",
    "hyper",
    "tabby",
    "putty",
    "kitty",
    "warp",
    "ghostty",
    // password managers and sign-in prompts
    "1password",
    "bitwarden",
    "keepass",
    "keepassxc",
    "dashlane",
    "lastpass",
    "enpass",
    "protonpass",
    "nordpass",
    "roboform",
    "credentialuibroker",
    "consent",
    "logonui",
    // the Start menu and search: what is opened with them shows by itself
    "startmenuexperiencehost",
    "searchhost",
    "searchapp",
    "shellexperiencehost",
];

/// `path`: an executable's path or name. Unknown counts as closed.
pub fn is_closed(path: &str) -> bool {
    let name = app_name(path).to_lowercase();
    name.is_empty() || name.starts_with("handsfree") || CLOSED.contains(&name.as_str())
}

/// `C:\...\OUTLOOK.EXE` is `OUTLOOK`.
pub fn app_name(path: &str) -> String {
    let file = path.rsplit(['\\', '/']).next().unwrap_or_default().trim();
    match file.to_lowercase().strip_suffix(".exe") {
        Some(stem) => file.chars().take(stem.chars().count()).collect(),
        None => file.to_string(),
    }
}

/// A document longer than this is not read: that it was written in counts.
pub const LONG_TEXT: usize = 5000;
/// As much of a field's text as one step carries.
const MAX_VALUE: usize = 2000;

/// What typing changed in a field: what it says now, or with `added` only
/// what was put into the text that was there.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edit {
    pub value: String,
    pub added: bool,
}

pub fn edit(before: &str, now: &str) -> Option<Edit> {
    if before == now {
        return None;
    }
    let (old, new): (Vec<char>, Vec<char>) = (before.chars().collect(), now.chars().collect());
    if !before.trim().is_empty() && new.len() > old.len() {
        let head = old.iter().zip(&new).take_while(|(a, b)| a == b).count();
        let tail = old[head..]
            .iter()
            .rev()
            .zip(new.iter().rev())
            .take_while(|(a, b)| a == b)
            .count();
        if head + tail == old.len() {
            return Some(Edit {
                value: new[head..new.len() - tail].iter().collect(),
                added: true,
            });
        }
    }
    Some(Edit {
        value: now.to_string(),
        added: false,
    })
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Mods {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    pub win: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeyUse {
    /// Letters: the field is read afterwards, the key itself is not noted.
    Typing,
    /// Return, or a shortcut, as a `press` line writes it.
    Step(String),
    /// Moves on to another field.
    Leaves,
    Nothing,
}

/// What a key press (a Windows virtual key) means for the demonstration.
pub fn key_use(vk: u32, m: Mods) -> KeyUse {
    let named = |vk: u32| -> Option<String> {
        Some(match vk {
            0x41..=0x5A | 0x30..=0x39 => char::from_u32(vk)?.to_ascii_lowercase().to_string(),
            0x70..=0x7B => format!("f{}", vk - 0x6F),
            0x2E => "forwarddelete".into(),
            0x25 => "left".into(),
            0x26 => "up".into(),
            0x27 => "right".into(),
            0x28 => "down".into(),
            _ => return None,
        })
    };
    match vk {
        0x10..=0x12 | 0x14 | 0x5B | 0x5C | 0xA0..=0xA5 => return KeyUse::Nothing, // modifiers
        0x0D if m == Mods::default() => return KeyUse::Step("return".into()),
        0x0D if m.ctrl && !m.alt && !m.win => return KeyUse::Step("ctrl+return".into()),
        0x09 if !m.alt && !m.ctrl && !m.win => return KeyUse::Leaves,
        _ => {}
    }
    if m.win || (m.alt && vk == 0x09) {
        return KeyUse::Nothing; // the desktop's own: which app is used next shows by itself
    }
    if m.ctrl && m.alt {
        return KeyUse::Typing; // AltGr: a letter
    }
    if m.ctrl || m.alt {
        let quiet = m.ctrl && matches!(vk, 0x41 | 0x43 | 0x56 | 0x58 | 0x59 | 0x5A); // a c v x y z: they only move text about
        if quiet {
            return KeyUse::Typing;
        }
        return match named(vk) {
            Some(k) => {
                let first = if m.ctrl { "ctrl+" } else { "alt+" };
                KeyUse::Step(format!("{first}{}{k}", if m.shift { "shift+" } else { "" }))
            }
            None => KeyUse::Nothing,
        };
    }
    match vk {
        0x70..=0x7B => KeyUse::Step(named(vk).unwrap_or_default()),
        0x1B | 0x21..=0x28 | 0x2C | 0x90 | 0x91 | 0xAD..=0xB7 => KeyUse::Nothing, // Esc, arrows and pages, print, volume
        _ => KeyUse::Typing,
    }
}

/// One line, at most `limit` characters.
pub fn line(text: &str, limit: usize) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(limit)
        .collect()
}

/// `[left, top, right, bottom]`.
pub type Rect = [f64; 4];

/// The text nearest to a control without a name: on its line first, then above it.
pub fn beside(control: Rect, texts: &[(String, Rect)]) -> Option<String> {
    let [l, t, r, b] = control;
    let mut best: Option<(&String, f64)> = None;
    for (text, [a, c, d, e]) in texts {
        let shared = b.min(*e) - t.max(*c);
        let far = if shared > 0.5 * (b - t).min(e - c) {
            (a - r).max(l - d).max(0.0)
        } else if t >= e - 5.0 && r.min(*d) > l.max(*a) {
            (1.5 * (t - e)).max(0.0)
        } else {
            continue;
        };
        if !text.is_empty() && far < 300.0 && best.is_none_or(|(_, f)| far < f) {
            best = Some((text, far));
        }
    }
    best.map(|(t, _)| t.clone())
}

// ------------------------------------------------------------------ the recorder's rules

/// What the user did, from the input hooks.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Raw {
    Down { x: i32, y: i32 },
    Up { x: i32, y: i32 },
    Key { vk: u32, mods: Mods },
}

/// A control as it is told: no place, no value.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Control {
    pub app: String,
    pub role: String,
    pub name: String,
    pub row: String,
    pub near: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Text {
    Is(String),
    /// A password field.
    Secret,
    Long,
}

/// The field with the cursor. `id` stays the same while it is the same field.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Field {
    pub id: u64,
    pub control: Control,
    pub text: Text,
}

/// Reads the screen: UI Automation on Windows, a script in tests. None for a
/// place or an app nothing is seen in.
pub trait Eyes {
    fn control(&mut self, x: i32, y: i32) -> Option<Control>;
    fn field(&mut self) -> Option<Field>;
    fn front_app(&mut self) -> Option<String>;
}

struct Open {
    id: u64,
    serial: u32,
    control: Control,
    before: String,
    sent: Option<Edit>,
    closed: bool,
}

/// Input in, steps out. Times are seconds.
pub struct Watcher<E: Eyes> {
    pub eyes: E,
    pressed: Option<(i32, i32, Option<Control>)>,
    clicked: Option<(f64, i32, i32)>,
    field: Option<Open>,
    serial: u32,
    due: Option<f64>,
    out: Vec<WatchStep>,
}

const DOUBLE_CLICK_S: f64 = 0.5;

impl<E: Eyes> Watcher<E> {
    pub fn new(eyes: E) -> Self {
        Watcher {
            eyes,
            pressed: None,
            clicked: None,
            field: None,
            serial: 0,
            due: Some(0.0), // what the field in front says before anything is typed
            out: Vec::new(),
        }
    }

    pub fn take(&mut self) -> Vec<WatchStep> {
        std::mem::take(&mut self.out)
    }

    pub fn saw(&mut self, raw: Raw, now: f64) {
        match raw {
            Raw::Down { x, y } => {
                self.leave();
                // Read now: a press can close what it was on.
                let control = self.eyes.control(x, y);
                self.pressed = Some((x, y, control));
            }
            Raw::Up { x, y } => {
                let Some((fx, fy, control)) = self.pressed.take() else {
                    return;
                };
                let dragged = (x - fx).abs() + (y - fy).abs() > 24;
                if let (false, Some(c)) = (dragged, control) {
                    let double = self
                        .clicked
                        .is_some_and(|(t, cx, cy)| now - t <= DOUBLE_CLICK_S && (x - cx).abs() + (y - cy).abs() <= 8);
                    self.clicked = if double { None } else { Some((now, x, y)) };
                    let mut s = step("click", &c);
                    s.double = double.then_some(true);
                    self.out.push(s);
                }
                self.look(now + 0.15);
            }
            Raw::Key { vk, mods } => match key_use(vk, mods) {
                KeyUse::Nothing => {}
                KeyUse::Typing => self.look(now + 0.06),
                KeyUse::Leaves => self.look(now + 0.12),
                KeyUse::Step(keys) => {
                    if let Some(app) = self.eyes.front_app() {
                        self.leave();
                        self.out.push(WatchStep {
                            keys: Some(keys),
                            ..step(
                                "key",
                                &Control {
                                    app,
                                    ..Default::default()
                                },
                            )
                        });
                    }
                    self.look(now + 0.3);
                }
            },
        }
    }

    /// Read the field once it is time: once for many keys.
    pub fn tick(&mut self, now: f64) {
        if self.due.is_some_and(|t| now >= t) {
            self.due = None;
            self.read();
        }
    }

    fn look(&mut self, at: f64) {
        self.due = Some(self.due.map_or(at, |t| t.min(at)));
    }

    fn read(&mut self) {
        let Some(f) = self.eyes.field() else {
            self.field = None;
            return;
        };
        if self.field.as_ref().is_none_or(|o| o.id != f.id) {
            self.serial += 1;
            let secret = f.text == Text::Secret;
            if secret {
                self.out.push(WatchStep {
                    field: Some(self.serial),
                    secret: Some(true),
                    ..step("type", &f.control)
                });
            }
            self.field = Some(Open {
                id: f.id,
                serial: self.serial,
                control: f.control,
                before: if let Text::Is(t) = f.text { t } else { String::new() },
                sent: None,
                closed: secret,
            });
            return;
        }
        self.update(f.text);
    }

    fn update(&mut self, text: Text) {
        let Some(o) = self.field.as_mut().filter(|o| !o.closed) else {
            return;
        };
        let mut s = WatchStep {
            field: Some(o.serial),
            ..step("type", &o.control)
        };
        match text {
            Text::Secret => o.closed = true,
            Text::Long => {
                o.closed = true;
                s.long = Some(true);
                self.out.push(s);
            }
            Text::Is(now) => {
                let e = edit(&o.before, &now);
                if e == o.sent {
                    return;
                }
                o.sent = e.clone();
                s.added = e.as_ref().is_some_and(|e| e.added).then_some(true);
                // Back to what it was: no step.
                s.value = Some(e.map(|e| e.value.chars().take(MAX_VALUE).collect()).unwrap_or_default());
                self.out.push(s);
            }
        }
    }

    /// Before a press or Return: the last letters, then the field is done. One
    /// that is empty by now was sent (a chat): what it said before counts.
    fn leave(&mut self) {
        let id = self.field.as_ref().filter(|o| !o.closed).map(|o| o.id);
        if let (Some(id), Some(f)) = (id, self.eyes.field())
            && f.id == id
            && !matches!(&f.text, Text::Is(t) if t.is_empty())
        {
            self.update(f.text);
        }
        self.field = None;
    }
}

fn step(kind: &str, c: &Control) -> WatchStep {
    let some = |t: &str| (!t.is_empty()).then(|| line(t, 160));
    WatchStep {
        kind: kind.into(),
        app: some(&c.app),
        role: some(&c.role),
        name: some(&c.name),
        row: some(&c.row).filter(|r| *r != c.name),
        near: some(&c.near).filter(|_| c.name.is_empty()),
        ..Default::default()
    }
}

/// While steps wait to be saved, only words about them are sent: anything
/// else would start as a request of its own.
pub fn about_steps(said: &str) -> bool {
    let t = said.trim().to_lowercase();
    let first = t.split([' ', ',', '.']).next().unwrap_or_default();
    const FIRST: [&str; 23] = [
        "save",
        "keep",
        "yes",
        "yep",
        "yeah",
        "ok",
        "okay",
        "looks",
        "call",
        "name",
        "leave",
        "take",
        "drop",
        "remove",
        "skip",
        "delete",
        "show",
        "read",
        "never",
        "nevermind",
        "cancel",
        "forget",
        "discard",
    ];
    FIRST.contains(&first)
        || t.starts_with("step ")
        || t.starts_with("don't save")
        || t.starts_with("don't keep")
        || t.starts_with("ask me ")
        || ["changes", "varies", "different", "the same"]
            .iter()
            .any(|w| t.contains(w))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_field_says_what_was_typed_not_the_keys() {
        let e = |value: &str, added| {
            Some(Edit {
                value: value.into(),
                added,
            })
        };
        assert_eq!(edit("", "Sam"), e("Sam", false));
        assert_eq!(edit("Hello", "Hello Sam"), e(" Sam", true));
        assert_eq!(edit("Best, Ana", "Hi! Best, Ana"), e("Hi! ", true));
        assert_eq!(edit("Monday", "Tuesday"), e("Tuesday", false));
        assert_eq!(edit("aa", "aaa"), e("a", true));
        assert_eq!(edit("Sam", ""), e("", false));
        assert_eq!(edit("Sam", "Sam"), None);
    }

    #[test]
    fn only_return_and_shortcuts_are_steps_of_their_own() {
        let none = Mods::default();
        let ctrl = Mods { ctrl: true, ..none };
        let step = |s: &str| KeyUse::Step(s.into());
        assert_eq!(key_use(0x0D, none), step("return"));
        assert_eq!(key_use(0x0D, Mods { shift: true, ..none }), KeyUse::Typing);
        assert_eq!(key_use(0x4E, ctrl), step("ctrl+n"));
        assert_eq!(key_use(0x53, Mods { shift: true, ..ctrl }), step("ctrl+shift+s"));
        assert_eq!(key_use(0x74, none), step("f5"));
        assert_eq!(key_use(0x46, Mods { alt: true, ..none }), step("alt+f"));
        assert_eq!(
            key_use(0x56, ctrl),
            KeyUse::Typing,
            "a paste is what the field says afterwards"
        );
        assert_eq!(
            key_use(0x51, Mods { alt: true, ..ctrl }),
            KeyUse::Typing,
            "AltGr+Q is @"
        );
        assert_eq!(key_use(0x41, none), KeyUse::Typing);
        assert_eq!(key_use(0x09, none), KeyUse::Leaves);
        for (vk, m) in [
            (0x1B, none),
            (0x28, none),
            (0xA2, ctrl),
            (0x09, Mods { alt: true, ..none }),
            (0x44, Mods { win: true, ..none }),
        ] {
            assert_eq!(key_use(vk, m), KeyUse::Nothing, "{vk:#x}");
        }
    }

    #[test]
    fn terminals_password_managers_and_handsfree_are_not_seen() {
        for p in [
            r"C:\Windows\System32\conhost.exe",
            "1Password.exe",
            r"C:\x\handsfree-app.exe",
            "",
            "WindowsTerminal.EXE",
        ] {
            assert!(is_closed(p), "{p}");
        }
        assert!(!is_closed(r"C:\Program Files\Microsoft Office\OUTLOOK.EXE") && !is_closed("chrome.exe"));
        assert_eq!(app_name(r"C:\Program Files\Microsoft Office\OUTLOOK.EXE"), "OUTLOOK");
    }

    #[test]
    fn a_control_without_a_name_is_known_by_what_stands_beside_it() {
        let button = [200.0, 100.0, 220.0, 120.0];
        let texts = [
            ("Total".to_string(), [100.0, 300.0, 160.0, 316.0]),
            ("Amount".to_string(), [120.0, 102.0, 180.0, 118.0]),
            ("Receipts".to_string(), [190.0, 60.0, 250.0, 76.0]),
        ];
        assert_eq!(beside(button, &texts).as_deref(), Some("Amount"));
        assert_eq!(beside(button, &texts[2..]).as_deref(), Some("Receipts"));
        assert_eq!(beside(button, &texts[..1]), None);
    }

    #[test]
    fn only_words_about_the_steps_are_sent_while_they_wait() {
        for t in [
            "save it",
            "Never mind",
            "leave out step 2",
            "the amount changes",
            "step 3 is the Send button",
            "call it weekly",
            "don't save it",
        ] {
            assert!(about_steps(t), "{t}");
        }
        for t in ["open Notepad", "what is on my screen?", "", "send it to Sam"] {
            assert!(!about_steps(t), "{t}");
        }
    }

    /// A screen that says what the test puts there.
    #[derive(Default)]
    struct Screen {
        control: Option<Control>,
        field: Option<Field>,
        front: Option<String>,
    }
    impl Eyes for Screen {
        fn control(&mut self, _: i32, _: i32) -> Option<Control> {
            self.control.clone()
        }
        fn field(&mut self) -> Option<Field> {
            self.field.clone()
        }
        fn front_app(&mut self) -> Option<String> {
            self.front.clone()
        }
    }
    fn control(role: &str, name: &str) -> Control {
        Control {
            app: "Mail".into(),
            role: role.into(),
            name: name.into(),
            ..Default::default()
        }
    }
    fn field(id: u64, name: &str, text: Text) -> Option<Field> {
        Some(Field {
            id,
            control: control("field", name),
            text,
        })
    }
    fn is(t: &str) -> Text {
        Text::Is(t.into())
    }
    const KEY: Raw = Raw::Key {
        vk: 0x41,
        mods: Mods {
            ctrl: false,
            alt: false,
            shift: false,
            win: false,
        },
    };
    const RETURN: Raw = Raw::Key {
        vk: 0x0D,
        mods: Mods {
            ctrl: false,
            alt: false,
            shift: false,
            win: false,
        },
    };

    #[test]
    fn a_job_is_seen_as_named_steps() {
        let mut w = Watcher::new(Screen {
            front: Some("Mail".into()),
            ..Default::default()
        });
        w.eyes.control = Some(control("button", "New Message"));
        w.saw(Raw::Down { x: 5, y: 5 }, 1.0);
        w.eyes.control = None; // the button is gone once it was pressed
        w.saw(Raw::Up { x: 5, y: 6 }, 1.1);
        w.eyes.field = field(1, "To", is(""));
        w.tick(1.3);
        assert_eq!(w.take(), [step("click", &control("button", "New Message"))]);
        for (t, text) in [(2.0, "S"), (2.2, "Sam")] {
            w.saw(KEY, t);
            w.eyes.field = field(1, "To", is(text));
            w.tick(t + 0.03);
            w.tick(t + 0.07);
        }
        let typed = w.take();
        assert_eq!(
            typed.iter().map(|s| s.value.as_deref().unwrap()).collect::<Vec<_>>(),
            ["S", "Sam"]
        );
        assert!(
            typed
                .iter()
                .all(|s| s.field == Some(1) && s.name.as_deref() == Some("To"))
        );
        // A chat clears its field when it is sent: what it said before counts.
        w.saw(KEY, 3.0);
        w.eyes.field = field(1, "To", is("Sam!"));
        w.saw(RETURN, 3.01);
        let last = w.take();
        assert_eq!(
            (last[0].value.as_deref(), last[1].keys.as_deref()),
            (Some("Sam!"), Some("return"))
        );
        w.eyes.field = field(1, "To", is(""));
        w.tick(3.4);
        assert!(w.take().is_empty(), "the empty field is a new start, not a step");
    }

    #[test]
    fn passwords_drags_and_double_clicks() {
        let mut w = Watcher::new(Screen::default());
        w.eyes.field = field(7, "Password", Text::Secret);
        w.tick(0.1);
        let s = w.take();
        assert_eq!((s.len(), s[0].secret, &s[0].value), (1, Some(true), &None));
        w.saw(KEY, 0.5);
        w.tick(0.6);
        assert!(w.take().is_empty(), "said once, never read");
        w.eyes.field = None;
        w.eyes.control = Some(control("row", "Report"));
        w.saw(Raw::Down { x: 0, y: 0 }, 1.0);
        w.saw(Raw::Up { x: 90, y: 0 }, 1.1);
        assert!(w.take().is_empty(), "a drag is no click");
        for t in [2.0, 2.2] {
            w.saw(Raw::Down { x: 0, y: 0 }, t);
            w.saw(Raw::Up { x: 0, y: 0 }, t + 0.05);
        }
        assert_eq!(
            w.take().iter().map(|s| s.double).collect::<Vec<_>>(),
            [None, Some(true)]
        );
    }
}
