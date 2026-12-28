//! The Home page in Microsoft Edge WebView2. The page is the one built in; it
//! can open nothing else, and all it can do is send the app's own messages.

use std::cell::RefCell;
use std::rc::Rc;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    CreateCoreWebView2EnvironmentWithOptions, ICoreWebView2, ICoreWebView2Controller, ICoreWebView2Settings3,
};
use webview2_com::{
    CoTaskMemPWSTR, CreateCoreWebView2ControllerCompletedHandler, CreateCoreWebView2EnvironmentCompletedHandler,
    NavigationStartingEventHandler, NewWindowRequestedEventHandler, WebMessageReceivedEventHandler,
};
use windows::Win32::Foundation::{E_POINTER, HWND, RECT};
use windows::Win32::UI::WindowsAndMessaging::GetClientRect;
use windows::core::{HSTRING, Interface, PCWSTR, PWSTR};

/// What is said when WebView2 is not there.
pub const MISSING: &str = "The Home window needs Microsoft Edge WebView2, which this PC does not have. Windows 11 and an \
    up-to-date Edge bring it. You can get it from Microsoft: search for \"WebView2 Runtime\". The bar works without it.";

struct Open {
    controller: ICoreWebView2Controller,
    view: ICoreWebView2,
}

/// Opening takes a moment: what is sent before the page listens waits.
#[derive(Default)]
struct Inside {
    open: Option<Open>,
    listens: bool,
    waiting: Vec<String>,
}

#[derive(Clone)]
pub struct Web {
    hwnd: HWND,
    inside: Rc<RefCell<Inside>>,
}

type Said = Rc<dyn Fn(String)>;
type Failed = Rc<dyn Fn(String)>;

impl Web {
    /// `said` gets every message of the page, `failed` why there is no page.
    /// Both are called from this thread's message loop, never from in here.
    pub fn open(hwnd: HWND, html: &'static str, said: Said, failed: Failed) -> Web {
        let web = Web {
            hwnd,
            inside: Rc::default(),
        };
        let folder = std::env::var_os("LOCALAPPDATA")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let data = HSTRING::from(
            folder
                .join(handsfree_client_core::product::NAME)
                .join("WebView2")
                .as_path(),
        );
        let (me, why) = (web.clone(), failed.clone());
        let ready = CreateCoreWebView2EnvironmentCompletedHandler::create(Box::new(move |code, environment| {
            let Some(environment) = code
                .and_then(|()| environment.ok_or(E_POINTER.into()))
                .map_err(|e| why(e.to_string()))
                .ok()
            else {
                return Ok(());
            };
            let (me, why, said) = (me.clone(), why.clone(), said.clone());
            let made = CreateCoreWebView2ControllerCompletedHandler::create(Box::new(move |code, controller| {
                let done = code
                    .and_then(|()| controller.ok_or(E_POINTER.into()))
                    .and_then(|c| me.fill(c, html, said.clone()));
                if let Err(e) = done {
                    why(e.to_string());
                }
                Ok(())
            }));
            // SAFETY: a window of this thread, which lives until the app ends.
            unsafe { environment.CreateCoreWebView2Controller(hwnd, &made) }
        }));
        // SAFETY: the strings outlive the call; the handler is kept by WebView2.
        let started = unsafe { CreateCoreWebView2EnvironmentWithOptions(PCWSTR::null(), &data, None, &ready) };
        if started.is_err() {
            failed(MISSING.into());
        }
        web
    }

    fn fill(&self, controller: ICoreWebView2Controller, html: &str, said: Said) -> windows::core::Result<()> {
        // SAFETY: calls on this thread's own page; every string outlives its call.
        unsafe {
            let view = controller.CoreWebView2()?;
            let settings = view.Settings()?;
            settings.SetAreDevToolsEnabled(false)?;
            settings.SetAreHostObjectsAllowed(false)?;
            settings.SetIsStatusBarEnabled(false)?;
            settings.SetIsZoomControlEnabled(false)?;
            if let Ok(s) = settings.cast::<ICoreWebView2Settings3>() {
                s.SetAreBrowserAcceleratorKeysEnabled(false)?;
            }
            let mut token = 0i64;
            view.add_WebMessageReceived(
                &WebMessageReceivedEventHandler::create(Box::new(move |_, args| {
                    let mut text = PWSTR::null();
                    if let Some(args) = args
                        && args.TryGetWebMessageAsString(&mut text).is_ok()
                    {
                        said(CoTaskMemPWSTR::from(text).to_string());
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            // The built-in page loads once; nothing it could be led to does.
            let first = std::cell::Cell::new(true);
            view.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args
                        && !first.replace(false)
                    {
                        args.SetCancel(true)?;
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            view.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(|_, args| match args {
                    Some(args) => args.SetHandled(true),
                    None => Ok(()),
                })),
                &mut token,
            )?;
            let mut r = RECT::default();
            GetClientRect(self.hwnd, &mut r)?;
            controller.SetBounds(r)?;
            controller.SetIsVisible(true)?;
            view.NavigateToString(&HSTRING::from(html))?;
            self.inside.borrow_mut().open = Some(Open { controller, view });
        }
        Ok(())
    }

    /// The page asked for everything: it listens from now on.
    pub fn listens(&self) {
        let waiting = {
            let mut inside = self.inside.borrow_mut();
            inside.listens = true;
            std::mem::take(&mut inside.waiting)
        };
        for json in waiting {
            self.send(&json);
        }
    }

    pub fn send(&self, json: &str) {
        let mut inside = self.inside.borrow_mut();
        match &inside.open {
            // SAFETY: as above.
            Some(o) if inside.listens => drop(unsafe { o.view.PostWebMessageAsJson(&HSTRING::from(json)) }),
            _ => inside.waiting.push(json.into()),
        }
    }

    pub fn resize(&self) {
        if let Some(o) = &self.inside.borrow().open {
            let mut r = RECT::default();
            // SAFETY: as above.
            unsafe {
                if GetClientRect(self.hwnd, &mut r).is_ok() {
                    let _ = o.controller.SetBounds(r);
                }
            }
        }
    }

    /// The window moved: menus of the page open in the right place.
    pub fn moved(&self) {
        if let Some(o) = &self.inside.borrow().open {
            // SAFETY: as above.
            let _ = unsafe { o.controller.NotifyParentWindowPositionChanged() };
        }
    }

    pub fn focus(&self) {
        use webview2_com::Microsoft::Web::WebView2::Win32::COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC;
        if let Some(o) = &self.inside.borrow().open {
            // SAFETY: as above.
            let _ = unsafe { o.controller.MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC) };
        }
    }
}
