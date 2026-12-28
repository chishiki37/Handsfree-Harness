//! The real Windows backends. Compiled on Windows only; every decision they
//! make lives in the OS-neutral modules next to this one, tested on any OS.

pub mod apps;
pub mod ask;
pub mod ax;
pub mod capture;
pub mod input;
pub mod jpeg;
pub mod mic;
pub mod monitor;
pub mod probe;
pub mod watch;

use handsfree_client_core::backend::Backends;
use handsfree_client_core::privacy::TargetBinding;
use windows::Win32::System::ApplicationInstallationAndServicing::{ACTCTXW, ActivateActCtx, CreateActCtxW};
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx};
use windows::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows::Win32::UI::HiDpi::{DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext};
use windows::core::{PCWSTR, w};

use crate::winlist;

/// Once per process, on the thread that runs the session: per-monitor DPI
/// awareness (every coordinate is a physical pixel) and a COM apartment.
pub fn init() -> Result<(), String> {
    // SAFETY: process-wide settings, called before any window or COM object.
    unsafe {
        // Fails when already set (by a manifest): fine either way.
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let hr = CoInitializeEx(None, COINIT_MULTITHREADED);
        if hr.is_err() {
            return Err(format!("COM: {}", windows::core::Error::from(hr)));
        }
    }
    modern_boxes();
    Ok(())
}

/// Buttons of this thread's boxes in the look of the Windows it runs on. The
/// program has no manifest that asks for them, so shell32's is borrowed;
/// without it the boxes work and look old.
pub fn modern_boxes() {
    const DIRECTORY_AND_RESOURCE: u32 = 4 | 8; // ACTCTX_FLAG_ASSEMBLY_DIRECTORY_VALID, _RESOURCE_NAME_VALID
    let mut system = [0u16; 260];
    // SAFETY: the buffer is as long as the call is told.
    unsafe { GetSystemDirectoryW(Some(&mut system)) };
    let ask = ACTCTXW {
        cbSize: size_of::<ACTCTXW>() as u32,
        dwFlags: DIRECTORY_AND_RESOURCE,
        lpSource: w!("shell32.dll"),
        lpAssemblyDirectory: PCWSTR(system.as_ptr()),
        lpResourceName: PCWSTR(124 as *const u16),
        ..Default::default()
    };
    // SAFETY: the strings outlive the call; the context stays on for this thread's life.
    unsafe {
        if let Ok(context) = CreateActCtxW(&ask) {
            let mut cookie = 0;
            let _ = ActivateActCtx(Some(context), &mut cookie);
        }
    }
}

/// The app instance for `--private NAME`: the process of the topmost visible
/// window whose executable is NAME.exe (a Store app's through its frame).
/// When none matches, the error lists the windows that were considered.
pub fn find_target(name: &str) -> Result<TargetBinding, String> {
    winlist::find_target_in(
        &probe::raw_windows(),
        name,
        &probe::memo_start_time(),
        &probe::image_path,
        &probe::title,
    )
}

/// Names of the apps with a window now, as `find_target` takes them.
pub fn open_apps() -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    for w in probe::raw_windows().iter().filter(|w| w.on_screen() || w.iconic) {
        let (pid, _) = winlist::owner(w);
        if pid == std::process::id() || w.tool || probe::title(w.hwnd).is_empty() {
            continue;
        }
        let Some(path) = probe::image_path(pid) else { continue };
        let file = path.rsplit(['\\', '/']).next().unwrap_or_default();
        let name = file.strip_suffix(".exe").unwrap_or(file).to_string();
        let known = out.iter().any(|n| n.eq_ignore_ascii_case(&name));
        if !known && probe::start_time(pid).is_some() && winlist::refusal(&name).is_none() {
            out.push(name);
        }
    }
    out.sort_by_key(|n| n.to_ascii_lowercase());
    out
}

/// [`backends`] for the app: its input leaves the app's own windows alone.
pub fn app_backends(target: Option<TargetBinding>, background: bool) -> Result<Backends, String> {
    Ok(Backends {
        input: Box::new(input::WinInput::for_app()),
        ..backends(target, background)?
    })
}

/// Capture, UI Automation, input and the process probe. `target` is the
/// bound instance in Private mode; None for full screen.
pub fn backends(target: Option<TargetBinding>, background: bool) -> Result<Backends, String> {
    Ok(Backends {
        capture: Box::new(capture::WinCapture::new(target)?),
        ax: Box::new(ax::WinAx::new(background)?),
        input: Box::new(input::WinInput::new()),
        probe: Box::new(probe::WinProbe),
        apps: Box::new(apps::WinApps),
    })
}
