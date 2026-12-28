//! Pages in Microsoft Edge WebView2. Home is the one built in; it can open
//! nothing else, and all it can do is send the app's own messages. The other
//! is the engine's page of what it learned, from this PC only, and it can
//! send the app nothing.

use std::cell::RefCell;
use std::rc::Rc;

use webview2_com::Microsoft::Web::WebView2::Win32::{
    CreateCoreWebView2EnvironmentWithOptions, ICoreWebView2, ICoreWebView2Controller, ICoreWebView2Settings3,
};
use webview2_com::{
    CoTaskMemPWSTR, CreateCoreWebView2ControllerCompletedHandler, CreateCoreWebView2EnvironmentCompletedHandler,
    NavigationCompletedEventHandler, NavigationStartingEventHandler, NewWindowRequestedEventHandler,
    WebMessageReceivedEventHandler,
};
use windows::Win32::Foundation::{E_POINTER, HWND, RECT};
use windows::Win32::UI::WindowsAndMessaging::GetClientRect;
use windows::core::{BOOL, HSTRING, Interface, PCWSTR, PWSTR};

use super::learned::Address;

/// What is said when WebView2 is not there.
pub const MISSING: &str = "The Home window needs Microsoft Edge WebView2, which this PC does not have. Windows 11 and an \
    up-to-date Edge bring it. You can get it from Microsoft: search for \"WebView2 Runtime\". The bar works without it.";

#[derive(Clone)]
struct Open {
    controller: ICoreWebView2Controller,
    view: ICoreWebView2,
}

/// What a view shows.
#[derive(Clone)]
pub enum Shows {
    /// The built-in page, whose messages the app takes.
    Page(&'static str),
    /// The engine's page. It only says whether it is there: "up" or "down".
    Engine(Address),
}

/// Opening takes a moment: what is sent before the page listens waits.
#[derive(Default)]
struct Inside {
    open: Option<Open>,
    listens: bool,
    waiting: Vec<String>,
    /// The part of the window's width it has, in pixels from the left.
    from: i32,
    to: Option<i32>,
    hidden: bool,
    /// The engine's page, which may move while the view opens.
    address: Option<Address>,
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
    pub fn open(hwnd: HWND, shows: Shows, said: Said, failed: Failed) -> Web {
        let web = Web {
            hwnd,
            inside: Rc::default(),
        };
        if let Shows::Engine(a) = &shows {
            let mut inside = web.inside.borrow_mut();
            inside.address = Some(a.clone());
            inside.hidden = true; // until the page is there
        }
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
            let (me, why, said, shows) = (me.clone(), why.clone(), said.clone(), shows.clone());
            let made = CreateCoreWebView2ControllerCompletedHandler::create(Box::new(move |code, controller| {
                let done = code
                    .and_then(|()| controller.ok_or(E_POINTER.into()))
                    .and_then(|c| me.fill(c, &shows, said.clone()));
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

    fn fill(&self, controller: ICoreWebView2Controller, shows: &Shows, said: Said) -> windows::core::Result<()> {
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
            view.add_NewWindowRequested(
                &NewWindowRequestedEventHandler::create(Box::new(|_, args| match args {
                    Some(args) => args.SetHandled(true),
                    None => Ok(()),
                })),
                &mut token,
            )?;
            let html = match shows {
                Shows::Page(html) => *html,
                Shows::Engine(_) => {
                    settings.SetIsWebMessageEnabled(false)?;
                    return self.fill_engine(controller, view, said);
                }
            };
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
            view.NavigateToString(&HSTRING::from(html))?;
            self.inside.borrow_mut().open = Some(Open { controller, view });
        }
        self.resize();
        Ok(())
    }

    /// The engine's page: its own address, and nothing it could be led to.
    fn fill_engine(
        &self,
        controller: ICoreWebView2Controller,
        view: ICoreWebView2,
        said: Said,
    ) -> windows::core::Result<()> {
        let mut token = 0i64;
        let inside = self.inside.clone();
        let within = move |uri: &str| {
            let inside = inside.borrow();
            inside.address.as_ref().is_some_and(|a| uri.starts_with(&a.within))
        };
        // SAFETY: as above.
        unsafe {
            view.add_NavigationStarting(
                &NavigationStartingEventHandler::create(Box::new(move |_, args| {
                    if let Some(args) = args {
                        let mut uri = PWSTR::null();
                        args.Uri(&mut uri)?;
                        if !within(&CoTaskMemPWSTR::from(uri).to_string()) {
                            args.SetCancel(true)?;
                        }
                    }
                    Ok(())
                })),
                &mut token,
            )?;
            view.add_NavigationCompleted(
                &NavigationCompletedEventHandler::create(Box::new(move |_, args| {
                    let mut fine = BOOL(0);
                    if let Some(args) = args {
                        args.IsSuccess(&mut fine)?;
                    }
                    said(if fine.as_bool() { "up" } else { "down" }.into());
                    Ok(())
                })),
                &mut token,
            )?;
        }
        self.inside.borrow_mut().open = Some(Open { controller, view });
        self.resize();
        let address = self.inside.borrow().address.clone();
        if let Some(a) = address {
            self.go(a);
        }
        Ok(())
    }

    /// Show the engine's page at this address.
    pub fn go(&self, a: Address) {
        let open = {
            let mut inside = self.inside.borrow_mut();
            inside.address = Some(a.clone());
            inside.open.clone()
        };
        if let Some(o) = open {
            // SAFETY: as above.
            let _ = unsafe { o.view.Navigate(&HSTRING::from(a.url)) };
        }
    }

    /// Its part of the window: from `from` to `to`, or to the right edge.
    pub fn place(&self, from: i32, to: Option<i32>, hidden: bool) {
        {
            let mut inside = self.inside.borrow_mut();
            (inside.from, inside.to, inside.hidden) = (from, to, hidden);
        }
        self.resize();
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
        let inside = self.inside.borrow();
        if let Some(o) = &inside.open {
            let mut r = RECT::default();
            // SAFETY: as above.
            unsafe {
                if GetClientRect(self.hwnd, &mut r).is_ok() {
                    r.right = inside.to.unwrap_or(r.right).min(r.right);
                    r.left = inside.from.min(r.right);
                    let _ = o.controller.SetBounds(r);
                    let _ = o.controller.SetIsVisible(!inside.hidden);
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
