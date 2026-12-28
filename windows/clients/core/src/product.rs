//! The app's name, its modes, the keys it takes and what the engine is started with.

use crate::protocol::Mode;
use crate::settings::Settings;

pub const NAME: &str = "Handsfree";
/// In the user's profile: the engine's data, and this app's.
pub const DATA_DIR: &str = ".handsfree-harness";

pub struct ModeInfo {
    pub mode: Mode,
    pub title: &'static str,
    pub short: &'static str,
    pub note: &'static str,
}

pub const MODES: &[ModeInfo] = &[
    ModeInfo {
        mode: Mode::Guide,
        title: "Guide",
        short: "Points and explains, you click",
        note: "Explains, points and draws. You do the clicking; it never acts.",
    },
    ModeInfo {
        mode: Mode::DryRun,
        title: "Dry-run",
        short: "Shows the plan, clicks nothing",
        note: "Shows what it would do. Nothing is clicked.",
    },
    ModeInfo {
        mode: Mode::Background,
        title: "Background",
        short: "Works while you keep working",
        note: "Acts in one app while you keep working. Your pointer stays put. Pick the app under Settings > Privacy first.",
    },
    ModeInfo {
        mode: Mode::Drive,
        title: "Drive",
        short: "Uses your mouse and keyboard",
        note: "Uses your real mouse and keyboard. Move to take over. It asks you first, each time Handsfree opens.",
    },
];

/// A key the user can give: its name here, the variable the engine reads, and whose it is.
pub const KEYS: &[(&str, &str, &str)] = &[
    ("openai", "OPENAI_API_KEY", "OpenAI"),
    ("gemini", "GEMINI_API_KEY", "Google Gemini"),
    ("anthropic", "ANTHROPIC_API_KEY", "Anthropic"),
    ("openrouter", "OPENROUTER_API_KEY", "OpenRouter"),
];

/// Live's model when none is picked, as the engine's own default is.
pub const LIVE_DEFAULT: &str = "gemini-live:gemini-live-1";

/// Which key a model spec needs ("openai:gpt-…").
fn key_of(spec: &str) -> Option<&'static str> {
    let vendor = spec.split(':').next().unwrap_or_default();
    Some(match vendor {
        "openai" | "openai-responses" | "openai-realtime" | "realtime" => "openai",
        "gemini" | "gemini-live" | "gemini-duplex" => "gemini",
        "anthropic" => "anthropic",
        "openrouter" => "openrouter",
        _ => return None,
    })
}

/// What is missing before anything can run.
pub fn setup_needed(s: &Settings, has: &dyn Fn(&str) -> bool) -> Option<String> {
    if s.model.trim().is_empty() {
        return Some("Pick a model under Settings > Models to start.".into());
    }
    match key_of(&s.model) {
        Some(k) if !has(k) => {
            let whose = KEYS.iter().find(|(id, _, _)| *id == k).map_or(k, |(_, _, t)| t);
            Some(format!("Add your {whose} key under Settings > Models to start."))
        }
        _ => None,
    }
}

pub fn live_needed(s: &Settings, has: &dyn Fn(&str) -> bool) -> Option<String> {
    match key_of(&live_model(s)) {
        Some(k) if !has(k) => {
            let whose = KEYS.iter().find(|(id, _, _)| *id == k).map_or(k, |(_, _, t)| t);
            Some(format!("Live needs your {whose} key: add it under Settings > Models."))
        }
        _ => None,
    }
}

pub fn live_model(s: &Settings) -> String {
    match s.live_model.trim() {
        "" => LIVE_DEFAULT.into(),
        m => m.into(),
    }
}

/// The Whisper server's address as the engine takes it; empty when none is set.
pub fn whisper_url(raw: &str) -> String {
    let mut s = raw.trim().trim_end_matches('/').to_string();
    if s.is_empty() {
        return s;
    }
    if !s.contains("://") {
        s = format!("http://{s}");
    }
    let rest = s.split_once("://").map_or("", |(_, r)| r);
    if !rest.contains('/') {
        s.push_str("/v1");
    }
    s
}

/// "gpu.example.com:443": the server behind an https:// address on another
/// machine, as the engine names it (`server_id` in audio/stt.py). None for this
/// PC, for cleartext http and for what is no address.
pub fn elsewhere(raw: &str) -> Option<String> {
    let url = whisper_url(raw);
    let (scheme, rest) = url.split_once("://")?;
    let authority = rest.split(['/', '?', '#']).next()?.to_ascii_lowercase();
    if !scheme.eq_ignore_ascii_case("https") || authority.contains('@') {
        return None;
    }
    let host = crate::disclosure::host(&url).to_ascii_lowercase();
    if host.is_empty() || crate::disclosure::is_loopback(&host) {
        return None;
    }
    let port = authority.rsplit_once(':').map(|(_, p)| p).filter(|p| !p.contains(']'));
    match port {
        None => Some(format!("{authority}:443")),
        Some(p) => p.parse::<u16>().ok().map(|_| authority.clone()),
    }
}

/// What the engine is started with. An empty value leaves that name out.
pub fn environment(s: &Settings, secret: &dyn Fn(&str) -> Option<String>) -> Vec<(String, String)> {
    let mut out = vec![
        ("HANDSFREE_PROVIDER".to_string(), s.model.trim().to_string()),
        ("HANDSFREE_LIVE_PROVIDER".into(), live_model(s)),
        ("HANDSFREE_STT".into(), s.listening.trim().into()),
        ("HANDSFREE_WHISPER_LOCAL_BASE_URL".into(), whisper_url(&s.whisper_url)),
        ("HANDSFREE_STT_REMOTE".into(), s.whisper_allowed.trim().into()),
        ("HANDSFREE_MEETING_MODEL".into(), s.meeting_model.trim().into()),
        ("HANDSFREE_LIVE_REACH".into(), s.reach.clone()),
    ];
    for (id, env, _) in KEYS {
        out.push((env.to_string(), secret(id).unwrap_or_default()));
    }
    out.retain(|(_, v)| !v.is_empty());
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_model_and_its_key_are_asked_for() {
        let none = |_: &str| false;
        let s = Settings::default();
        assert!(setup_needed(&s, &none).unwrap().contains("Pick a model"));
        let s = s.with(&json!({"model": "openai:gpt-6-luna"})).unwrap();
        assert!(setup_needed(&s, &none).unwrap().contains("OpenAI key"));
        assert_eq!(setup_needed(&s, &|k| k == "openai"), None);
        assert!(live_needed(&s, &|k| k == "openai").unwrap().contains("Gemini key"));
        let local = s
            .with(&json!({"model": "ollama:x", "live_model": "local-omni:auto"}))
            .unwrap();
        assert!(setup_needed(&local, &none).is_none() && live_needed(&local, &none).is_none());
    }

    #[test]
    fn a_whisper_server_elsewhere_is_named_as_the_engine_names_it() {
        let url = "https://GPU.example.net:8444/v1";
        assert_eq!(elsewhere(url).as_deref(), Some("gpu.example.net:8444"));
        assert_eq!(
            elsewhere("https://gpu.example.com").as_deref(),
            Some("gpu.example.com:443")
        );
        assert_eq!(
            elsewhere("https://[fd00::1]:8444/v1").as_deref(),
            Some("[fd00::1]:8444")
        );
        let user = format!("https://me:pw{}gpu/v1", '@');
        for here in [
            "",
            "127.0.0.1:8101",
            "https://127.0.0.1:8444/v1",
            "http://gpu:8444/v1",
            "gpu:8444",
            &user,
        ] {
            assert_eq!(elsewhere(here), None, "{here}");
        }
        assert_eq!(whisper_url("127.0.0.1:8101/"), "http://127.0.0.1:8101/v1");

        let s = Settings::default()
            .with(
                &json!({"model": "openai:m", "listening": "whisper-local:whisper-large-v3-turbo", "whisper_url": url,
                "whisper_allowed": "gpu.example.net:8444"}),
            )
            .unwrap();
        let env = environment(&s, &|_| None);
        assert!(env.contains(&("HANDSFREE_WHISPER_LOCAL_BASE_URL".into(), url.into())));
        assert!(env.contains(&("HANDSFREE_STT_REMOTE".into(), "gpu.example.net:8444".into())));
    }

    #[test]
    fn the_engine_gets_keys_and_picks_and_nothing_empty() {
        let s = Settings::default().with(&json!({"model": "openai:m"})).unwrap();
        let env = environment(&s, &|k| (k == "openai").then(|| "sk".into()));
        assert!(env.contains(&("OPENAI_API_KEY".into(), "sk".into())));
        assert!(env.contains(&("HANDSFREE_PROVIDER".into(), "openai:m".into())));
        assert!(!env.iter().any(|(k, _)| k == "HANDSFREE_STT" || k == "GEMINI_API_KEY"));
    }
}
