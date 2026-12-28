//! Past meetings, as the engine keeps them (src/handsfree/meeting/record.py):
//! one folder each, with meeting.json, transcript.jsonl and notes.md.

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};

#[derive(Serialize, Debug, Clone, PartialEq)]
pub struct Past {
    /// The folder's name.
    pub id: String,
    pub title: String,
    pub started: f64,
    /// None: it was cut short, so there are no notes.
    pub ended: Option<f64>,
}

#[derive(Serialize, Debug, Clone, PartialEq)]
pub struct Line {
    pub at: f64,
    pub who: String,
    pub text: String,
}

#[derive(Deserialize)]
struct Meta {
    title: String,
    started: f64,
    #[serde(default)]
    ended: Option<f64>,
}

/// Newest first.
pub fn all(base: &Path) -> Vec<Past> {
    let mut out: Vec<Past> = std::fs::read_dir(base)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let text = std::fs::read_to_string(e.path().join("meeting.json")).ok()?;
            let m: Meta = serde_json::from_str(&text).ok()?;
            Some(Past {
                id: e.file_name().to_string_lossy().into_owned(),
                title: m.title,
                started: m.started,
                ended: m.ended,
            })
        })
        .collect();
    out.sort_by(|a, b| b.started.total_cmp(&a.started));
    out
}

/// The notes without their title and date, and who said what. A later row
/// with the same id replaces the first; a dropped one was an echo.
pub fn read(base: &Path, id: &str) -> Option<(String, Vec<Line>)> {
    // One of the folders there are, never a path.
    let folder = base.join(all(base).into_iter().find(|m| m.id == id)?.id);
    let notes = std::fs::read_to_string(folder.join("notes.md")).unwrap_or_default();
    let notes = notes.replace("\r\n", "\n");
    let notes = if notes.starts_with("# ") {
        notes.splitn(3, "\n\n").nth(2).unwrap_or_default().to_string()
    } else {
        notes
    };
    #[derive(Deserialize)]
    struct Row {
        id: i64,
        start: Option<f64>,
        who: Option<String>,
        text: Option<String>,
        #[serde(default)]
        dropped: bool,
    }
    let mut found: BTreeMap<i64, Line> = BTreeMap::new();
    let rows = std::fs::read_to_string(folder.join("transcript.jsonl")).unwrap_or_default();
    for r in rows.lines().filter_map(|l| serde_json::from_str::<Row>(l).ok()) {
        if r.dropped {
            found.remove(&r.id);
            continue;
        }
        let old = found.get(&r.id);
        let line = Line {
            at: r.start.or(old.map(|o| o.at)).unwrap_or(0.0),
            who: r.who.or(old.map(|o| o.who.clone())).unwrap_or_default(),
            text: r.text.or(old.map(|o| o.text.clone())).unwrap_or_default(),
        };
        found.insert(r.id, line);
    }
    let mut lines: Vec<Line> = found.into_values().collect();
    lines.sort_by(|a, b| a.at.total_cmp(&b.at));
    Some((notes.trim().to_string(), lines))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_meeting_is_read_as_the_engine_wrote_it() {
        let base = std::env::temp_dir().join(format!("handsfree-meetings-{}", std::process::id()));
        let one = base.join("2026-12-25 1430 Weekly sync");
        std::fs::create_dir_all(&one).unwrap();
        std::fs::create_dir_all(base.join("junk")).unwrap();
        std::fs::write(
            one.join("meeting.json"),
            r#"{"title":"Weekly sync","started":100.5,"ended":200}"#,
        )
        .unwrap();
        std::fs::write(
            one.join("notes.md"),
            "# Weekly sync\n\n25 December\n\n## Decisions\n\n- Ship it\n",
        )
        .unwrap();
        std::fs::write(
            one.join("transcript.jsonl"),
            "{\"id\":2,\"start\":7,\"who\":\"Sam\",\"text\":\"Echo\"}\n{\"id\":1,\"start\":5,\"who\":\"Speaker 1\",\"text\":\"Hi\"}\nbroken\n{\"id\":1,\"who\":\"Ana\"}\n{\"id\":2,\"dropped\":true}\n",
        )
        .unwrap();
        let list = all(&base);
        assert_eq!((list.len(), list[0].title.as_str()), (1, "Weekly sync"));
        let (notes, lines) = read(&base, &list[0].id).unwrap();
        assert_eq!(notes, "## Decisions\n\n- Ship it");
        assert_eq!(
            (lines.len(), lines[0].who.as_str(), lines[0].text.as_str()),
            (1, "Ana", "Hi")
        );
        assert!(read(&base, "../..").is_none() && read(&base, "junk").is_none());
        let _ = std::fs::remove_dir_all(base);
    }
}
