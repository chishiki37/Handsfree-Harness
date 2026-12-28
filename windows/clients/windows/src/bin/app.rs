//! The Windows app. No console of its own: what must be said is shown.
#![cfg_attr(windows, windows_subsystem = "windows")]

fn main() {
    std::process::exit(handsfree_windows::app::main());
}
