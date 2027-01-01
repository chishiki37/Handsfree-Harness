//! The windows of the app and their message loop: the bar, the words under
//! it, tooltips, drawings, the icon by the clock, shortcuts, and Home.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Mutex;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::time::{Duration, Instant};

use handsfree_client_core::app::{App, Cmd, Paths, State};
use handsfree_client_core::draw::Draw;
use handsfree_client_core::product;
use serde_json::{Value, json};
use windows::Win32::Foundation::{
    COLORREF, ERROR_ALREADY_EXISTS, GetLastError, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM,
};
use windows::Win32::Graphics::Dwm::{DWMWA_USE_IMMERSIVE_DARK_MODE, DwmFlush, DwmSetWindowAttribute};
use windows::Win32::Graphics::Gdi::{
    CLEARTYPE_QUALITY, CreateFontW, CreateSolidBrush, DEFAULT_CHARSET, DeleteObject, FW_NORMAL, GetMonitorInfoW,
    HBRUSH, HDC, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint, SetBkColor, SetTextColor,
};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, GetDpiForMonitor, MDT_EFFECTIVE_DPI, SetProcessDpiAwarenessContext,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, HOT_KEY_MODIFIERS, MOD_NOREPEAT, RegisterHotKey, ReleaseCapture, SetCapture, SetFocus, TME_LEAVE,
    TRACKMOUSEEVENT, TrackMouseEvent, UnregisterHotKey, VK_ESCAPE, VK_RETURN,
};
use windows::Win32::UI::Shell::{
    NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW, Shell_NotifyIconW,
};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{HSTRING, PCWSTR, w};

use super::ink::Sheet;
use super::learned::{self, Address};
use super::look::{self, Does, Hit, Palette};
use super::paint::{Lay, Picture, Weight};
use super::part::{self, Pick};
use super::web::{Shows, Web};
use super::{HOME, paint, pc, shortcut, sound, system};

/// What the session's thread tells the windows.
pub enum Note {
    State(Box<State>),
    /// News for the page, as JSON.
    News(String),
    Aside,
    Draw(Draw),
    /// The user is to draw a part of this display.
    Pick([i32; 4]),
    /// The session is over; why, when it was not asked to be.
    Ended(Option<String>),
}

const WM_NOTE: u32 = WM_APP + 1;
const WM_TRAY: u32 = WM_APP + 2;
/// Another start of the app: show this one.
const WM_AGAIN: u32 = WM_APP + 3;
const WM_PAGE: u32 = WM_APP + 4;

const TICK: usize = 1; // the bar moves: dots, the voice
const TIP: usize = 2; // the pointer rests
const FADE: usize = 3; // words and drawings go
const HELD: usize = 4; // the talk keys are down
const PICKED: usize = 5; // a part was drawn, and its picture is on its way
const LEARN: usize = 6; // the engine's page may have come or moved

/// Room around the bar for its shadow, in points.
const M: f32 = 8.0;

static LINE: Mutex<Option<(Sender<Note>, isize)>> = Mutex::new(None);

/// From any thread.
pub fn tell(note: Note) {
    if let Ok(line) = LINE.lock()
        && let Some((tx, hwnd)) = line.as_ref()
        && tx.send(note).is_ok()
    {
        // SAFETY: only wakes the windows' thread.
        let _ = unsafe { PostMessageW(Some(HWND(*hwnd as *mut _)), WM_NOTE, WPARAM(0), LPARAM(0)) };
    }
}

thread_local! {
    static HOST: RefCell<Option<Host>> = const { RefCell::new(None) };
    /// What the page said, until the loop comes to it.
    static PAGE: RefCell<Vec<String>> = const { RefCell::new(Vec::new()) };
}

struct Caption {
    text: String,
    you: bool,
    until: Instant,
}

/// The engine's page of what it learned, next to Home's own menu.
#[derive(Default)]
struct Learned {
    web: Option<Web>,
    address: Option<Address>,
    /// Where it begins, in pixels from the window's left. None: not wanted now.
    left: Option<i32>,
    up: bool,
    tried: Option<Instant>,
}

struct Host {
    main: HWND,
    bar: HWND,
    words: HWND,
    tip: HWND,
    ink: HWND,
    /// The dimmed screen to draw a part on, and the frame around that part.
    picker: HWND,
    mark: HWND,
    home: HWND,
    frame: HWND,
    edit: HWND,
    edit_back: HBRUSH,
    notes: Receiver<Note>,
    tx: Sender<Cmd>,
    state: State,
    page: String,
    palette: Palette,
    dark: bool,
    scale: f32,
    work: [i32; 4],
    /// The bar's top left corner, without the room for its shadow.
    at: [i32; 2],
    view: Option<look::Bar>,
    over: Option<Hit>,
    pressed: Option<(POINT, [i32; 2], bool)>,
    typing: bool,
    /// The window that was in front before.
    before: HWND,
    caption: Option<Caption>,
    seen: u64,
    sheet: Sheet,
    web: Option<Web>,
    learned: Learned,
    pick: Option<Pick>,
    /// A part was drawn. True: from Home, which comes back after it.
    picked: Option<bool>,
    keys: BTreeMap<String, String>,
    taken: BTreeMap<String, String>,
    talk_key: Option<u16>,
    visible: Option<bool>,
    tray: Option<(HICON, String)>,
    began: Instant,
    ending: bool,
}

const NAMES: [&str; 9] = ["talk", "open", "live", "mute", "fresh", "aloud", "stop", "part", "hush"];

fn wide<const N: usize>(text: &str) -> [u16; N] {
    let mut out = [0; N];
    for (to, c) in out.iter_mut().take(N - 1).zip(text.encode_utf16()) {
        *to = c;
    }
    out
}

fn class() -> PCWSTR {
    w!("HandsfreeWindow")
}

pub fn run(quiet: bool) -> i32 {
    match start(quiet) {
        Ok(()) => 0,
        Err(why) => {
            box_of_its_own(why);
            1
        }
    }
}

/// A message that waits for nobody: the windows go on.
fn box_of_its_own(text: String) {
    let shown = std::thread::spawn(move || {
        crate::win::modern_boxes();
        // SAFETY: the strings outlive the box.
        unsafe {
            MessageBoxW(
                None,
                &HSTRING::from(text),
                &HSTRING::from(product::NAME),
                MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND,
            )
        };
    });
    // Only an app that has no windows waits for it.
    if HOST.with(|h| h.try_borrow().is_ok_and(|h| h.is_none())) {
        let _ = shown.join();
    }
}

fn start(quiet: bool) -> Result<(), String> {
    // SAFETY: the set-up of this thread and its windows; every handle made
    // here lives until the process ends.
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let name = HSTRING::from(format!("Local\\{}", product::NAME));
        let _one = CreateMutexW(None, false, &name).map_err(|e| e.to_string())?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            if let Ok(h) = FindWindowW(class(), w!("main")) {
                let mut pid = 0;
                GetWindowThreadProcessId(h, Some(&mut pid));
                let _ = AllowSetForegroundWindow(pid);
                let _ = PostMessageW(Some(h), WM_AGAIN, WPARAM(0), LPARAM(0));
            }
            return Ok(());
        }
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        paint::start()?;
        let module = GetModuleHandleW(None).map_err(|e| e.to_string())?;
        let wc = WNDCLASSW {
            style: CS_DBLCLKS,
            lpfnWndProc: Some(proc),
            hInstance: module.into(),
            hCursor: LoadCursorW(None, IDC_ARROW).unwrap_or_default(),
            lpszClassName: class(),
            ..Default::default()
        };
        if RegisterClassW(&wc) == 0 {
            return Err("Handsfree cannot make its windows".into());
        }
        let make = |ex: WINDOW_EX_STYLE, style: WINDOW_STYLE, title: PCWSTR| {
            CreateWindowExW(
                ex,
                class(),
                title,
                style,
                0,
                0,
                0,
                0,
                None,
                None,
                Some(module.into()),
                None,
            )
            .map_err(|e| format!("window: {e}"))
        };
        let main = make(WINDOW_EX_STYLE(0), WS_POPUP, w!("main"))?;
        // Over everything, and never taking the keyboard from the app in front.
        let float = WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE;
        let bar = make(float, WS_POPUP, w!("Handsfree"))?;
        let words = make(float | WS_EX_TRANSPARENT, WS_POPUP, w!("Handsfree captions"))?;
        let tip = make(float | WS_EX_TRANSPARENT, WS_POPUP, w!("Handsfree tip"))?;
        let ink = make(float | WS_EX_TRANSPARENT, WS_POPUP, w!("Handsfree drawings"))?;
        let mark = make(float | WS_EX_TRANSPARENT, WS_POPUP, w!("Handsfree selected part"))?;
        // This one takes the pointer and Esc while it is there.
        let picker = make(
            WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
            WS_POPUP,
            w!("Select a part of the screen"),
        )?;
        let frame = make(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, WS_POPUP, w!("Type a command"))?;
        let edit_style = WINDOW_STYLE(ES_AUTOHSCROLL as u32) | WS_CHILD | WS_VISIBLE;
        let edit = CreateWindowExW(
            WINDOW_EX_STYLE(0),
            w!("EDIT"),
            None,
            edit_style,
            0,
            0,
            10,
            10,
            Some(frame),
            None,
            Some(module.into()),
            None,
        )
        .map_err(|e| format!("window: {e}"))?;
        let home = make(
            WINDOW_EX_STYLE(0),
            WS_OVERLAPPEDWINDOW,
            PCWSTR(HSTRING::from(product::NAME).as_ptr()),
        )?;
        let _ = SetWindowTextW(home, &HSTRING::from(product::NAME));
        for (which, size) in [(ICON_SMALL, SM_CXSMICON), (ICON_BIG, SM_CXICON)] {
            let icon = system::app_icon(GetSystemMetrics(size));
            SendMessageW(
                home,
                WM_SETICON,
                Some(WPARAM(which as usize)),
                Some(LPARAM(icon.0 as isize)),
            );
        }

        let (tx, rx) = channel::<Cmd>();
        let (note_tx, notes) = channel::<Note>();
        *LINE.lock().map_err(|_| "windows: poisoned")? = Some((note_tx, main.0 as isize));
        let dark = system::dark();
        let palette = if dark { look::DARK } else { look::LIGHT };
        HOST.set(Some(Host {
            main,
            bar,
            words,
            tip,
            ink,
            picker,
            mark,
            home,
            frame,
            edit,
            edit_back: CreateSolidBrush(rgb(palette.surface)),
            notes,
            tx,
            state: State::default(),
            page: String::new(),
            palette,
            dark,
            scale: 1.0,
            work: [0, 0, 800, 600],
            at: [0, 0],
            view: None,
            over: None,
            pressed: None,
            typing: false,
            before: HWND::default(),
            caption: None,
            seen: 0,
            sheet: Sheet::default(),
            web: None,
            learned: Learned::default(),
            pick: None,
            picked: None,
            keys: BTreeMap::new(),
            taken: BTreeMap::new(),
            talk_key: None,
            visible: None,
            tray: None,
            began: Instant::now(),
            ending: false,
        }));
        std::thread::Builder::new()
            .name("handsfree-session".into())
            .spawn(move || {
                let ran = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| session(rx)));
                let why = match ran {
                    Ok(Ok(())) => None,
                    Ok(Err(e)) => Some(e),
                    Err(_) => Some("Handsfree stopped working and has to be started again.".to_string()),
                };
                tell(Note::Ended(why));
            })
            .map_err(|e| e.to_string())?;
        with(|h| h.dress());
        if !quiet {
            with(|h| h.open_home(None));
        }
        let mut msg = MSG::default();
        while GetMessageW(&mut msg, None, 0, 0).0 > 0 {
            // The field in the bar: Enter sends, Esc leaves it as it is.
            if msg.message == WM_KEYDOWN && with(|h| h.typed_key(msg.hwnd, msg.wParam.0 as u16)).unwrap_or(false) {
                continue;
            }
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        with(|h| h.untray());
    }
    Ok(())
}

/// The session's thread: everything but the windows.
fn session(rx: Receiver<Cmd>) -> Result<(), String> {
    crate::win::init()?;
    let pc = pc::Pc::new()?;
    App::new(pc, Paths::new(&home_folder()), rx).run();
    Ok(())
}

/// The names of the installed apps, for the engine.
pub fn apps_file() -> PathBuf {
    home_folder().join(product::DATA_DIR).join("windows-apps.json")
}

fn home_folder() -> PathBuf {
    std::env::var_os("USERPROFILE")
        .map(PathBuf::from)
        .unwrap_or_else(|| ".".into())
}

/// The windows, unless a call into Windows came back here in the middle of something.
fn with<R>(f: impl FnOnce(&mut Host) -> R) -> Option<R> {
    HOST.with(|h| h.try_borrow_mut().ok()?.as_mut().map(f))
}

/// Shown over everything, without taking the keyboard.
fn on_top(h: HWND) {
    let how = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW | SWP_NOOWNERZORDER;
    // SAFETY: a window of this thread.
    unsafe {
        if !IsWindowVisible(h).as_bool() {
            let _ = SetWindowPos(h, Some(HWND_TOPMOST), 0, 0, 0, 0, how);
        }
    }
}

fn rgb(argb: u32) -> COLORREF {
    let [_, r, g, b] = argb.to_be_bytes();
    COLORREF(u32::from_le_bytes([r, g, b, 0]))
}

unsafe extern "system" fn proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    // The menu runs a loop of its own, so nothing may be held meanwhile.
    if msg == WM_TRAY && lparam.0 as u32 == WM_RBUTTONUP {
        menu(hwnd);
        return LRESULT(0);
    }
    match with(|h| h.message(hwnd, msg, wparam, lparam)) {
        Some(Some(r)) => r,
        other => {
            if other.is_none() && matches!(msg, WM_NOTE | WM_PAGE) {
                // In the middle of something: come back to it.
                // SAFETY: a window of this thread.
                let _ = unsafe { PostMessageW(Some(hwnd), msg, wparam, lparam) };
                return LRESULT(0);
            }
            // SAFETY: the default for everything not handled here.
            unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
        }
    }
}

/// The menu of the icon by the clock.
fn menu(hwnd: HWND) {
    let Some((live, muted, bar, notes)) = with(|h| {
        (
            h.state.live.on || h.state.live.starting,
            h.state.live.muted,
            h.bar_on(),
            h.taking_notes(),
        )
    }) else {
        return;
    };
    // SAFETY: a menu made, shown and destroyed here, for a window of this thread.
    let chosen = unsafe {
        let Ok(m) = CreatePopupMenu() else { return };
        let add = |id: usize, text: PCWSTR, on: bool| {
            let _ = AppendMenuW(m, MF_STRING | if on { MF_CHECKED } else { MF_UNCHECKED }, id, text);
        };
        add(1, w!("Open Home"), false);
        let _ = AppendMenuW(m, MF_SEPARATOR, 0, None);
        if notes {
            add(7, w!("Taking notes: open Meetings"), true);
        } else {
            add(2, w!("Live"), live);
        }
        if live {
            add(3, w!("Mute the microphone"), muted);
        }
        add(4, w!("Show the bar"), bar);
        let _ = AppendMenuW(m, MF_SEPARATOR, 0, None);
        add(5, w!("Settings"), false);
        add(6, w!("Quit"), false);
        let mut p = POINT::default();
        let _ = GetCursorPos(&mut p);
        let _ = SetForegroundWindow(hwnd); // so a click elsewhere closes it
        let chosen = TrackPopupMenu(
            m,
            TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
            p.x,
            p.y,
            None,
            hwnd,
            None,
        );
        let _ = DestroyMenu(m);
        chosen.0
    };
    with(|h| match chosen {
        1 => h.open_home(None),
        2 => h.send(json!({"do": "toggle_live"})),
        3 => h.send(json!({"do": "toggle_mute"})),
        4 => h.send(json!({"do": "set", "to": {"bar": !bar}})),
        5 => h.open_home(Some("settings")),
        6 => h.quit(),
        7 => h.open_home(Some("meetings")),
        _ => {}
    });
}

impl Host {
    fn send(&self, cmd: Value) {
        if let Ok(cmd) = serde_json::from_value(cmd) {
            let _ = self.tx.send(cmd);
        }
    }

    fn quit(&mut self) {
        if !self.ending {
            self.ending = true;
            for h in self.own() {
                // SAFETY: a window of this thread.
                let _ = unsafe { ShowWindow(h, SW_HIDE) };
            }
            let _ = self.tx.send(Cmd::Quit);
            crate::win::ask::close();
        }
    }

    /// Every window the user can see.
    fn own(&self) -> [HWND; 8] {
        [
            self.bar,
            self.words,
            self.tip,
            self.ink,
            self.mark,
            self.picker,
            self.home,
            self.frame,
        ]
    }

    fn bar_on(&self) -> bool {
        self.state.settings.as_ref().is_some_and(|s| s.bar)
    }

    fn taking_notes(&self) -> bool {
        matches!(self.state.meeting.phase.as_str(), "tell" | "recording")
    }

    /// The colours of this PC's theme.
    fn dress(&mut self) {
        self.dark = system::dark();
        self.palette = if self.dark { look::DARK } else { look::LIGHT };
        let dark = self.dark as i32;
        // SAFETY: attributes and a brush of this thread's windows.
        unsafe {
            let _ = DwmSetWindowAttribute(
                self.home,
                DWMWA_USE_IMMERSIVE_DARK_MODE,
                &dark as *const _ as *const _,
                4,
            );
            let _ = DeleteObject(self.edit_back.into());
            self.edit_back = CreateSolidBrush(rgb(self.palette.surface));
        }
        self.settle();
    }

    fn message(&mut self, hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> Option<LRESULT> {
        let done = Some(LRESULT(0));
        match msg {
            WM_NOTE => {
                while let Ok(note) = self.notes.try_recv() {
                    self.note(note);
                }
                done
            }
            WM_PAGE => {
                for m in PAGE.with(|p| std::mem::take(&mut *p.borrow_mut())) {
                    self.page_said(&m);
                }
                done
            }
            WM_AGAIN => {
                self.open_home(None);
                done
            }
            WM_TRAY => {
                if lparam.0 as u32 == WM_LBUTTONUP {
                    self.open_home(None);
                }
                done
            }
            WM_HOTKEY => {
                self.hotkey(wparam.0);
                done
            }
            WM_TIMER => {
                self.timer(wparam.0);
                done
            }
            WM_SETTINGCHANGE | WM_DISPLAYCHANGE if hwnd == self.main => {
                self.dress();
                None
            }
            WM_CTLCOLOREDIT => {
                let dc = HDC(wparam.0 as *mut _);
                // SAFETY: the DC Windows gives for this message.
                unsafe {
                    SetTextColor(dc, rgb(self.palette.ink));
                    SetBkColor(dc, rgb(self.palette.surface));
                }
                Some(LRESULT(self.edit_back.0 as isize))
            }
            WM_ACTIVATE if hwnd == self.frame && wparam.0 & 0xFFFF == 0 => {
                self.end_typing(false);
                done
            }
            WM_MOUSEACTIVATE if hwnd == self.bar => Some(LRESULT(MA_NOACTIVATE as isize)),
            _ if hwnd == self.bar => self.bar_message(msg, lparam),
            _ if hwnd == self.picker => self.picker_message(msg, wparam, lparam),
            _ if hwnd == self.home => self.home_message(msg, lparam),
            _ => None,
        }
    }

    fn note(&mut self, note: Note) {
        match note {
            Note::State(s) => {
                let shortcuts = s.settings.as_ref().map(|x| x.shortcuts.clone()).unwrap_or_default();
                let visible = s.settings.as_ref().is_some_and(|x| x.visible);
                let part = self.state.part;
                self.state = *s;
                if self.state.part != part {
                    self.show_part();
                }
                if shortcuts != self.keys {
                    self.take_keys(shortcuts);
                }
                if self.visible != Some(visible) {
                    self.visible = Some(visible);
                    self.be_seen(visible);
                }
                if let Some(c) = &self.state.caption
                    && c.n != self.seen
                {
                    self.seen = c.n;
                    self.caption = Some(Caption {
                        text: c.text.clone(),
                        you: c.who == "you",
                        until: Instant::now() + Duration::from_secs_f64(look::stays(&c.text)),
                    });
                }
                if self.web.is_some() {
                    self.page = json!({ "state": self.state }).to_string();
                    self.say(&self.page.clone());
                }
                self.settle();
                self.show_tray();
            }
            Note::News(json) => self.say(&json),
            Note::Aside => {
                // SAFETY: a window of this thread. The next window comes to the front.
                unsafe {
                    if IsWindowVisible(self.home).as_bool() && GetForegroundWindow() == self.home {
                        let _ = ShowWindow(self.home, SW_MINIMIZE);
                    }
                }
            }
            Note::Pick(screen) => self.begin_pick(screen),
            Note::Draw(d) => {
                self.sheet.take(d);
                self.show_ink();
            }
            Note::Ended(why) => {
                if let Some(why) = why {
                    box_of_its_own(why);
                }
                // SAFETY: ends this thread's loop.
                unsafe { PostQuitMessage(0) };
            }
        }
    }

    /// Left out of pictures and screen shares, unless the user wants them in.
    fn be_seen(&self, visible: bool) {
        let how = if visible { WDA_NONE } else { WDA_EXCLUDEFROMCAPTURE };
        for h in self.own() {
            // SAFETY: windows of this process. Before Windows 10 2004 it does nothing.
            let _ = unsafe { SetWindowDisplayAffinity(h, how) };
        }
    }

    // -------------------------------------------------------------- the bar

    /// Where the bar is, from the settings, on the screen it is on.
    fn settle(&mut self) {
        let at = self.state.settings.as_ref().and_then(|s| s.bar_at);
        let p = at.map_or(POINT::default(), |[x, y]| POINT { x, y });
        // SAFETY: plain questions about the screens.
        unsafe {
            let monitor = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if GetMonitorInfoW(monitor, &mut info).as_bool() {
                let r = info.rcWork;
                self.work = [r.left, r.top, r.right, r.bottom];
            }
            let (mut dx, mut dy) = (96, 96);
            let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dx, &mut dy);
            self.scale = dx as f32 / 96.0;
        }
        if self.pressed.is_none_or(|(_, _, moved)| !moved) {
            self.at = look::place(at, self.work, self.size(), (12.0 * self.scale) as i32);
        }
        self.paint_bar();
    }

    fn width(&self) -> f32 {
        if self.typing { look::TYPING } else { look::WIDTH }
    }

    fn size(&self) -> (i32, i32) {
        (
            (self.width() * self.scale).round() as i32,
            (look::HEIGHT * self.scale).round() as i32,
        )
    }

    fn paint_bar(&mut self) {
        let on = self.bar_on() && !self.ending;
        if !on {
            if self.typing {
                self.end_typing(false);
            }
            // SAFETY: windows of this thread.
            unsafe {
                let _ = ShowWindow(self.bar, SW_HIDE);
                let _ = ShowWindow(self.words, SW_HIDE);
                let _ = ShowWindow(self.tip, SW_HIDE);
            }
            self.view = None;
            return;
        }
        let v = look::bar(&self.state, &self.palette);
        let p = self.palette;
        let w = self.width();
        let k = self.scale;
        let Some(pic) = Picture::new(((w + 2.0 * M) * k) as i32, ((look::HEIGHT + 2.0 * M) * k) as i32, k) else {
            return;
        };
        let r = look::HEIGHT / 2.0;
        for i in 0..4 {
            let g = i as f32;
            pic.fill(
                [M - g, M - g + 2.0, w + 2.0 * g, look::HEIGHT + 2.0 * g],
                r + g,
                0x0900_0000,
            );
        }
        // The field in it is a solid one.
        let solid = if self.typing { 0xFF00_0000 } else { 0 };
        pic.fill([M, M, w, look::HEIGHT], r, p.surface | solid);
        pic.outline([M + 0.5, M + 0.5, w - 1.0, look::HEIGHT - 1.0], r - 0.5, p.edge, 1.0);
        let t = self.began.elapsed().as_secs_f32();
        let pointed = self.over.is_some();
        if pointed && !v.close.is_empty() && !self.typing {
            let [x, y, bw, bh] = look::CLOSE;
            let hot = self.over == Some(Hit::Close);
            pic.fill([M + x, M + y, bw, bh], 11.0, if hot { p.soft } else { 0 });
            pic.icon(
                look::Icon::Cross,
                [M + x + 1.0, M + y + 1.0, 20.0, 20.0],
                if hot { p.ink } else { p.ink2 },
            );
        } else {
            let grow = if v.pulse { self.state.level as f32 * 0.25 } else { 0.0 };
            pic.dot(M + 17.0, M + r, 3.5 + grow, v.dot);
        }
        let n = v.buttons.len();
        if self.typing {
            let b = look::button_rect(0, 1, w);
            let hot = self.over == Some(Hit::Button(0));
            pic.fill(
                [M + b[0], M + b[1], b[2], b[3]],
                12.0,
                if hot { p.canopy } else { p.canopy_soft },
            );
            pic.icon(
                look::Icon::Up,
                [M + b[0], M + b[1], b[2], b[3]],
                if hot { 0xFFFF_FFFF } else { p.canopy },
            );
        } else {
            let end = look::button_rect(0, n, w)[0] - 8.0;
            let dots = if v.busy { 22.0 } else { 0.0 };
            let room = end - look::TEXT - dots;
            let weight = if v.quiet { Weight::Plain } else { Weight::Bold };
            let (words, tw) = pic.fit(&v.text, room, 12.5, weight);
            pic.text(
                &words,
                [M + look::TEXT, M, room + 8.0, look::HEIGHT],
                12.5,
                weight,
                if v.quiet { p.ink2 } else { p.ink },
                Lay::Line,
            );
            if v.busy {
                let x = M + look::TEXT + tw + 6.0;
                for i in 0..3 {
                    let a = 0.25 + 0.75 * (std::f32::consts::TAU * (t / 1.2 - i as f32 * 0.16)).sin().max(0.0);
                    let c = (((a * 255.0) as u32) << 24) | (p.canopy & 0x00FF_FFFF);
                    pic.dot(x + i as f32 * 7.0, M + r + 1.0, 2.2, c);
                }
            }
            for (i, b) in v.buttons.iter().enumerate() {
                let q = look::button_rect(i, n, w);
                let q = [M + q[0], M + q[1], q[2], q[3]];
                let hot = self.over == Some(Hit::Button(i));
                let (back, front) = match (b.warn, b.on) {
                    (true, _) => (p.cutaway_soft, p.cutaway),
                    (_, true) => (p.canopy_soft, p.canopy),
                    _ => (p.soft, p.ink),
                };
                pic.fill(q, 12.0, back);
                if hot {
                    pic.fill(q, 12.0, p.soft);
                }
                pic.icon(b.icon, q, front);
                if b.badge {
                    pic.dot(q[0] + 21.0, q[1] + 3.0, 3.5, p.canopy);
                }
            }
        }
        let m = (M * k) as i32;
        pic.show(self.bar, [self.at[0] - m, self.at[1] - m], 255);
        // SAFETY: windows of this thread.
        unsafe {
            on_top(self.bar);
            if v.busy || v.pulse {
                SetTimer(Some(self.main), TICK, 90, None);
            } else {
                let _ = KillTimer(Some(self.main), TICK);
            }
        }
        self.view = Some(v);
        self.show_words();
    }

    fn bar_message(&mut self, msg: u32, lparam: LPARAM) -> Option<LRESULT> {
        let k = self.scale;
        let x = (lparam.0 as i16) as f32 / k - M;
        let y = ((lparam.0 >> 16) as i16) as f32 / k - M;
        let mut cursor = POINT::default();
        // SAFETY: a plain read.
        let _ = unsafe { GetCursorPos(&mut cursor) };
        match msg {
            WM_MOUSEMOVE => {
                if let Some((from, start, moved)) = self.pressed {
                    let (dx, dy) = (cursor.x - from.x, cursor.y - from.y);
                    if moved || dx.abs() + dy.abs() > 5 {
                        self.pressed = Some((from, start, true));
                        self.at = [start[0] + dx, start[1] + dy];
                        self.over = None;
                        self.paint_bar();
                    }
                    return Some(LRESULT(0));
                }
                let over = self.hit(x, y);
                if over != self.over {
                    self.over = over;
                    // SAFETY: timers and mouse tracking of this thread's windows.
                    unsafe {
                        let mut t = TRACKMOUSEEVENT {
                            cbSize: size_of::<TRACKMOUSEEVENT>() as u32,
                            dwFlags: TME_LEAVE,
                            hwndTrack: self.bar,
                            dwHoverTime: 0,
                        };
                        let _ = TrackMouseEvent(&mut t);
                        let _ = ShowWindow(self.tip, SW_HIDE);
                        SetTimer(Some(self.main), TIP, 450, None);
                    }
                    self.paint_bar();
                }
            }
            WM_MOUSELEAVE_ => {
                self.over = None;
                self.no_tip();
                self.paint_bar();
            }
            WM_LBUTTONDOWN | WM_LBUTTONDBLCLK => {
                self.no_tip();
                self.pressed = Some((cursor, self.at, false));
                // SAFETY: a window of this thread.
                unsafe { SetCapture(self.bar) };
            }
            WM_LBUTTONUP => {
                // SAFETY: as above.
                let _ = unsafe { ReleaseCapture() };
                match self.pressed.take() {
                    Some((_, _, true)) => {
                        let (w, _) = self.size();
                        let at = [self.at[0] + w / 2, self.at[1]];
                        self.send(json!({"do": "set", "to": {"bar_at": at}}));
                    }
                    Some(_) => self.click(self.hit(x, y)),
                    None => {}
                }
            }
            WM_SETCURSOR => {
                let text = self.over == Some(Hit::Text) && self.view.as_ref().is_some_and(|v| v.can_type);
                // SAFETY: a cursor of the system.
                unsafe { SetCursor(LoadCursorW(None, if text { IDC_IBEAM } else { IDC_ARROW }).ok()) };
                return Some(LRESULT(1));
            }
            _ => return None,
        }
        Some(LRESULT(0))
    }

    fn hit(&self, x: f32, y: f32) -> Option<Hit> {
        if self.typing {
            let b = look::button_rect(0, 1, self.width());
            let send = x >= b[0] && x < b[0] + b[2] && (0.0..look::HEIGHT).contains(&y);
            return Some(if send { Hit::Button(0) } else { Hit::Nothing });
        }
        match look::hit(self.view.as_ref()?, self.width(), x, y) {
            Hit::Nothing => None,
            h => Some(h),
        }
    }

    fn click(&mut self, on: Option<Hit>) {
        if self.typing {
            if on == Some(Hit::Button(0)) {
                self.end_typing(true);
            }
            return;
        }
        let Some(v) = self.view.clone() else { return };
        match on {
            Some(Hit::Button(i)) => match &v.buttons[i].does {
                Does::Send(cmd) => {
                    let _ = self.tx.send(cmd.clone());
                    if *cmd == Cmd::Stop {
                        crate::win::ask::close(); // stopping answers an open question
                    }
                }
                Does::Home => {
                    if self.state.missed {
                        self.send(json!({"do": "hello"}));
                    }
                    self.open_home(None);
                }
                Does::Type => self.begin_typing(),
            },
            Some(Hit::Close) => self.send(json!({"do": "set", "to": {"bar": false}})),
            Some(Hit::Text) if v.can_type => self.begin_typing(),
            _ => {}
        }
    }

    // -------------------------------------------------------------- typing in the bar

    fn begin_typing(&mut self) {
        if self.typing {
            return;
        }
        self.typing = true;
        self.over = None;
        self.no_tip();
        let k = self.scale;
        // It grows from its middle.
        let grow = ((look::TYPING - look::WIDTH) * k / 2.0) as i32;
        self.at[0] = (self.at[0] - grow).clamp(self.work[0], (self.work[2] - self.size().0).max(self.work[0]));
        self.paint_bar();
        let px = |v: f32| (v * k).round() as i32;
        let (w, h) = (px(look::TYPING - look::TEXT - 44.0), px(18.0));
        let (x, y) = (
            self.at[0] + px(look::TEXT),
            self.at[1] + px((look::HEIGHT - 18.0) / 2.0),
        );
        // SAFETY: windows of this thread.
        unsafe {
            self.before = GetForegroundWindow();
            let font = CreateFontW(
                -px(13.0),
                0,
                0,
                0,
                FW_NORMAL.0 as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                Default::default(),
                Default::default(),
                CLEARTYPE_QUALITY,
                0,
                w!("Segoe UI"),
            );
            let old = SendMessageW(self.edit, WM_GETFONT, None, None);
            SendMessageW(self.edit, WM_SETFONT, Some(WPARAM(font.0 as usize)), Some(LPARAM(1)));
            if old.0 != 0 {
                let _ = DeleteObject(windows::Win32::Graphics::Gdi::HGDIOBJ(old.0 as *mut _));
            }
            let _ = SetWindowPos(self.edit, None, 0, 0, w, h, SWP_NOZORDER);
            let _ = SetWindowPos(self.frame, Some(HWND_TOPMOST), x, y, w, h, SWP_SHOWWINDOW);
            let _ = SetForegroundWindow(self.frame);
            let _ = SetFocus(Some(self.edit));
        }
    }

    /// `send`: it goes; else it stays in the field for the next time.
    fn end_typing(&mut self, send: bool) {
        if !self.typing {
            return;
        }
        let mut text = String::new();
        // SAFETY: windows of this thread; the buffer is as long as said.
        unsafe {
            if send {
                let n = GetWindowTextLengthW(self.edit) as usize;
                let mut buf = vec![0u16; n + 1];
                let n = GetWindowTextW(self.edit, &mut buf) as usize;
                text = String::from_utf16_lossy(&buf[..n]).trim().to_string();
                if text.is_empty() {
                    return;
                }
                let _ = SetWindowTextW(self.edit, w!(""));
            }
            self.typing = false;
            let front = GetForegroundWindow() == self.frame;
            let _ = ShowWindow(self.frame, SW_HIDE);
            // Back to the app the command is about.
            if front && !self.before.is_invalid() {
                let _ = SetForegroundWindow(self.before);
            }
        }
        if send {
            self.send(json!({"do": "ask", "text": text}));
        }
        self.settle();
    }

    /// True: the key was the field's own.
    fn typed_key(&mut self, hwnd: HWND, vk: u16) -> bool {
        if !self.typing || hwnd != self.edit {
            return false;
        }
        match vk {
            v if v == VK_RETURN.0 => self.end_typing(true),
            v if v == VK_ESCAPE.0 => self.end_typing(false),
            _ => return false,
        }
        true
    }

    // -------------------------------------------------------------- words, tips and drawings

    /// What it hears and says, under the bar.
    fn show_words(&mut self) {
        let on = self.state.settings.as_ref().is_some_and(|s| s.captions);
        let now = Instant::now();
        let c = self
            .caption
            .as_ref()
            .filter(|c| on && c.until > now && self.view.is_some());
        let Some(c) = c else {
            // SAFETY: a window of this thread.
            let _ = unsafe { ShowWindow(self.words, SW_HIDE) };
            return;
        };
        let (p, k) = (self.palette, self.scale);
        let text: String = c.text.chars().take(900).collect();
        let w = if text.chars().count() > 160 {
            440.0
        } else {
            look::CAPTION
        };
        let Some(probe) = Picture::new(1, 1, k) else { return };
        let (_, th) = probe.measure(&text, w - 28.0, 13.5, Weight::Plain);
        let most = (self.work[3] - self.work[1]) as f32 / k * 0.6;
        let h = (th + 20.0).min(most);
        let Some(pic) = Picture::new(((w + 2.0 * M) * k) as i32, ((h + 2.0 * M) * k) as i32, k) else {
            return;
        };
        for i in 0..4 {
            let g = i as f32;
            pic.fill([M - g, M - g + 2.0, w + 2.0 * g, h + 2.0 * g], 14.0 + g, 0x0900_0000);
        }
        pic.fill([M, M, w, h], 14.0, p.surface);
        pic.outline([M + 0.5, M + 0.5, w - 1.0, h - 1.0], 13.5, p.edge, 1.0);
        let ink = if c.you { p.ink2 } else { p.ink };
        pic.text(
            &text,
            [M + 14.0, M + 9.0, w - 26.0, h - 16.0],
            13.5,
            Weight::Plain,
            ink,
            Lay::Block,
        );
        let size = ((w * k) as i32, (h * k) as i32);
        let at = look::under(self.at, self.size(), size, self.work, (8.0 * k) as i32);
        let left = (c.until - now).as_secs_f32();
        let m = (M * k) as i32;
        pic.show(
            self.words,
            [at[0] - m, at[1] - m],
            (255.0 * (left / 0.4).clamp(0.0, 1.0)) as u8,
        );
        // SAFETY: as above.
        unsafe {
            on_top(self.words);
            SetTimer(Some(self.main), FADE, if left < 0.7 { 60 } else { 300 }, None);
        }
    }

    fn no_tip(&self) {
        // SAFETY: windows and timers of this thread.
        unsafe {
            let _ = KillTimer(Some(self.main), TIP);
            let _ = ShowWindow(self.tip, SW_HIDE);
        }
    }

    fn show_tip(&mut self) {
        let Some(v) = &self.view else { return };
        let (text, x) = match self.over {
            Some(Hit::Button(_)) if self.typing => (
                "Send  (Enter)".to_string(),
                look::button_rect(0, 1, self.width())[0] + 12.0,
            ),
            Some(Hit::Button(i)) if i < v.buttons.len() => (
                v.buttons[i].tip.clone(),
                look::button_rect(i, v.buttons.len(), self.width())[0] + 12.0,
            ),
            Some(Hit::Close) => (v.close.clone(), 17.0),
            Some(Hit::Text) => (v.tip.clone(), self.width() / 2.0),
            _ => return,
        };
        if text.is_empty() {
            return;
        }
        let k = self.scale;
        let Some(probe) = Picture::new(1, 1, k) else { return };
        let (tw, th) = probe.measure(&text, 340.0, 11.5, Weight::Plain);
        let (w, h) = (tw + 18.0, th + 10.0);
        let Some(pic) = Picture::new((w * k) as i32, (h * k) as i32, k) else {
            return;
        };
        let (back, front) = if self.dark {
            (0xFFE9E9E9, 0xFF1A1A1A)
        } else {
            (0xF22A2A2A, 0xFFFFFFFF)
        };
        pic.fill([0.0, 0.0, w, h], 7.0, back);
        pic.text(
            &text,
            [9.0, 5.0, tw + 6.0, th + 2.0],
            11.5,
            Weight::Plain,
            front,
            Lay::Block,
        );
        let center = self.at[0] + (x * k) as i32;
        let left = (center - pic.w / 2).clamp(self.work[0] + 4, (self.work[2] - pic.w - 4).max(self.work[0] + 4));
        let below = self.at[1] + self.size().1 + (6.0 * k) as i32;
        let top = if below + pic.h <= self.work[3] {
            below
        } else {
            self.at[1] - pic.h - (6.0 * k) as i32
        };
        pic.show(self.tip, [left, top], 255);
        on_top(self.tip);
    }

    // -------------------------------------------------------------- a part of the screen

    fn begin_pick(&mut self, screen: [i32; 4]) {
        if self.ending || self.pick.is_some() {
            return;
        }
        self.end_typing(false);
        self.no_tip();
        let at = POINT {
            x: screen[0],
            y: screen[1],
        };
        // SAFETY: windows of this thread, and plain questions about the screens.
        unsafe {
            let home = GetForegroundWindow() == self.home;
            if home {
                let _ = ShowWindow(self.home, SW_MINIMIZE); // the user wants to see what is under it
            }
            let (mut dx, mut dy) = (96, 96);
            let _ = GetDpiForMonitor(
                MonitorFromPoint(at, MONITOR_DEFAULTTONEAREST),
                MDT_EFFECTIVE_DPI,
                &mut dx,
                &mut dy,
            );
            let pick = Pick {
                screen,
                scale: dx as f32 / 96.0,
                from: None,
                to: [0, 0],
                home,
                before: GetForegroundWindow(),
            };
            self.pick = Some(pick);
            pick.paint(self.picker, &self.palette);
            let _ = SetWindowPos(
                self.picker,
                Some(HWND_TOPMOST),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW,
            );
            let _ = SetForegroundWindow(self.picker);
            let _ = SetFocus(Some(self.picker));
        }
    }

    fn picker_message(&mut self, msg: u32, wparam: WPARAM, lparam: LPARAM) -> Option<LRESULT> {
        let at = [(lparam.0 as i16) as i32, ((lparam.0 >> 16) as i16) as i32];
        let pick = self.pick.as_mut()?;
        match msg {
            WM_LBUTTONDOWN => {
                (pick.from, pick.to) = (Some(at), at);
                // SAFETY: a window of this thread.
                unsafe { SetCapture(self.picker) };
            }
            WM_MOUSEMOVE if pick.from.is_some() => {
                pick.to = at;
                pick.paint(self.picker, &self.palette);
            }
            WM_LBUTTONUP if pick.from.is_some() => {
                pick.to = at;
                let area = pick.area();
                self.end_pick(area);
            }
            WM_RBUTTONUP => self.end_pick(None),
            WM_KEYDOWN if wparam.0 as u16 == VK_ESCAPE.0 => self.end_pick(None),
            // Another window came forward: the user went elsewhere.
            WM_ACTIVATE if wparam.0 & 0xFFFF == 0 => self.end_pick(None),
            WM_SETCURSOR => {
                // SAFETY: a cursor of the system.
                unsafe { SetCursor(LoadCursorW(None, IDC_CROSS).ok()) };
                return Some(LRESULT(1));
            }
            _ => return None,
        }
        Some(LRESULT(0))
    }

    fn end_pick(&mut self, area: Option<[i32; 4]>) {
        let Some(pick) = self.pick.take() else { return };
        // SAFETY: windows of this thread; the one in front before may be gone.
        unsafe {
            let _ = ReleaseCapture();
            let front = GetForegroundWindow() == self.picker;
            let _ = ShowWindow(self.picker, SW_HIDE);
            if front && !pick.before.is_invalid() {
                let _ = SetForegroundWindow(pick.before);
            }
            let _ = DwmFlush(); // off the screen before its picture is taken
        }
        match area {
            Some(area) => {
                self.picked = Some(pick.home);
                self.send(json!({"do": "part_at", "area": area}));
                // SAFETY: a timer of this thread.
                unsafe { SetTimer(Some(self.main), PICKED, 2500, None) };
            }
            None if pick.home => self.open_home(None),
            None => {}
        }
    }

    /// The part is selected, or let go of: the frame around it, and where to ask.
    fn show_part(&mut self) {
        let Some(area) = self.state.part.filter(|_| !self.ending) else {
            // SAFETY: a window of this thread.
            let _ = unsafe { ShowWindow(self.mark, SW_HIDE) };
            return;
        };
        let at = POINT { x: area[0], y: area[1] };
        let (mut dx, mut dy) = (96, 96);
        // SAFETY: plain questions about the screens.
        unsafe {
            let monitor = MonitorFromPoint(at, MONITOR_DEFAULTTONEAREST);
            let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dx, &mut dy);
        }
        part::mark(self.mark, area, dx as f32 / 96.0, &self.palette);
        on_top(self.mark);
        match self.picked.take() {
            Some(true) => self.open_home(Some("home")),
            Some(false) if self.state.live.on => {} // just talk
            Some(false) if self.bar_on() => self.begin_typing(),
            Some(false) => self.open_home(Some("home")),
            None => {}
        }
    }

    fn show_ink(&mut self) {
        // SAFETY: windows and timers of this thread, and plain questions about the screens.
        unsafe {
            if self.sheet.empty() || self.ending {
                let _ = ShowWindow(self.ink, SW_HIDE);
                return;
            }
            // The pictures the engine draws on are of the main screen.
            let monitor = MonitorFromPoint(POINT::default(), MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !GetMonitorInfoW(monitor, &mut info).as_bool() {
                return;
            }
            let (mut dx, mut dy) = (96, 96);
            let _ = GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dx, &mut dy);
            let RECT {
                left,
                top,
                right,
                bottom,
            } = info.rcMonitor;
            self.sheet.paint(
                self.ink,
                [left, top, right - left, bottom - top],
                dx as f32 / 96.0,
                &self.palette,
            );
            on_top(self.ink);
            SetTimer(Some(self.main), FADE, 300, None);
        }
    }

    fn timer(&mut self, id: usize) {
        match id {
            TICK => self.paint_bar(),
            TIP => {
                // SAFETY: a timer of this thread.
                let _ = unsafe { KillTimer(Some(self.main), TIP) };
                self.show_tip();
            }
            FADE => {
                if self.sheet.tidy() {
                    self.show_ink();
                }
                if self.caption.as_ref().is_some_and(|c| c.until <= Instant::now()) {
                    self.caption = None;
                }
                self.show_words();
                if self.caption.is_none() && self.sheet.empty() {
                    // SAFETY: as above.
                    let _ = unsafe { KillTimer(Some(self.main), FADE) };
                }
            }
            PICKED => {
                // SAFETY: a timer of this thread.
                let _ = unsafe { KillTimer(Some(self.main), PICKED) };
                // Not selected after all: Home, which was put away for it, says why.
                if self.picked.take() == Some(true) {
                    self.open_home(None);
                }
            }
            LEARN => self.look_for_learned(),
            HELD => {
                // SAFETY: only reads whether the key is down.
                let down = self.talk_key.is_some_and(|k| unsafe { GetAsyncKeyState(k as i32) } < 0);
                if !down {
                    self.talk_key = None;
                    // SAFETY: as above.
                    let _ = unsafe { KillTimer(Some(self.main), HELD) };
                    self.send(json!({"do": "talk", "on": false}));
                }
            }
            _ => {}
        }
    }

    // -------------------------------------------------------------- shortcuts

    fn take_keys(&mut self, keys: BTreeMap<String, String>) {
        self.taken.clear();
        for (i, name) in NAMES.iter().enumerate() {
            let id = i as i32 + 1;
            let text = keys.get(*name).map(String::as_str).unwrap_or_default();
            // SAFETY: shortcuts of this thread's own window.
            unsafe {
                let _ = UnregisterHotKey(Some(self.main), id);
                if text.is_empty() {
                    continue;
                }
                let took = shortcut::parse(text).is_some_and(|(mods, vk)| {
                    RegisterHotKey(Some(self.main), id, HOT_KEY_MODIFIERS(mods) | MOD_NOREPEAT, vk as u32).is_ok()
                });
                if !took {
                    self.taken.insert(
                        name.to_string(),
                        "Another app uses these keys, so they do nothing here.".into(),
                    );
                }
            }
        }
        self.keys = keys;
        self.lists();
    }

    fn hotkey(&mut self, id: usize) {
        match NAMES.get(id.wrapping_sub(1)) {
            Some(&"talk") => {
                self.talk_key = self.keys.get("talk").and_then(|k| shortcut::parse(k)).map(|(_, vk)| vk);
                self.send(json!({"do": "talk", "on": true}));
                // SAFETY: a timer of this thread.
                unsafe { SetTimer(Some(self.main), HELD, 30, None) };
            }
            Some(&"open") => {
                // SAFETY: a window of this thread.
                if unsafe { GetForegroundWindow() } == self.home {
                    let _ = unsafe { ShowWindow(self.home, SW_HIDE) };
                } else {
                    self.open_home(None);
                }
            }
            Some(&"part") if self.pick.is_some() => self.end_pick(None),
            Some(&"part") => self.send(json!({"do": "part"})),
            Some(&"live") => self.send(json!({"do": "toggle_live"})),
            Some(&"mute") => self.send(json!({"do": "toggle_mute"})),
            Some(&"fresh") => self.send(json!({"do": "fresh"})),
            Some(&"aloud") => {
                let on = self.state.settings.as_ref().is_some_and(|s| s.aloud);
                self.send(json!({"do": "set", "to": {"aloud": !on}}));
            }
            Some(&"hush") => self.send(json!({"do": "hush"})),
            Some(&"stop") => {
                self.send(json!({"do": "stop"}));
                crate::win::ask::close();
            }
            _ => {}
        }
    }

    // -------------------------------------------------------------- Home

    fn open_home(&mut self, page: Option<&str>) {
        if self.ending {
            return;
        }
        // SAFETY: windows of this thread, and plain questions about the screens.
        unsafe {
            if self.web.is_none() {
                let (w, h) = ((980.0 * self.scale) as i32, (720.0 * self.scale) as i32);
                let (x, y) = (
                    (self.work[0] + self.work[2] - w) / 2,
                    (self.work[1] + self.work[3] - h) / 2,
                );
                let _ = SetWindowPos(
                    self.home,
                    None,
                    x.max(self.work[0]),
                    y.max(self.work[1]),
                    w,
                    h,
                    SWP_NOZORDER | SWP_NOACTIVATE,
                );
                let main = self.main.0 as isize;
                let said = Rc::new(move |m: String| {
                    PAGE.with(|p| p.borrow_mut().push(m));
                    let _ = PostMessageW(Some(HWND(main as *mut _)), WM_PAGE, WPARAM(0), LPARAM(0));
                });
                let gone = Rc::new(move |why: String| {
                    PAGE.with(|p| p.borrow_mut().push(json!({"do": "no_page", "why": why}).to_string()));
                    let _ = PostMessageW(Some(HWND(main as *mut _)), WM_PAGE, WPARAM(0), LPARAM(0));
                });
                self.web = Some(Web::open(self.home, Shows::Page(HOME), said, gone));
            }
            let _ = ShowWindow(
                self.home,
                if IsIconic(self.home).as_bool() {
                    SW_RESTORE
                } else {
                    SW_SHOW
                },
            );
            let _ = SetForegroundWindow(self.home);
        }
        if let Some(web) = &self.web {
            web.resize();
            web.focus();
        }
        if let Some(page) = page {
            self.say(&json!({"news": {"is": "page", "page": page}}).to_string());
        }
    }

    fn home_message(&mut self, msg: u32, lparam: LPARAM) -> Option<LRESULT> {
        match msg {
            WM_CLOSE => {
                // The app goes on by the clock and in the bar.
                // SAFETY: a window of this thread.
                let _ = unsafe { ShowWindow(self.home, SW_HIDE) };
                self.send(json!({"do": "mic_check", "on": false}));
                Some(LRESULT(0))
            }
            WM_SIZE => {
                for w in self.web.iter().chain(&self.learned.web) {
                    w.resize();
                }
                Some(LRESULT(0))
            }
            WM_MOVE => {
                for w in self.web.iter().chain(&self.learned.web) {
                    w.moved();
                }
                None
            }
            WM_SETFOCUS => {
                if let Some(w) = &self.web {
                    w.focus();
                }
                None
            }
            WM_GETMINMAXINFO => {
                // SAFETY: Windows gives a MINMAXINFO with this message.
                let info = unsafe { &mut *(lparam.0 as *mut MINMAXINFO) };
                info.ptMinTrackSize = POINT {
                    x: (900.0 * self.scale) as i32,
                    y: (620.0 * self.scale) as i32,
                };
                Some(LRESULT(0))
            }
            WM_ERASEBKGND => {
                let color = if self.dark { 0xFF18_1818 } else { 0xFFF5_F5F5 };
                let mut r = RECT::default();
                // SAFETY: a brush made and deleted here, on the DC Windows gives.
                unsafe {
                    let b = CreateSolidBrush(rgb(color));
                    let dc = windows::Win32::Graphics::Gdi::GetDC(Some(self.home));
                    let _ = GetClientRect(self.home, &mut r);
                    windows::Win32::Graphics::Gdi::FillRect(dc, &r, b);
                    windows::Win32::Graphics::Gdi::ReleaseDC(Some(self.home), dc);
                    let _ = DeleteObject(b.into());
                }
                Some(LRESULT(1))
            }
            _ => None,
        }
    }

    // -------------------------------------------------------------- what the engine learned

    /// Home shows the engine's page from `left` on, or does not any more.
    fn want_learned(&mut self, left: Option<i32>) {
        self.learned.left = left;
        // SAFETY: a timer of this thread.
        unsafe {
            if left.is_some() {
                SetTimer(Some(self.main), LEARN, 1000, None);
            } else {
                let _ = KillTimer(Some(self.main), LEARN);
            }
        }
        if left.is_some() {
            self.look_for_learned();
        }
        self.place_learned();
    }

    /// The page moves each time the engine starts.
    fn look_for_learned(&mut self) {
        if self.learned.left.is_none() || self.web.is_none() {
            return;
        }
        let file = home_folder().join(product::DATA_DIR).join("page.json");
        let now = std::fs::read_to_string(file).ok().and_then(|t| learned::address(&t));
        let Some(address) = now else {
            self.learned.address = None;
            return self.learned_is(false);
        };
        let same = self.learned.address.as_ref() == Some(&address);
        let waits = self.learned.tried.is_some_and(|t| t.elapsed() < Duration::from_secs(5));
        if same && (self.learned.up || waits) {
            return;
        }
        // Left over from an engine that is gone: nothing answers there.
        let here = std::net::SocketAddr::from(([127, 0, 0, 1], address.port));
        if std::net::TcpStream::connect_timeout(&here, Duration::from_millis(100)).is_err() {
            return self.learned_is(false);
        }
        self.learned.address = Some(address.clone());
        self.learned.tried = Some(Instant::now());
        if let Some(web) = &self.learned.web {
            return web.go(address);
        }
        let main = self.main.0 as isize;
        let tell = move |what: &str| {
            PAGE.with(|p| {
                p.borrow_mut()
                    .push(json!({"do": "learned_is", "what": what}).to_string())
            });
            // SAFETY: only wakes this thread's loop.
            let _ = unsafe { PostMessageW(Some(HWND(main as *mut _)), WM_PAGE, WPARAM(0), LPARAM(0)) };
        };
        let said = Rc::new(move |what: String| tell(&what));
        let gone = Rc::new(move |_: String| tell("gone"));
        self.learned.web = Some(Web::open(self.home, Shows::Engine(address), said, gone));
    }

    fn learned_is(&mut self, up: bool) {
        if self.learned.up != up {
            self.learned.up = up;
            self.place_learned();
        }
    }

    /// The two pages side by side: Home keeps its menu, the engine's page has the rest.
    fn place_learned(&self) {
        let left = self.learned.left.filter(|_| self.learned.up);
        if let Some(w) = &self.web {
            w.place(0, left, false);
        }
        if let Some(w) = &self.learned.web {
            w.place(left.unwrap_or(0), None, left.is_none());
        }
    }

    /// The notes for one app, kept by the engine: read, add or remove.
    fn app_notes(&self, args: Vec<String>) {
        std::thread::spawn(move || {
            let read = std::env::current_exe()
                .map_err(|e| e.to_string())
                .and_then(|exe| crate::brain::notes(&exe, &args));
            let mut news = read.unwrap_or_else(|why| json!({"ok": false, "error": why, "apps": {}}));
            news["is"] = json!("notes");
            tell(Note::News(json!({ "news": news }).to_string()));
        });
    }

    fn say(&self, json: &str) {
        if let Some(w) = &self.web {
            w.send(json);
        }
    }

    /// The page's own messages; what is not for the windows goes to the session.
    fn page_said(&mut self, text: &str) {
        let Ok(m) = serde_json::from_str::<Value>(text) else {
            return;
        };
        let str = |k: &str| m[k].as_str().unwrap_or_default().to_string();
        match str("do").as_str() {
            "no_page" => {
                self.web = None;
                self.learned = Learned::default();
                // SAFETY: a window of this thread.
                let _ = unsafe { ShowWindow(self.home, SW_HIDE) };
                box_of_its_own(str("why"));
            }
            "hello" => {
                if let Some(w) = &self.web {
                    w.listens();
                }
                self.lists();
                self.send(m);
            }
            "host_lists" => self.lists(),
            "learned" => {
                let left = m["left"].as_f64().map(|v| v.round() as i32).filter(|v| *v > 0);
                self.want_learned(left);
            }
            "learned_is" => {
                if str("what") == "gone" {
                    self.learned.web = None;
                }
                self.learned_is(str("what") == "up");
            }
            "notes" => {
                let mut args = vec![str("op")];
                if args[0] != "list" {
                    args.extend(["--".into(), str("app")]);
                }
                if args[0] == "add" {
                    args.push(str("note"));
                }
                if matches!(args[0].as_str(), "list" | "add" | "remove") {
                    self.app_notes(args);
                }
            }
            "microphone_settings" => system::microphone_settings(),
            "copy" => system::copy(self.main, &str("text")),
            "login" => {
                system::set_at_sign_in(m["on"] == json!(true));
                self.lists();
            }
            "folder" => {
                let data = home_folder().join(product::DATA_DIR);
                let id = str("id");
                // One folder of the meetings, never a way out of them.
                let plain = !id.is_empty() && !id.contains(['/', '\\', ':']) && id != "..";
                system::open_folder(&if str("which") == "meeting" && plain {
                    data.join("meetings").join(id)
                } else {
                    data
                });
            }
            _ => self.send(m),
        }
    }

    /// What only the windows know and Settings shows.
    fn lists(&self) {
        if self.web.is_none() {
            return;
        }
        let mics: Vec<Value> = sound::microphones()
            .into_iter()
            .map(|(id, name)| json!({"id": id, "name": name}))
            .collect();
        let news = json!({"news": {
            "is": "lists", "apps": crate::win::open_apps(), "mics": mics, "login": system::at_sign_in(),
            "version": env!("CARGO_PKG_VERSION"), "taken": self.taken,
        }});
        self.say(&news.to_string());
    }

    // -------------------------------------------------------------- the icon by the clock

    fn show_tray(&mut self) {
        let s = &self.state;
        let does = if self.taking_notes() {
            "taking notes"
        } else if s.live.on && s.live.muted {
            "Live is on, muted"
        } else if s.live.on {
            "Live is on"
        } else if s.status == "failed" {
            "not connected"
        } else {
            "ready"
        };
        let text = format!("{}: {does}", product::NAME);
        if self.tray.as_ref().is_some_and(|(_, t)| *t == text) || self.ending {
            return;
        }
        let new = self.tray.is_none();
        let open = s.live.on && !s.live.muted || self.taking_notes();
        let icon = Picture::new(32, 32, 1.0).map(|p| {
            p.mark(
                [1.0, 1.0, 30.0, 30.0],
                if open { 0xFF3B7DED } else { 0xFF2A2A2A },
                0xFFFFFFFF,
            );
            p.to_icon()
        });
        let Some(icon) = icon else { return };
        let data = NOTIFYICONDATAW {
            hIcon: icon,
            szTip: wide(&text),
            ..self.tray_data()
        };
        // SAFETY: the data outlives the call; the old icon is not shown any more.
        unsafe {
            let _ = Shell_NotifyIconW(if new { NIM_ADD } else { NIM_MODIFY }, &data);
            if let Some((old, _)) = self.tray.replace((icon, text)) {
                let _ = DestroyIcon(old);
            }
        }
    }

    fn tray_data(&self) -> NOTIFYICONDATAW {
        NOTIFYICONDATAW {
            cbSize: size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.main,
            uID: 1,
            uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
            uCallbackMessage: WM_TRAY,
            ..Default::default()
        }
    }

    fn untray(&mut self) {
        // SAFETY: as above.
        let _ = unsafe { Shell_NotifyIconW(NIM_DELETE, &self.tray_data()) };
    }
}

/// `WM_MOUSELEAVE`, which this crate keeps with the common controls.
const WM_MOUSELEAVE_: u32 = 0x02A3;
