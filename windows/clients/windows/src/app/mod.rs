//! The Windows app: a bar over everything, captions under it, drawings, the
//! icon by the clock, and the Home window.
//!
//! What it does is in `handsfree_client_core::app`, on a thread of its own.
//! This is only what is seen and clicked. The bar, captions and drawings are
//! painted here (`paint`); Home is a page (`../../ui/home.html`) in Microsoft
//! Edge WebView2, so the bar works without it.

pub mod learned;
pub mod look;
pub mod shortcut;

#[cfg(windows)]
mod host;
#[cfg(windows)]
mod ink;
#[cfg(windows)]
mod paint;
#[cfg(windows)]
mod part;
#[cfg(windows)]
mod pc;
#[cfg(windows)]
mod sound;
#[cfg(windows)]
mod system;
#[cfg(windows)]
mod web;

/// The page of the Home window. Everything it needs is in it.
pub const HOME: &str = include_str!("../../ui/home.html");

/// The app until the user quits it. `quiet`: started at sign-in, so Home stays closed.
pub fn main() -> i32 {
    let quiet = std::env::args().any(|a| a == "--quiet");
    #[cfg(windows)]
    {
        host::run(quiet)
    }
    #[cfg(not(windows))]
    {
        let _ = quiet;
        eprintln!("the Handsfree app runs on Windows only");
        2
    }
}
