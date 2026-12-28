//! Small things only Windows has: Credential Manager, start at sign-in, the
//! clipboard, folders, and which theme is on.

use windows::Win32::Foundation::{ERROR_NOT_FOUND, HANDLE, HWND};
use windows::Win32::Security::Credentials::{
    CRED_PERSIST_LOCAL_MACHINE, CRED_TYPE_GENERIC, CREDENTIALW, CredDeleteW, CredFree, CredReadW, CredWriteW,
};
use windows::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, OpenClipboard, SetClipboardData};
use windows::Win32::System::Memory::{GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock};
use windows::Win32::System::Ole::CF_UNICODETEXT;
use windows::Win32::System::Registry::{
    HKEY_CURRENT_USER, REG_SZ, RRF_RT_REG_DWORD, RRF_RT_REG_SZ, RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW,
};
use windows::Win32::UI::Shell::ShellExecuteW;
use windows::Win32::UI::WindowsAndMessaging::{CreateIconFromResourceEx, HICON, LR_DEFAULTCOLOR, SW_SHOWNORMAL};
use windows::core::{HSTRING, PCWSTR, PWSTR, w};

use handsfree_client_core::product;

fn target(name: &str) -> HSTRING {
    HSTRING::from(format!("{}/{name}", product::NAME))
}

/// A key or token from Windows Credential Manager.
pub fn secret(name: &str) -> Option<String> {
    let mut found: *mut CREDENTIALW = std::ptr::null_mut();
    // SAFETY: what is found is read before it is freed.
    unsafe {
        CredReadW(&target(name), CRED_TYPE_GENERIC, None, &mut found).ok()?;
        let c = &*found;
        let bytes = std::slice::from_raw_parts(c.CredentialBlob, c.CredentialBlobSize as usize).to_vec();
        CredFree(found as *const _);
        String::from_utf8(bytes).ok().filter(|s| !s.is_empty())
    }
}

pub fn set_secret(name: &str, value: &str) -> Result<(), String> {
    let target = target(name);
    // SAFETY: every pointer outlives the call that reads it.
    unsafe {
        if value.is_empty() {
            return match CredDeleteW(&target, CRED_TYPE_GENERIC, None) {
                Err(e) if e.code() != ERROR_NOT_FOUND.to_hresult() => Err(format!("Credential Manager: {e}")),
                _ => Ok(()),
            };
        }
        let mut bytes = value.as_bytes().to_vec();
        let mut user: Vec<u16> = "Handsfree\0".encode_utf16().collect();
        let c = CREDENTIALW {
            Type: CRED_TYPE_GENERIC,
            TargetName: PWSTR(target.as_ptr() as *mut _),
            CredentialBlobSize: bytes.len() as u32,
            CredentialBlob: bytes.as_mut_ptr(),
            Persist: CRED_PERSIST_LOCAL_MACHINE,
            UserName: PWSTR(user.as_mut_ptr()),
            ..Default::default()
        };
        CredWriteW(&c, 0).map_err(|e| format!("Credential Manager: {e}"))
    }
}

const RUN: PCWSTR = w!(r"Software\Microsoft\Windows\CurrentVersion\Run");

pub fn at_sign_in() -> bool {
    // SAFETY: only asks whether the value is there.
    unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            RUN,
            &HSTRING::from(product::NAME),
            RRF_RT_REG_SZ,
            None,
            None,
            None,
        )
    }
    .is_ok()
}

pub fn set_at_sign_in(on: bool) {
    let name = HSTRING::from(product::NAME);
    // SAFETY: the text and its length are this function's.
    unsafe {
        if on {
            let exe = std::env::current_exe().unwrap_or_default();
            let line = HSTRING::from(format!("\"{}\" --quiet", exe.display()));
            let bytes = (line.len() + 1) * 2;
            let _ = RegSetKeyValueW(
                HKEY_CURRENT_USER,
                RUN,
                &name,
                REG_SZ.0,
                Some(line.as_ptr() as *const _),
                bytes as u32,
            );
        } else {
            let _ = RegDeleteKeyValueW(HKEY_CURRENT_USER, RUN, &name);
        }
    }
}

/// The user's windows are dark.
pub fn dark() -> bool {
    let (mut light, mut size) = (1u32, 4u32);
    let key = w!(r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
    // SAFETY: a DWORD into a u32.
    let read = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            key,
            w!("AppsUseLightTheme"),
            RRF_RT_REG_DWORD,
            None,
            Some(&mut light as *mut u32 as *mut _),
            Some(&mut size),
        )
    };
    read.is_ok() && light == 0
}

pub fn copy(owner: HWND, text: &str) {
    let mut wide: Vec<u16> = text
        .replace("\r\n", "\n")
        .replace('\n', "\r\n")
        .encode_utf16()
        .collect();
    wide.push(0);
    // SAFETY: the memory is as large as the text; the clipboard owns it afterwards.
    unsafe {
        if OpenClipboard(Some(owner)).is_err() {
            return;
        }
        let _ = EmptyClipboard();
        if let Ok(mem) = GlobalAlloc(GMEM_MOVEABLE, wide.len() * 2) {
            let to = GlobalLock(mem) as *mut u16;
            if !to.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), to, wide.len());
                let _ = GlobalUnlock(mem);
                let _ = SetClipboardData(CF_UNICODETEXT.0 as u32, Some(HANDLE(mem.0)));
            }
        }
        let _ = CloseClipboard();
    }
}

/// The app's icon in the size asked for, or the nearest larger one.
pub fn app_icon(size: i32) -> HICON {
    const ICO: &[u8] = include_bytes!("../../packaging/handsfree.ico");
    let word = |at: usize| u32::from_le_bytes([ICO[at], ICO[at + 1], ICO[at + 2], ICO[at + 3]]) as usize;
    let pictures = (0..ICO[4] as usize).map(|i| 6 + i * 16);
    let width = |e: &usize| if ICO[*e] == 0 { 256 } else { ICO[*e] as i32 };
    let best = pictures
        .clone()
        .filter(|e| width(e) >= size)
        .min_by_key(width)
        .or(pictures.max_by_key(width));
    let Some(e) = best else { return HICON::default() };
    let picture = &ICO[word(e + 12)..word(e + 12) + word(e + 8)];
    // SAFETY: a whole picture of the icon file; Windows copies it.
    unsafe { CreateIconFromResourceEx(picture, true, 0x0003_0000, size, size, LR_DEFAULTCOLOR) }.unwrap_or_default()
}

/// Where Windows says which apps may use the microphone.
pub fn microphone_settings() {
    // SAFETY: strings of the program itself.
    unsafe {
        ShellExecuteW(
            None,
            w!("open"),
            w!("ms-settings:privacy-microphone"),
            None,
            None,
            SW_SHOWNORMAL,
        )
    };
}

/// A folder in Explorer.
pub fn open_folder(path: &std::path::Path) {
    if path.is_dir() {
        // SAFETY: the strings outlive the call.
        unsafe { ShellExecuteW(None, w!("open"), &HSTRING::from(path), None, None, SW_SHOWNORMAL) };
    }
}
