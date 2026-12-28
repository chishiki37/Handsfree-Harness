//! Where the engine shows what it learned: a page of its own on this PC, at
//! an address and with a key that change each time it starts (page.json).

/// The page's address, and the start of every address it may lead to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Address {
    pub url: String,
    pub within: String,
    pub port: u16,
}

/// Reads page.json. None: not there, broken, or not a page of this PC.
pub fn address(json: &str) -> Option<Address> {
    let read: serde_json::Value = serde_json::from_str(json).ok()?;
    let rest = read["url"].as_str()?.strip_prefix("http://127.0.0.1:")?;
    let (port, key) = rest.split_once("/#")?;
    let port: u16 = port.parse().ok().filter(|p| *p > 0)?;
    let plain = !key.is_empty() && key.chars().all(|c| c.is_ascii_alphanumeric() || "-_".contains(c));
    let within = format!("http://127.0.0.1:{port}/");
    plain.then(|| Address {
        url: format!("{within}?app#{key}"), // ?app: this window has the title already
        within,
        port,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_page_of_this_pc_is_shown() {
        let a = address(r#"{"url": "http://127.0.0.1:51234/#aB-_9"}"#).unwrap();
        assert_eq!(a.url, "http://127.0.0.1:51234/?app#aB-_9");
        assert_eq!((a.within.as_str(), a.port), ("http://127.0.0.1:51234/", 51234));
        for no in [
            "",
            "{}",
            r#"{"url": 1}"#,
            r#"{"url": "https://127.0.0.1:1/#k"}"#,
            r#"{"url": "http://127.0.0.1.evil.com:1/#k"}"#,
            r#"{"url": "http://127.0.0.1:1@evil.com/#k"}"#,
            r#"{"url": "http://evil.com/#k"}"#,
            r#"{"url": "http://127.0.0.1:0/#k"}"#,
            r#"{"url": "http://127.0.0.1:99999/#k"}"#,
            r#"{"url": "http://127.0.0.1:80/#"}"#,
            r#"{"url": "http://127.0.0.1:80/x#k"}"#,
        ] {
            assert_eq!(address(no), None, "{no}");
        }
    }
}
