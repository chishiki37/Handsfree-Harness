//! "Ctrl+Alt+Space" to what RegisterHotKey takes.

pub const ALT: u32 = 1;
pub const CTRL: u32 = 2;
pub const SHIFT: u32 = 4;

/// Modifiers and the virtual key. None: not a shortcut, or one that would
/// take a plain key away from every app.
pub fn parse(text: &str) -> Option<(u32, u16)> {
    let mut mods = 0;
    let mut key = None;
    for part in text.split('+').map(str::trim) {
        match part.to_ascii_lowercase().as_str() {
            "ctrl" => mods |= CTRL,
            "alt" => mods |= ALT,
            "shift" => mods |= SHIFT,
            _ if key.is_some() => return None,
            "space" => key = Some(0x20),
            k if k.len() == 1 && k.as_bytes()[0].is_ascii_alphanumeric() => {
                key = Some(k.as_bytes()[0].to_ascii_uppercase() as u16);
            }
            k => {
                let n: u16 = k.strip_prefix('f')?.parse().ok()?;
                key = (1..=24).contains(&n).then_some(0x6F + n);
                key?;
            }
        }
    }
    let key = key?;
    let function = (0x70..=0x87).contains(&key);
    (mods & (CTRL | ALT) != 0 || function).then_some((mods, key))
}

#[cfg(test)]
mod tests {
    use super::*;
    use handsfree_client_core::settings::SHORTCUTS;

    #[test]
    fn shortcuts_are_read_and_plain_keys_refused() {
        assert_eq!(parse("Ctrl+Alt+Space"), Some((CTRL | ALT, 0x20)));
        assert_eq!(parse("ctrl + shift + k"), Some((CTRL | SHIFT, 0x4B)));
        assert_eq!(parse("F9"), Some((0, 0x78)));
        for no in [
            "", "A", "Shift+A", "Ctrl", "Ctrl+A+B", "Ctrl+F25", "Ctrl+Fx", "Win+L", "Ctrl+é",
        ] {
            assert_eq!(parse(no), None, "{no}");
        }
        for (name, keys) in SHORTCUTS.iter().filter(|(_, k)| !k.is_empty()) {
            assert!(parse(keys).is_some(), "{name}");
        }
    }
}
