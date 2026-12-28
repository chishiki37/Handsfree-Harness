//! Sees a job the user shows, on a thread of its own: the raw input comes from
//! the same listen-only hooks as Esc twice, the controls from UI Automation.
//! What is kept of it is decided in the core (`demonstration`).
//!
//! Only names, roles and what a plain field says are read, never a password
//! field, never a terminal, a password manager or the taskbar. In Private mode
//! only the bound app is seen.

use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use handsfree_client_core::demonstration::{
    Control, Eyes, Field, LONG_TEXT, Raw, Recorder, Rect, Text, Watcher, app_name, beside, is_closed, line,
};
use handsfree_client_core::privacy::TargetBinding;
use handsfree_client_core::protocol::WatchStep;
use windows::Win32::Foundation::{HWND, POINT};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
};
use windows::Win32::UI::Accessibility::{
    CUIAutomation, IUIAutomation, IUIAutomationElement, IUIAutomationTreeWalker, IUIAutomationValuePattern,
    UIA_ValuePatternId,
};
use windows::Win32::UI::WindowsAndMessaging::{GA_ROOT, GetAncestor, GetForegroundWindow, WindowFromPoint};

use super::{monitor, probe};
use crate::uia::{self, control};

/// The taskbar, the task switcher and the notification area: which app is
/// used next shows by itself.
const SHELL_CLASSES: [&str; 5] = [
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "XamlExplorerHostIslandWindow",
    "MultitaskingViewFrame",
    "NotifyIconOverflowWindow",
];
/// What a press is for: the words or the picture inside one stand for it.
const PRESSED: [i32; 12] = [
    control::BUTTON,
    control::SPLIT_BUTTON,
    control::CHECK_BOX,
    control::RADIO_BUTTON,
    control::COMBO_BOX,
    control::EDIT,
    control::HYPERLINK,
    control::LIST_ITEM,
    control::MENU_ITEM,
    control::TAB_ITEM,
    control::TREE_ITEM,
    control::DATA_ITEM,
];

struct WinEyes {
    uia: IUIAutomation,
    walker: IUIAutomationTreeWalker,
    only: Option<TargetBinding>,
    /// The field read last, and its number.
    last: Option<(IUIAutomationElement, u64)>,
    fields: u64,
}

impl WinEyes {
    fn new(only: Option<TargetBinding>) -> Result<Self, String> {
        // SAFETY: COM is initialized on this thread (see `run`).
        unsafe {
            let uia: IUIAutomation = CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER)
                .map_err(|e| format!("watch: UI Automation: {e}"))?;
            let walker = uia
                .ControlViewWalker()
                .map_err(|e| format!("watch: control view: {e}"))?;
            Ok(WinEyes {
                uia,
                walker,
                only,
                last: None,
                fields: 0,
            })
        }
    }

    /// The app's name, when it may be seen.
    fn app(&self, pid: u32) -> Option<String> {
        if self
            .only
            .is_some_and(|t| t.pid != pid || probe::start_time(pid) != Some(t.start_time))
        {
            return None;
        }
        let path = probe::image_path(pid).filter(|p| pid != std::process::id() && !is_closed(p))?;
        Some(app_name(&path))
    }

    fn pid(e: &IUIAutomationElement) -> u32 {
        // SAFETY: a property read on a live element; 0 is no process.
        unsafe { e.CurrentProcessId() }.unwrap_or(0) as u32
    }

    fn kind(e: &IUIAutomationElement) -> i32 {
        // SAFETY: as above.
        unsafe { e.CurrentControlType() }.map(|c| c.0).unwrap_or(0)
    }

    /// Unknown counts as one.
    fn password(e: &IUIAutomationElement) -> bool {
        // SAFETY: as above.
        unsafe { e.CurrentIsPassword() }.map(|b| b.as_bool()).unwrap_or(true)
    }

    fn name(e: &IUIAutomationElement) -> String {
        // SAFETY: as above.
        unsafe { e.CurrentName() }
            .map(|s| line(&s.to_string(), 160))
            .unwrap_or_default()
    }

    fn rect(e: &IUIAutomationElement) -> Rect {
        // SAFETY: as above.
        let r = unsafe { e.CurrentBoundingRectangle() }.unwrap_or_default();
        [r.left as f64, r.top as f64, r.right as f64, r.bottom as f64]
    }

    fn parent(&self, e: &IUIAutomationElement) -> Option<IUIAutomationElement> {
        // SAFETY: a walk on this thread's client; no parent is an error here.
        unsafe { self.walker.GetParentElement(e) }.ok()
    }

    /// The words next to `e`: the text elements that share its parent.
    fn texts_around(&self, e: &IUIAutomationElement) -> Vec<(String, Rect)> {
        let mut out = Vec::new();
        let Some(parent) = self.parent(e) else { return out };
        // SAFETY: as above.
        let mut child = unsafe { self.walker.GetFirstChildElement(&parent) }.ok();
        for _ in 0..80 {
            let Some(c) = child else { break };
            if Self::kind(&c) == control::TEXT {
                let name = Self::name(&c);
                if !name.is_empty() {
                    out.push((name, Self::rect(&c)));
                }
            }
            // SAFETY: as above.
            child = unsafe { self.walker.GetNextSiblingElement(&c) }.ok();
        }
        out
    }

    fn describe(&self, e: &IUIAutomationElement, app: String) -> Control {
        let kind = Self::kind(e);
        let name = Self::name(e);
        let mut row = String::new();
        if !matches!(kind, control::LIST_ITEM | control::DATA_ITEM | control::TREE_ITEM) {
            let mut up = self.parent(e);
            for _ in 0..6 {
                let Some(p) = up else { break };
                match Self::kind(&p) {
                    control::LIST_ITEM | control::DATA_ITEM | control::TREE_ITEM => {
                        row = Self::name(&p);
                        break;
                    }
                    control::WINDOW | control::DOCUMENT => break,
                    _ => up = self.parent(&p),
                }
            }
        }
        let near = if name.is_empty() {
            beside(Self::rect(e), &self.texts_around(e)).unwrap_or_default()
        } else {
            String::new()
        };
        Control {
            app,
            role: uia::role(kind).into(),
            name,
            row,
            near: line(&near, 80),
        }
    }

    /// What a plain field says. None: it cannot be typed in, or not be read.
    fn text(e: &IUIAutomationElement) -> Option<Text> {
        if Self::password(e) {
            return Some(Text::Secret);
        }
        // SAFETY: pattern reads on a live element that is no password field.
        let value = unsafe {
            let p = e
                .GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId)
                .ok()?;
            if p.CurrentIsReadOnly().map(|b| b.as_bool()).unwrap_or(true) {
                return None; // a web page is a document whose value is its address
            }
            p.CurrentValue().ok()?.to_string()
        };
        Some(if value.chars().count() > LONG_TEXT {
            Text::Long
        } else {
            Text::Is(value)
        })
    }
}

impl Eyes for WinEyes {
    fn control(&mut self, x: i32, y: i32) -> Option<Control> {
        let at = POINT { x, y };
        // SAFETY: plain queries; a null window has no class and no process.
        let root: HWND = unsafe { GetAncestor(WindowFromPoint(at), GA_ROOT) };
        if root.is_invalid() || SHELL_CLASSES.contains(&probe::class_name(root).as_str()) {
            return None;
        }
        // The process first: nothing is asked of an app that is not seen.
        self.app(probe::owner_of(root).0)?;
        // SAFETY: a hit test on this thread's client.
        let hit = unsafe { self.uia.ElementFromPoint(at) }.ok()?;
        let app = self.app(Self::pid(&hit))?;
        let mut found = None;
        let mut up = Some(hit.clone());
        for _ in 0..7 {
            let Some(e) = up else { break };
            let kind = Self::kind(&e);
            if PRESSED.contains(&kind) {
                found = Some(e);
                break;
            }
            if matches!(kind, control::WINDOW | control::DOCUMENT) {
                break;
            }
            up = self.parent(&e);
        }
        let e = match found {
            Some(e) => e,
            // A picture or words that take a click of their own.
            None if matches!(Self::kind(&hit), control::TEXT | control::IMAGE) => hit,
            None => return None,
        };
        // A password field is seen once the cursor is in it.
        (!Self::password(&e)).then(|| self.describe(&e, app))
    }

    fn field(&mut self) -> Option<Field> {
        // SAFETY: a query on this thread's client.
        let e = unsafe { self.uia.GetFocusedElement() }.ok()?;
        let app = self.app(Self::pid(&e))?;
        if !matches!(uia::role(Self::kind(&e)), "field" | "combobox" | "document") {
            return None;
        }
        let text = Self::text(&e)?;
        let id = match &self.last {
            // SAFETY: both elements are from this thread's client.
            Some((old, id)) if unsafe { self.uia.CompareElements(old, &e) }.is_ok_and(|b| b.as_bool()) => *id,
            _ => {
                self.fields += 1;
                self.last = Some((e.clone(), self.fields));
                self.fields
            }
        };
        let control = self.describe(&e, app);
        Some(Field { id, control, text })
    }

    fn front_app(&mut self) -> Option<String> {
        // SAFETY: a plain query; no window has no process.
        let front = unsafe { GetForegroundWindow() };
        if front.is_invalid() || SHELL_CLASSES.contains(&probe::class_name(front).as_str()) {
            return None;
        }
        self.app(probe::owner_of(front).0)
    }
}

/// The hooks must be on (`monitor::Monitor::start`) before `start`.
pub struct WinRecorder {
    only: Option<TargetBinding>,
    steps: Option<Receiver<WatchStep>>,
    thread: Option<JoinHandle<()>>,
}

impl WinRecorder {
    pub fn new(only: Option<TargetBinding>) -> Self {
        WinRecorder {
            only,
            steps: None,
            thread: None,
        }
    }
}

impl Recorder for WinRecorder {
    fn start(&mut self) -> Result<(), String> {
        self.stop();
        let (tx, steps) = channel();
        let (ready, started) = channel();
        let raw = monitor::watch_raw()?;
        let only = self.only;
        let thread = std::thread::Builder::new()
            .name("handsfree-watch".into())
            .spawn(move || run(only, raw, &tx, &ready))
            .map_err(|e| format!("watch: {e}"))?;
        self.thread = Some(thread);
        self.steps = Some(steps);
        match started.recv_timeout(Duration::from_secs(5)) {
            Ok(r) => r,
            Err(_) => Err("watch: UI Automation did not answer".into()),
        }
    }

    fn stop(&mut self) {
        // The thread ends when its input does; one that hangs in an app is left behind.
        monitor::unwatch_raw();
        self.thread = None;
    }

    fn drain(&mut self) -> Vec<WatchStep> {
        self.steps.as_ref().map(|r| r.try_iter().collect()).unwrap_or_default()
    }
}

impl Drop for WinRecorder {
    fn drop(&mut self) {
        self.stop();
    }
}

fn run(only: Option<TargetBinding>, raw: Receiver<Raw>, steps: &Sender<WatchStep>, ready: &Sender<Result<(), String>>) {
    // SAFETY: this thread's own apartment, left at its end.
    if unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.is_err() {
        let _ = ready.send(Err("watch: COM is not available".into()));
        return;
    }
    match WinEyes::new(only) {
        Err(e) => {
            let _ = ready.send(Err(e));
        }
        Ok(eyes) => {
            let _ = ready.send(Ok(()));
            let began = Instant::now();
            let mut w = Watcher::new(eyes);
            loop {
                let got = raw.recv_timeout(Duration::from_millis(20));
                let now = began.elapsed().as_secs_f64();
                match got {
                    Ok(r) => w.saw(r, now),
                    Err(RecvTimeoutError::Timeout) => {}
                    Err(RecvTimeoutError::Disconnected) => break,
                }
                w.tick(now);
                if w.take().into_iter().any(|s| steps.send(s).is_err()) {
                    break;
                }
            }
        }
    }
    // SAFETY: matches CoInitializeEx above; every UIA object of this thread is dropped.
    unsafe { CoUninitialize() };
}
