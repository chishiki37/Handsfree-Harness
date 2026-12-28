//! The programs of this PC: which is in front, which are installed, and
//! opening one. What an `open` line may name is decided in `core::open`; here
//! an app is only ever one Windows lists in its own Start menu.

use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use handsfree_client_core::backend::{Apps, Front, Opened};
use handsfree_client_core::open::{self, What};
use handsfree_client_core::privacy::TargetBinding;
use handsfree_client_core::protocol::Point;
use windows::Win32::Foundation::{HWND, POINT, PROPERTYKEY};
use windows::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoTaskMemFree, CoUninitialize};
use windows::Win32::System::Threading::{OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION};
use windows::Win32::UI::Input::KeyboardAndMouse::{INPUT, INPUT_0, INPUT_MOUSE, MOUSEINPUT, SendInput};
use windows::Win32::UI::Shell::PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow};
use windows::Win32::UI::Shell::{
    ASSOCF_NONE, ASSOCSTR_EXECUTABLE, AssocQueryStringW, BHID_EnumItems, FOLDERID_AppsFolder, FOLDERID_Desktop,
    FOLDERID_Documents, FOLDERID_Downloads, FOLDERID_Music, FOLDERID_Pictures, FOLDERID_Profile, FOLDERID_Public,
    FOLDERID_Videos, IEnumShellItems, IShellItem, IShellItem2, KF_FLAG_DEFAULT, KF_FLAG_DONT_VERIFY,
    SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW, SHGetKnownFolderItem, SHGetKnownFolderPath, SIGDN,
    SIGDN_NORMALDISPLAY, SIGDN_PARENTRELATIVEPARSING, ShellExecuteExW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    ASFW_ANY, AllowSetForegroundWindow, GetCursorPos, GetForegroundWindow, SW_RESTORE, SW_SHOWNOACTIVATE,
    SW_SHOWNORMAL, SetForegroundWindow, ShowWindowAsync,
};
use windows::core::{GUID, HSTRING, Interface, PCWSTR, PWSTR, w};

use super::probe;
use crate::keys::EXTRA_INFO;
use crate::winlist;

/// The list is read again after this long, or when a name is not in it.
const FRESH: Duration = Duration::from_secs(600);
/// An app may take this long to show a window; opening goes on without it.
const COMES_UP: Duration = Duration::from_secs(6);
const MOST: usize = 3000;

const TARGET: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0xb9b4b3fc_2b51_4a42_b5d8_324146afcf25),
    pid: 2, // System.Link.TargetParsingPath
};
const ARGUMENTS: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0x436f2667_14e2_4feb_b30a_146c53b5b674),
    pid: 100, // System.Link.Arguments
};
const APP_ID: PROPERTYKEY = PROPERTYKEY {
    fmtid: GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3),
    pid: 5, // System.AppUserModel.ID
};

/// One app of the Start menu.
#[derive(Debug, Clone, PartialEq)]
struct Installed {
    name: String,
    /// What Windows opens it by, after `shell:AppsFolder\`.
    id: String,
    /// The program it starts, when it is only that program. A web app or a
    /// console page starts a shared program with words of its own.
    program: Option<String>,
}

static KNOWN: Mutex<(Option<Instant>, Vec<Installed>)> = Mutex::new((None, Vec::new()));

/// Work with the shell, on a thread as the shell wants it.
fn shell<R: Send + 'static>(f: impl FnOnce() -> R + Send + 'static) -> Option<R> {
    let done = std::thread::spawn(move || {
        // SAFETY: this thread's own COM, let go of after the work.
        unsafe {
            let up = CoInitializeEx(None, COINIT_APARTMENTTHREADED).is_ok();
            let r = f();
            if up {
                CoUninitialize();
            }
            r
        }
    });
    done.join().ok()
}

/// Text the shell gives away.
fn taken(p: PWSTR) -> String {
    if p.is_null() {
        return String::new();
    }
    // SAFETY: a string the shell allocated for the caller, freed once.
    unsafe {
        let s = p.to_string().unwrap_or_default();
        CoTaskMemFree(Some(p.0 as *const _));
        s
    }
}

fn read_all() -> Vec<Installed> {
    let mut out = Vec::new();
    // SAFETY: shell objects of this thread; every string is freed in `taken`.
    unsafe {
        let Ok(folder) = SHGetKnownFolderItem::<IShellItem>(&FOLDERID_AppsFolder, KF_FLAG_DONT_VERIFY, None) else {
            return out;
        };
        let Ok(all) = folder.BindToHandler::<_, IEnumShellItems>(None, &BHID_EnumItems) else {
            return out;
        };
        while out.len() < MOST {
            let mut one = [None];
            let mut got = 0;
            if all.Next(&mut one, Some(&mut got)).is_err() || got == 0 {
                break;
            }
            let Some(item) = one[0].take() else { break };
            let text = |how: SIGDN| item.GetDisplayName(how).map(taken).unwrap_or_default();
            let (name, id) = (text(SIGDN_NORMALDISPLAY), text(SIGDN_PARENTRELATIVEPARSING));
            let two = item.cast::<IShellItem2>().ok();
            let of = |key: &PROPERTYKEY| -> Option<String> {
                let s = taken(two.as_ref()?.GetString(key).ok()?);
                (!s.trim().is_empty()).then_some(s)
            };
            let target = of(&TARGET);
            if !open::listed(&name, target.as_deref().unwrap_or(&id)) || !open::listed(&name, &id) {
                continue;
            }
            let program = target.filter(|t| t.to_ascii_lowercase().ends_with(".exe") && of(&ARGUMENTS).is_none());
            out.push(Installed { name, id, program });
        }
    }
    out
}

/// The installed apps, read again when they are old or `again` is asked.
fn installed(again: bool) -> Vec<Installed> {
    if let Ok(known) = KNOWN.lock()
        && !again
        && known.0.is_some_and(|t| t.elapsed() < FRESH)
    {
        return known.1.clone();
    }
    let read = shell(read_all).unwrap_or_default();
    if let Ok(mut known) = KNOWN.lock() {
        *known = (Some(Instant::now()), read.clone());
    }
    read
}

/// Their names, for the engine: it matches what people call an app. Written
/// again now and then, as apps come and go; for a thread of its own.
pub fn keep_list(file: &Path) {
    let mut last = String::new();
    loop {
        let mut all = installed(true);
        all.sort_by_key(|a| a.name.to_lowercase());
        all.dedup_by_key(|a| a.name.to_lowercase());
        let names: Vec<_> = all
            .iter()
            .map(|a| serde_json::json!({ "name": a.name, "program": a.program.as_deref().map(stem) }))
            .collect();
        let text = serde_json::json!({ "apps": names }).to_string();
        if !names.is_empty() && text != last && handsfree_client_core::settings::write_whole(file, &text).is_ok() {
            last = text;
        }
        std::thread::sleep(FRESH);
    }
}

fn find(name: &str) -> Option<Installed> {
    [false, true]
        .iter()
        .find_map(|again| open::pick(name, &installed(*again), |a| &a.name).cloned())
}

/// The program's file name without `.exe`: how Private mode and the notes for
/// one app name it.
fn stem(path: &str) -> String {
    let file = path.rsplit(['\\', '/']).next().unwrap_or(path);
    let cut = file.len().saturating_sub(4);
    match file.get(cut..) {
        Some(end) if end.eq_ignore_ascii_case(".exe") => file[..cut].to_string(),
        _ => file.to_string(),
    }
}

/// The id Windows knows a Store app's process by.
fn package_id(pid: u32) -> Option<String> {
    // SAFETY: the handle is closed below; the buffer is as long as said.
    unsafe {
        let p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 256];
        let mut len = buf.len() as u32;
        let got = GetApplicationUserModelId(p, &mut len, Some(PWSTR(buf.as_mut_ptr())));
        let _ = windows::Win32::Foundation::CloseHandle(p);
        (got.is_ok() && len > 1).then(|| String::from_utf16_lossy(&buf[..len as usize - 1]))
    }
}

/// The id a window says it belongs to.
fn window_id(h: HWND) -> Option<String> {
    // SAFETY: reads one property of a window; `to_string` copies it.
    unsafe {
        let store: IPropertyStore = SHGetPropertyStoreForWindow(h).ok()?;
        let s = store.GetValue(&APP_ID).ok()?.to_string();
        (!s.is_empty()).then_some(s)
    }
}

/// A window of a program someone works in, front first: the window, its
/// process and whether it is minimized. Never one of this program.
fn windows_of_people() -> Vec<(isize, u32, bool)> {
    let me = std::process::id();
    probe::raw_windows()
        .into_iter()
        .filter(|w| (w.on_screen() || (w.visible && w.iconic)) && !w.tool && !winlist::is_shell_window(&w.class))
        .filter_map(|w| {
            let (pid, _) = winlist::owner(&w);
            (pid != me && !probe::title(w.hwnd).is_empty()).then_some((w.hwnd, pid, w.iconic))
        })
        .collect()
}

fn named(pid: u32) -> Option<(TargetBinding, String)> {
    let start_time = probe::start_time(pid)?;
    let path = probe::image_path(pid)?;
    // A Store app that is still starting has no name yet.
    (!winlist::is_frame_host_image(&path)).then(|| (TargetBinding { pid, start_time }, stem(&path)))
}

fn in_front() -> Option<(HWND, u32)> {
    // SAFETY: a plain question.
    let h = unsafe { GetForegroundWindow() };
    if h.is_invalid() {
        return None;
    }
    let (pid, _) = probe::owner_of(h);
    Some((h, pid))
}

fn front_app() -> Option<(TargetBinding, String)> {
    if let Some((h, pid)) = in_front()
        && pid != std::process::id()
        && !winlist::is_shell_window(&probe::class_name(h))
    {
        return named(pid);
    }
    // Handsfree itself, or the taskbar: the app under it is the one meant.
    windows_of_people()
        .into_iter()
        .find(|(_, _, small)| !small)
        .and_then(|(_, pid, _)| named(pid))
}

/// Windows lets only the program that got the last input bring a window
/// forward. An empty mouse event, marked as Handsfree's own, is that input.
fn may_come_forward() {
    let nothing = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dwExtraInfo: EXTRA_INFO,
                ..Default::default()
            },
        },
    };
    // SAFETY: one whole record that moves and presses nothing.
    unsafe {
        SendInput(&[nothing], size_of::<INPUT>() as i32);
        let _ = AllowSetForegroundWindow(ASFW_ANY);
    }
}

/// Bring one window forward, or only make it visible.
fn forward(window: isize, small: bool, activate: bool) -> Result<(), String> {
    let h = probe::hwnd(window);
    // SAFETY: calls on another program's window; a stale handle only fails.
    unsafe {
        if small {
            let _ = ShowWindowAsync(h, if activate { SW_RESTORE } else { SW_SHOWNOACTIVATE });
        }
        if !activate {
            return Ok(());
        }
        let end = Instant::now() + Duration::from_millis(1500);
        while Instant::now() < end {
            if GetForegroundWindow() == h {
                return Ok(());
            }
            may_come_forward();
            let _ = SetForegroundWindow(h);
            std::thread::sleep(Duration::from_millis(60));
        }
    }
    Err("open_failed".into())
}

/// `file` goes to the program Windows opens it with.
fn start(file: &str, activate: bool) -> Result<(), String> {
    let file = HSTRING::from(file);
    if activate {
        may_come_forward();
    }
    shell(move || {
        let mut how = SHELLEXECUTEINFOW {
            cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC,
            lpVerb: w!("open"),
            lpFile: PCWSTR(file.as_ptr()),
            nShow: if activate { SW_SHOWNORMAL } else { SW_SHOWNOACTIVATE }.0,
            ..Default::default()
        };
        // SAFETY: the strings outlive the call.
        unsafe { ShellExecuteExW(&mut how) }.is_ok()
    })
    .filter(|ok| *ok)
    .map(|_| ())
    .ok_or_else(|| "open_failed".into())
}

fn known_folder(name: &str) -> Option<String> {
    let id = match name {
        "home" => &FOLDERID_Profile,
        "desktop" => &FOLDERID_Desktop,
        "documents" => &FOLDERID_Documents,
        "downloads" => &FOLDERID_Downloads,
        "pictures" => &FOLDERID_Pictures,
        "music" => &FOLDERID_Music,
        "videos" => &FOLDERID_Videos,
        "public" => &FOLDERID_Public,
        _ => return None,
    };
    // SAFETY: the path is freed in `taken`.
    unsafe { SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, None) }
        .ok()
        .map(taken)
}

fn folder(what: &What) -> Result<String, String> {
    let path = match what {
        What::Known("applications") => return Ok("shell:AppsFolder".into()),
        What::Known(name) => known_folder(name),
        What::Path(p) => match p.strip_prefix('~') {
            Some(rest) => known_folder("home").map(|home| home + rest),
            None => Some(p.clone()),
        },
        _ => None,
    };
    // A folder that is there, never a file: a file could be a program.
    path.filter(|p| Path::new(p).is_dir())
        .ok_or_else(|| "open_not_found".into())
}

/// The program links (or new messages) open in.
fn handler(scheme: PCWSTR) -> Option<String> {
    let mut buf = [0u16; 1024];
    let mut len = buf.len() as u32;
    // SAFETY: the buffer is as long as said; Windows ends the text with 0.
    let got = unsafe {
        AssocQueryStringW(
            ASSOCF_NONE,
            ASSOCSTR_EXECUTABLE,
            scheme,
            w!("open"),
            Some(PWSTR(buf.as_mut_ptr())),
            &mut len,
        )
    };
    (got.is_ok() && len > 1).then(|| stem(&String::from_utf16_lossy(&buf[..len as usize - 1])))
}

/// The windows an installed app has now, front first.
fn running(app: &Installed) -> Option<(isize, bool)> {
    windows_of_people()
        .into_iter()
        .find(|(h, pid, _)| {
            let is = |id: Option<String>| id.is_some_and(|i| i.eq_ignore_ascii_case(&app.id));
            let by_program = app
                .program
                .as_ref()
                .is_some_and(|p| probe::image_path(*pid).is_some_and(|i| i.eq_ignore_ascii_case(p)));
            by_program || is(package_id(*pid)) || is(window_id(probe::hwnd(*h)))
        })
        .map(|(h, _, small)| (h, small))
}

/// Wait until another window is in front than before.
fn comes_up(before: Option<HWND>, most: Duration) -> bool {
    let end = Instant::now() + most;
    while Instant::now() < end {
        if in_front().is_some_and(|(h, pid)| Some(h) != before && pid != std::process::id()) {
            std::thread::sleep(Duration::from_millis(200)); // its first picture
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

#[derive(Default)]
pub struct WinApps;

impl Apps for WinApps {
    fn front(&mut self) -> Option<Front> {
        let mut p = POINT::default();
        // SAFETY: a plain read.
        let _ = unsafe { GetCursorPos(&mut p) };
        Some(Front {
            app: front_app(),
            pointer: Point {
                x: p.x as f64,
                y: p.y as f64,
            },
        })
    }

    fn is(&mut self, name: &str, app: &str) -> bool {
        let Some(found) = find(name) else { return false };
        if let Some(program) = &found.program {
            return open::same_name(&stem(program), app);
        }
        // A Store app has no path here: ask one that runs.
        running(&found).is_some_and(|(h, _)| {
            let (pid, _) = probe::owner_of(probe::hwnd(h));
            probe::image_path(pid).is_some_and(|p| open::same_name(&stem(&p), app))
        })
    }

    fn takes_links(&mut self, app: &str, draft: bool) -> bool {
        let scheme = if draft { w!("mailto") } else { w!("https") };
        handler(scheme).is_some_and(|h| open::same_name(&h, app))
    }

    fn bring(&mut self, target: TargetBinding, activate: bool) -> Result<(), String> {
        let (window, _, small) = windows_of_people()
            .into_iter()
            .find(|(_, pid, _)| *pid == target.pid && probe::start_time(*pid) == Some(target.start_time))
            .ok_or("open_not_found")?;
        forward(window, small, activate)
    }

    fn open(&mut self, what: &What, activate: bool) -> Result<Opened, String> {
        let before = in_front().map(|(h, _)| h);
        let (kind, wait) = match what {
            What::App(name) => {
                let Some(app) = find(name) else {
                    // Not in the Start menu, but it runs: a program on its own.
                    let (window, small) = windows_of_people()
                        .into_iter()
                        .find(|(_, pid, _)| probe::image_path(*pid).is_some_and(|p| open::same_name(&stem(&p), name)))
                        .map(|(h, _, small)| (h, small))
                        .ok_or("open_not_found")?;
                    forward(window, small, activate)?;
                    return Ok(Opened {
                        kind: "app",
                        app: activate.then(front_app).flatten().map(|(_, n)| n),
                    });
                };
                match running(&app) {
                    Some((window, small)) => {
                        forward(window, small, activate)?;
                        ("app", Duration::ZERO)
                    }
                    None => {
                        start(&format!("shell:AppsFolder\\{}", app.id), activate)?;
                        ("app", COMES_UP)
                    }
                }
            }
            What::Known(_) | What::Path(_) => {
                start(&folder(what)?, activate)?;
                ("folder", COMES_UP)
            }
            // A browser in front already only gets a new tab.
            What::Link(url) => {
                start(url, activate)?;
                ("url", COMES_UP / 3)
            }
            What::Draft(url) => {
                start(url, activate)?;
                ("draft", COMES_UP)
            }
        };
        let came = wait.is_zero() || (activate && comes_up(before, wait)) || kind == "url";
        Ok(Opened {
            kind,
            app: (activate && came).then(front_app).flatten().map(|(_, n)| n),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_program_is_named_without_its_folder_and_ending() {
        assert_eq!(stem(r"C:\Program Files\Google\Chrome\Application\chrome.exe"), "chrome");
        assert_eq!(stem("WINWORD.EXE"), "WINWORD");
        assert_eq!(stem("odd"), "odd");
        assert_eq!(stem("é"), "é");
    }
}
