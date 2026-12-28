//! Asks the user before a step the engine's safety check stopped: a message
//! box over everything, with Cancel as the button Enter and Esc press.

use std::sync::mpsc::{RecvTimeoutError, channel};
use std::time::Duration;

use windows::Win32::Foundation::{LPARAM, WPARAM};
use windows::Win32::UI::WindowsAndMessaging::{
    FindWindowW, GetForegroundWindow, IDOK, MB_DEFBUTTON2, MB_ICONQUESTION, MB_ICONWARNING, MB_OKCANCEL,
    MB_SETFOREGROUND, MB_SYSTEMMODAL, MESSAGEBOX_STYLE, MessageBoxW, PostMessageW, SetForegroundWindow, WM_CLOSE,
};
use windows::core::{HSTRING, PCWSTR};

use super::probe;

const TITLE: &str = "Handsfree asks";

/// A question of Handsfree itself, with OK and Cancel. Enter and Esc are no, and
/// so is no answer in two minutes.
pub fn question(text: &str) -> bool {
    show(text, 120.0, MB_OKCANCEL | MB_ICONQUESTION)
}

/// True only for a click on OK within `seconds`; after that the box closes
/// itself, which is a no. The window that was in front comes back.
pub fn confirm(summary: &str, seconds: f64) -> bool {
    show(
        &crate::question(summary),
        seconds.clamp(1.0, 60.0),
        MB_OKCANCEL | MB_ICONWARNING,
    )
}

/// Close the box that is open, which is a no.
pub fn close() {
    // SAFETY: a lookup by title, and WM_CLOSE only to a window of this process.
    unsafe {
        if let Ok(h) = FindWindowW(PCWSTR::null(), &HSTRING::from(TITLE))
            && probe::pid_of(h) == std::process::id()
        {
            let _ = PostMessageW(Some(h), WM_CLOSE, WPARAM(0), LPARAM(0));
        }
    }
}

fn show(text: &str, seconds: f64, style: MESSAGEBOX_STYLE) -> bool {
    let (title, text) = (HSTRING::from(TITLE), HSTRING::from(text));
    let (answered, waiting) = channel::<()>();
    let closer = std::thread::spawn(move || {
        if waiting.recv_timeout(Duration::from_secs_f64(seconds)) != Err(RecvTimeoutError::Timeout) {
            return false;
        }
        close();
        true
    });
    // SAFETY: plain calls; the strings outlive the box.
    let clicked = unsafe {
        let before = GetForegroundWindow();
        let clicked = MessageBoxW(
            None,
            &text,
            &title,
            style | MB_DEFBUTTON2 | MB_SYSTEMMODAL | MB_SETFOREGROUND,
        );
        let _ = SetForegroundWindow(before);
        clicked == IDOK
    };
    drop(answered);
    let late = closer.join().unwrap_or(true);
    clicked && !late
}
