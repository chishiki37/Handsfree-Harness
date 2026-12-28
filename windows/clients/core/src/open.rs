//! What `open "..."` means: an app, an existing folder, or a link. The same
//! rules as the Mac app's (`HandsfreeCore/OpenTarget.swift`): never a file, a
//! program or a script, and only links a browser or a mail app takes.

/// What to open. The words are the engine's; nothing here ran yet.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum What {
    App(String),
    /// A folder of the user's, by the name everyone knows it by.
    Known(&'static str),
    /// A folder by its path: `C:\...` or `~\...`.
    Path(String),
    Link(String),
    /// A new message, never sent: `mailto:`.
    Draft(String),
}

const KNOWN: [&str; 9] = [
    "home",
    "desktop",
    "documents",
    "downloads",
    "pictures",
    "music",
    "videos",
    "public",
    "applications",
];
const MOST: usize = 200;

/// Reads the text of an `open` line. Err: the protocol's error for it.
pub fn read(text: &str) -> Result<What, String> {
    let t = text.trim();
    if t.is_empty() || t.chars().count() > MOST || t.chars().any(char::is_control) {
        return Err("open_not_found".into());
    }
    let low = t.to_lowercase();
    match low.as_str() {
        "~" | "home folder" => return Ok(What::Known("home")),
        "movies" => return Ok(What::Known("videos")),
        _ => {}
    }
    if let Some(name) = KNOWN.iter().find(|k| **k == low) {
        return Ok(What::Known(name));
    }
    let b = t.as_bytes();
    let drive = b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && matches!(b[2], b'\\' | b'/');
    if drive || t.starts_with("~/") || t.starts_with("~\\") {
        return path(t);
    }
    // Another computer's folder is no folder of this one: opening it would
    // show that computer who asks.
    if t.starts_with("\\\\") || t.starts_with("//") || t.starts_with('/') {
        return Err("open_not_found".into());
    }
    if let Some((scheme, rest)) = scheme(t) {
        return link(t, &scheme, rest);
    }
    let name = t
        .strip_suffix(".exe")
        .or(t.strip_suffix(".EXE"))
        .or(t.strip_suffix(".app"))
        .unwrap_or(t);
    // A name, never a place or a pattern.
    if name.is_empty() || name.contains(['\\', '/', '*', '?', '"', '<', '>', '|', '%']) {
        return Err("open_not_found".into());
    }
    Ok(What::App(name.to_string()))
}

fn path(t: &str) -> Result<What, String> {
    let inside = &t[2..];
    // `..` leads elsewhere than it says; a second colon names a hidden stream.
    // `name.{…}` is a folder Windows shows as something else.
    if inside.contains(".{")
        || inside.split(['\\', '/']).any(|p| p == "..")
        || inside.contains([':', '*', '?', '"', '<', '>', '|'])
    {
        return Err("open_not_found".into());
    }
    Ok(What::Path(t.replace('/', "\\")))
}

/// `https` of "https://…" and `mailto` of "mailto:…". A name with a colon and
/// a space ("Note: x") has none.
fn scheme(t: &str) -> Option<(String, &str)> {
    let (s, rest) = t.split_once(':')?;
    let ok = s.len() >= 2
        && s.starts_with(|c: char| c.is_ascii_alphabetic())
        && s.chars().all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c))
        && !rest.starts_with(' ');
    ok.then(|| (s.to_ascii_lowercase(), rest))
}

fn link(t: &str, scheme: &str, rest: &str) -> Result<What, String> {
    let bad = || Err("open_invalid_url".to_string());
    if t.contains(['\\', '"', '<', '>', '`']) || t.chars().any(char::is_whitespace) {
        return if matches!(scheme, "http" | "https" | "mailto") {
            bad()
        } else {
            Err("open_scheme_refused".into())
        };
    }
    match scheme {
        "http" | "https" => {
            let Some(rest) = rest.strip_prefix("//") else {
                return bad();
            };
            let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
            if host_ok(&rest[..end]) {
                Ok(What::Link(t.to_string()))
            } else {
                bad()
            }
        }
        "mailto" => {
            let (to, query) = rest.split_once('?').unwrap_or((rest, ""));
            let one = to.split('@').count() == 2
                && !to.starts_with('@')
                && !to.ends_with('@')
                && !to.contains([',', ';', '%', '/', ':']);
            let fields = query.split('&').filter(|q| !q.is_empty()).all(|q| {
                let name = q.split('=').next().unwrap_or_default().to_ascii_lowercase();
                matches!(name.as_str(), "subject" | "body")
            });
            if one && fields && !query.contains('?') {
                Ok(What::Draft(t.to_string()))
            } else {
                bad()
            }
        }
        _ => Err("open_scheme_refused".into()),
    }
}

/// A host, and a port when there is one. A name and password before it are refused.
fn host_ok(at: &str) -> bool {
    if at.contains('@') || at.contains('%') {
        return false;
    }
    let (host, port) = if let Some(six) = at.strip_prefix('[') {
        let Some((host, after)) = six.split_once(']') else {
            return false;
        };
        if host.parse::<std::net::Ipv6Addr>().is_err() {
            return false;
        }
        match after {
            "" => return true,
            p => ("v6", p.strip_prefix(':')),
        }
    } else {
        match at.split_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (at, Some("80")),
        }
    };
    let host_fine = !host.is_empty()
        && host.len() <= 253
        && host
            .trim_end_matches('.')
            .split('.')
            .all(|l| !l.is_empty() && l.len() <= 63 && l.chars().all(|c| c.is_alphanumeric() || c == '-' || c == '_'));
    host_fine && port.is_some_and(|p| p.parse::<u16>().is_ok_and(|n| n > 0))
}

/// Two names of one program: `Notepad` is `notepad.exe`.
pub fn same_name(a: &str, b: &str) -> bool {
    let plain = |s: &str| {
        let s = s.trim().to_lowercase();
        s.strip_suffix(".exe").unwrap_or(&s).to_string()
    };
    plain(a) == plain(b)
}

/// Which of the installed apps is called `want`: by its whole name, else the
/// only one with every word of it ("chrome" for "Google Chrome"). None: none, or
/// more than one could be meant.
pub fn pick<'a, T>(want: &str, apps: &'a [T], name: impl Fn(&T) -> &str) -> Option<&'a T> {
    let low = want.trim().to_lowercase();
    if let Some(a) = apps.iter().find(|a| name(a).to_lowercase() == low) {
        return Some(a);
    }
    let words = |s: &str| -> Vec<String> {
        s.to_lowercase()
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .map(str::to_string)
            .collect()
    };
    let wanted = words(want);
    if wanted.is_empty() {
        return None;
    }
    let mut fits = apps.iter().filter(|a| {
        let has = words(name(a));
        wanted.iter().all(|w| has.contains(w))
    });
    let first = fits.next()?;
    fits.next().is_none().then_some(first)
}

/// Not an app to open for someone: what removes programs, and pages and
/// scripts that sit between the programs of the Start menu.
pub fn listed(name: &str, id: &str) -> bool {
    let (n, i) = (name.trim().to_lowercase(), id.trim().to_lowercase());
    let first = n.split_whitespace().next().unwrap_or_default();
    const NOT: [&str; 17] = [
        ".chm", ".txt", ".html", ".htm", ".pdf", ".url", ".bat", ".cmd", ".ps1", ".vbs", ".js", ".hta", ".reg", ".rtf",
        ".md", ".docx", ".hlp",
    ];
    !n.is_empty()
        && !matches!(first, "uninstall" | "uninstaller" | "remove")
        && !n.ends_with(" uninstall")
        && !i.contains("://")
        && !i.starts_with("mailto:")
        && !NOT.iter().any(|e| i.ends_with(e))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn apps_folders_and_links_are_told_apart() {
        let app = |s: &str| Ok(What::App(s.into()));
        assert_eq!(read("Notepad"), app("Notepad"));
        assert_eq!(read(" notepad.exe "), app("notepad"));
        assert_eq!(read("Visual Studio Code"), app("Visual Studio Code"));
        assert_eq!(read("Downloads"), Ok(What::Known("downloads")));
        assert_eq!(read("movies"), Ok(What::Known("videos")));
        assert_eq!(read("~"), Ok(What::Known("home")));
        assert_eq!(read("~/Work/Plans"), Ok(What::Path("~\\Work\\Plans".into())));
        assert_eq!(read("C:\\Work"), Ok(What::Path("C:\\Work".into())));
        for ok in [
            "https://example.com",
            "http://localhost:8080/a?b=c#d",
            "https://[::1]:3000/",
            "https://a.b-c.co.uk/x@y",
        ] {
            assert_eq!(read(ok), Ok(What::Link(ok.into())), "{ok}");
        }
        assert!(matches!(
            read("mailto:sam@example.com?subject=Hi&body=There"),
            Ok(What::Draft(_))
        ));
    }

    #[test]
    fn nothing_else_opens() {
        for (text, why) in [
            ("file:///C:/Windows/System32/cmd.exe", "open_scheme_refused"),
            ("javascript:alert(1)", "open_scheme_refused"),
            ("ms-settings:privacy", "open_scheme_refused"),
            ("shell:startup", "open_scheme_refused"),
            ("search-ms:query=x&crumb=location:\\\\evil", "open_scheme_refused"),
            ("https:example.com", "open_invalid_url"),
            ("https://", "open_invalid_url"),
            ("https://user:pw@example.com", "open_invalid_url"),
            ("https://example.com\\@evil.com", "open_invalid_url"),
            ("https://example.com:0/", "open_invalid_url"),
            ("https://exa mple.com", "open_invalid_url"),
            ("https://a..b", "open_invalid_url"),
            ("mailto:a@b.c,d@e.f", "open_invalid_url"),
            ("mailto:a@b.c?attach=C:/x", "open_invalid_url"),
            ("\\\\evil\\share", "open_not_found"),
            ("//evil/share", "open_not_found"),
            ("/etc", "open_not_found"),
            ("..\\x", "open_not_found"),
            ("C:\\Work\\..\\Windows", "open_not_found"),
            ("C:\\Work:stream", "open_not_found"),
            ("C:\\Work.{21EC2020-3AEA-1069-A2DD-08002B30309D}", "open_not_found"),
            ("%APPDATA%", "open_not_found"),
            ("a\nb", "open_not_found"),
            ("", "open_not_found"),
        ] {
            assert_eq!(read(text), Err(why.into()), "{text:?}");
        }
        assert!(read(&"a".repeat(201)).is_err());
    }

    #[test]
    fn an_app_is_found_by_its_name_or_by_a_word_only_it_has() {
        let apps = [
            "Google Chrome",
            "Word",
            "WordPad",
            "Visual Studio Code",
            "Visual Studio 2026",
        ];
        let find = |w: &str| pick(w, &apps, |a| a).copied();
        assert_eq!(find("word"), Some("Word"));
        assert_eq!(find("chrome"), Some("Google Chrome"));
        assert_eq!(find("Visual Studio"), None, "two could be meant");
        assert_eq!(find("studio code"), Some("Visual Studio Code"));
        assert_eq!(find("Excel"), None);
        assert_eq!(find("..."), None);
    }

    #[test]
    fn what_removes_programs_and_pages_are_not_listed() {
        assert!(listed("Notepad", "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"));
        assert!(listed("Google Chrome", "Chrome"));
        assert!(!listed("Uninstall Foo", "{x}\\Foo\\unins000.exe"));
        assert!(!listed("Foo Website", "https://foo.example/"));
        assert!(!listed("Foo Help", "{x}\\Foo\\foo.chm"));
        assert!(!listed("Set up", "{x}\\Foo\\setup.ps1"));
    }
}
