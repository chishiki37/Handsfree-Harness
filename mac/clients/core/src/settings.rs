//! What the user chose in the Windows app, kept in one file in their profile.
//! Keys and tokens are never in it (`app::Platform::secret`).

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::protocol::Mode;
use crate::voice::Reach;

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq)]
#[serde(default)]
pub struct Settings {
    pub mode: String,
    /// Share only this app's windows; empty: the whole screen.
    pub share_app: String,
    pub captions: bool,
    pub aloud: bool,
    pub bar: bool,
    /// The middle of the bar's top edge, in screen pixels.
    pub bar_at: Option<[i32; 2]>,
    pub draw: bool,
    /// Handsfree's own windows are in the pictures the model gets, and in recordings.
    pub visible: bool,
    pub reach: String,
    /// The id Windows gives the microphone; empty: the default one.
    pub microphone: String,
    pub model: String,
    pub live_model: String,
    pub listening: String,
    pub meeting_model: String,
    /// "talk" to "Ctrl+Alt+Space" and so on; empty: none.
    pub shortcuts: BTreeMap<String, String>,
}

/// The shortcuts there are, with what each is at first.
pub const SHORTCUTS: [(&str, &str); 7] = [
    ("talk", "Ctrl+Alt+Space"),
    ("open", "Ctrl+Alt+H"),
    ("live", "Ctrl+Alt+L"),
    ("mute", "Ctrl+Alt+M"),
    ("fresh", "Ctrl+Alt+N"),
    ("aloud", "Ctrl+Alt+R"),
    ("stop", ""),
];

impl Default for Settings {
    fn default() -> Self {
        Settings {
            mode: Mode::Guide.as_str().into(),
            share_app: String::new(),
            captions: true,
            aloud: false,
            bar: true,
            bar_at: None,
            draw: true,
            visible: false,
            reach: "normal".into(),
            microphone: String::new(),
            model: String::new(),
            live_model: String::new(),
            listening: String::new(),
            meeting_model: String::new(),
            shortcuts: SHORTCUTS.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
        }
    }
}

impl Settings {
    /// The file, or the defaults for what it does not say. Drive is never on
    /// from the start: it asks each time Handsfree opens.
    pub fn load(path: &Path) -> Settings {
        let mut s: Settings = std::fs::read_to_string(path)
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        for (name, keys) in SHORTCUTS {
            s.shortcuts.entry(name.into()).or_insert_with(|| keys.into());
        }
        if s.mode() == Mode::Drive {
            s.mode = Mode::Guide.as_str().into();
        }
        s
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        let text = serde_json::to_string_pretty(self).expect("settings serialize");
        write_whole(path, &text)
    }

    /// This, with `patch` over it. Unknown names and wrong kinds change nothing.
    pub fn with(&self, patch: &serde_json::Value) -> Result<Settings, String> {
        let mut now = serde_json::to_value(self).expect("settings serialize");
        let (Some(all), Some(new)) = (now.as_object_mut(), patch.as_object()) else {
            return Err("settings: not an object".into());
        };
        for (k, v) in new {
            match all.get_mut(k) {
                Some(slot) if k == "shortcuts" => {
                    for (name, keys) in v.as_object().ok_or("settings: shortcuts")? {
                        slot[name.as_str()] = keys.clone();
                    }
                }
                Some(slot) => *slot = v.clone(),
                None => return Err(format!("settings: no {k}")),
            }
        }
        let s: Settings = serde_json::from_value(now).map_err(|e| format!("settings: {e}"))?;
        if Mode::parse(&s.mode).is_none() || Reach::parse(&s.reach).is_none() {
            return Err("settings: unknown mode or reach".into());
        }
        Ok(s)
    }

    pub fn mode(&self) -> Mode {
        Mode::parse(&self.mode).unwrap_or(Mode::Guide)
    }

    pub fn reach(&self) -> Reach {
        Reach::parse(&self.reach).unwrap_or(Reach::Normal)
    }
}

/// Never half a file: written next to it, then put in its place.
pub fn write_whole(path: &Path, text: &str) -> Result<(), String> {
    let fail = |e: std::io::Error| format!("cannot write {}: {e}", path.display());
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(fail)?;
    }
    let part = path.with_extension("part");
    std::fs::write(&part, text).map_err(fail)?;
    std::fs::rename(&part, path).map_err(fail)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_patch_changes_only_what_it_names() {
        let s = Settings::default();
        let t = s.with(&json!({"captions": false, "shortcuts": {"live": ""}})).unwrap();
        assert!(!t.captions && t.shortcuts["live"].is_empty() && t.shortcuts["talk"] == "Ctrl+Alt+Space");
        for bad in [
            json!({"nope": 1}),
            json!({"captions": "yes"}),
            json!({"mode": "all"}),
            json!([1]),
            json!({"reach": "moon"}),
        ] {
            assert!(s.with(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn drive_is_off_again_after_a_restart_and_a_broken_file_is_the_defaults() {
        let dir = std::env::temp_dir().join(format!("handsfree-settings-{}", std::process::id()));
        let path = dir.join("a").join("app.json");
        assert_eq!(Settings::load(&path), Settings::default());
        let s = Settings::default()
            .with(&json!({"mode": "drive", "model": "m"}))
            .unwrap();
        s.save(&path).unwrap();
        let back = Settings::load(&path);
        assert_eq!((back.mode(), back.model.as_str()), (Mode::Guide, "m"));
        std::fs::write(&path, "{ half").unwrap();
        assert_eq!(Settings::load(&path), Settings::default());
        let _ = std::fs::remove_dir_all(dir);
    }
}
