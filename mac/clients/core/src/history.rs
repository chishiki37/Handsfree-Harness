//! What was asked, what was done for it, and how long it took. Kept in the
//! user's profile on this computer only.

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::lines::{self, Line};
use crate::protocol::{CommandResult, TaskUpdated};
use crate::settings::write_whole;

const KEEP: usize = 200;
const STEPS: usize = 200;

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
#[serde(default)]
pub struct Step {
    pub id: String,
    pub line: String,
    /// The line in plain words.
    pub text: String,
    /// active, done or failed.
    pub state: String,
    pub error: String,
    pub started: f64,
    pub ms: u64,
}

#[derive(Serialize, Deserialize, Debug, Clone, PartialEq, Default)]
#[serde(default)]
pub struct Task {
    pub id: String,
    pub title: String,
    /// active, queued, done or stopped.
    pub state: String,
    pub mode: String,
    pub started: f64,
    pub ended: Option<f64>,
    pub note: String,
    pub steps: Vec<Step>,
}

#[derive(Default)]
pub struct History {
    /// Newest first.
    tasks: Vec<Task>,
}

/// The line as a person would say it.
pub fn plain(line: &str) -> String {
    let short = |t: &str| {
        let t = t.replace(['\n', '\r'], " ");
        if t.chars().count() > 40 {
            format!("{}…", t.chars().take(39).collect::<String>())
        } else {
            t
        }
    };
    if crate::draw::is_draw(line) {
        return "Draw on the screen".into();
    }
    match lines::parse(line) {
        Ok(Line::Click { .. } | Line::PressElement { .. }) => "Click".into(),
        Ok(Line::Double { .. }) => "Double-click".into(),
        Ok(Line::Drag { .. }) => "Drag".into(),
        Ok(Line::Scroll { .. }) => "Scroll".into(),
        Ok(Line::Move { .. }) => "Move the pointer".into(),
        Ok(Line::Type { text }) => format!("Type \u{201C}{}\u{201D}", short(&text)),
        Ok(Line::TypeElement { text, .. }) => format!("Type \u{201C}{}\u{201D}", short(&text)),
        Ok(Line::FocusElement { .. }) => "Select a field".into(),
        Ok(Line::Press { keys }) => format!("Press {}", keys.join("+")),
        Ok(Line::Open { target }) => format!("Open {}", short(&target)),
        Ok(Line::Wait { .. }) => "Wait".into(),
        _ => short(line),
    }
}

impl History {
    pub fn load(path: &Path) -> History {
        let mut tasks: Vec<Task> = std::fs::read_to_string(path)
            .ok()
            .and_then(|t| serde_json::from_str(&t).ok())
            .unwrap_or_default();
        for t in &mut tasks {
            if t.ended.is_none() {
                t.state = "stopped".into();
                t.ended = Some(t.steps.last().map_or(t.started, |s| s.started));
            }
        }
        History { tasks }
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        write_whole(path, &serde_json::to_string(&self.tasks).expect("tasks serialize"))
    }

    pub fn tasks(&self) -> &[Task] {
        &self.tasks
    }

    pub fn clear(&mut self) {
        self.tasks.retain(|t| t.ended.is_none());
    }

    pub fn recent(&self, n: usize) -> Vec<Task> {
        let done = self.tasks.iter().filter(|t| t.ended.is_some());
        done.take(n)
            .map(|t| Task {
                steps: Vec::new(),
                ..t.clone()
            })
            .collect()
    }

    /// The one that runs.
    pub fn now(&self) -> Option<&Task> {
        self.tasks.iter().find(|t| t.state == "active")
    }

    fn current(&mut self) -> Option<&mut Task> {
        self.tasks.iter_mut().find(|t| t.state == "active")
    }

    /// The step it is at.
    pub fn doing(&self) -> Option<String> {
        self.now()?.steps.last().map(|s| s.text.clone())
    }

    pub fn update(&mut self, t: &TaskUpdated, mode: &str, now: f64) {
        let id = t.task_id.to_string();
        let over = matches!(t.state.as_str(), "done" | "stopped");
        let at = match self.tasks.iter().position(|x| x.id == id) {
            Some(i) => i,
            None => {
                self.tasks.insert(
                    0,
                    Task {
                        id,
                        mode: mode.into(),
                        started: now,
                        ..Default::default()
                    },
                );
                0
            }
        };
        let task = &mut self.tasks[at];
        task.title = t.title.clone();
        task.state = t.state.clone();
        if over {
            task.ended.get_or_insert(now);
            for s in &mut task.steps {
                if s.state == "active" {
                    s.state = "done".into();
                }
            }
        } else {
            task.ended = None;
        }
        self.tasks.truncate(KEEP);
    }

    pub fn note(&mut self, text: &str) {
        if let Some(t) = self.current() {
            t.note = text.into();
        }
    }

    pub fn step(&mut self, id: &str, line: &str, now: f64) {
        let quiet = ["say", "done", "note", "task", "inspect"]
            .iter()
            .any(|v| line.trim_start().starts_with(v));
        if let Some(t) = self.current()
            && !quiet
            && t.steps.len() < STEPS
        {
            t.steps.push(Step {
                id: id.into(),
                line: line.into(),
                text: plain(line),
                state: "active".into(),
                started: now,
                ..Default::default()
            });
        }
    }

    pub fn result(&mut self, r: &CommandResult, now: f64) {
        let steps = self.tasks.iter_mut().take(3).flat_map(|t| t.steps.iter_mut());
        for s in steps.filter(|s| s.id == r.cmd_id) {
            s.state = if r.ok { "done" } else { "failed" }.into();
            s.error = r.error.clone().unwrap_or_default();
            s.ms = ((now - s.started).max(0.0) * 1000.0) as u64;
        }
    }

    /// The engine is gone: nothing runs any more.
    pub fn end_all(&mut self, now: f64) {
        for t in self.tasks.iter_mut().filter(|t| t.ended.is_none()) {
            t.state = "stopped".into();
            t.ended = Some(now);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn update(id: u64, state: &str) -> TaskUpdated {
        serde_json::from_value(json!({"task_id": id, "state": state, "title": "Write it"})).unwrap()
    }

    #[test]
    fn a_task_gathers_its_steps_and_survives_a_restart() {
        let mut h = History::default();
        h.update(&update(1, "active"), "drive", 10.0);
        h.step("c1", "click 1 2", 11.0);
        h.step("c2", "say \"hi\"", 11.0);
        assert_eq!(h.doing().as_deref(), Some("Click"));
        let r = |ok, error: Option<&str>| CommandResult {
            cmd_id: "c1".into(),
            ok,
            at: 0.0,
            error: error.map(String::from),
            observed: None,
        };
        h.result(&r(false, Some("stale_target")), 11.5);
        let s = &h.now().unwrap().steps;
        assert_eq!((s.len(), s[0].state.as_str(), s[0].ms), (1, "failed", 500));
        let path = std::env::temp_dir().join(format!("handsfree-history-{}.json", std::process::id()));
        h.save(&path).unwrap();
        let back = History::load(&path);
        assert_eq!(back.tasks()[0].state, "stopped", "it did not run on without the app");
        assert!(back.now().is_none() && back.recent(3)[0].steps.is_empty());
        let _ = std::fs::remove_file(path);
        h.update(&update(1, "done"), "drive", 12.0);
        h.update(&update(1, "done"), "drive", 99.0);
        assert_eq!(h.tasks()[0].ended, Some(12.0));
    }

    #[test]
    fn steps_read_like_words() {
        assert_eq!(plain("press ctrl+s"), "Press ctrl+s");
        assert_eq!(plain("type \"hello\\nyou\""), "Type \u{201C}hello you\u{201D}");
        assert_eq!(plain("arrow 1 2 3 4"), "Draw on the screen");
        assert_eq!(plain("open \"Notepad\""), "Open Notepad");
    }
}
