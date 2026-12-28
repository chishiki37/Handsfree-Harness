//! Which microphones there are, and replies read out loud (SAPI).

use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
use windows::Win32::Media::Audio::{DEVICE_STATE_ACTIVE, IMMDeviceEnumerator, MMDeviceEnumerator, eCapture};
use windows::Win32::Media::Speech::{
    ISpVoice, SPF_ASYNC, SPF_IS_NOT_XML, SPF_PURGEBEFORESPEAK, SPRS_IS_SPEAKING, SPVOICESTATUS, SpVoice,
};
use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
use windows::Win32::System::Com::{CLSCTX_ALL, CoCreateInstance, CoTaskMemFree, STGM_READ};
use windows::core::HSTRING;

/// Id and name of each microphone that can be used now.
pub fn microphones() -> Vec<(String, String)> {
    let mut out = Vec::new();
    // SAFETY: COM runs on this thread; the id is freed after it was copied.
    let _ = unsafe {
        (|| -> windows::core::Result<()> {
            let all: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
            let list = all.EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE)?;
            for i in 0..list.GetCount()? {
                let device = list.Item(i)?;
                let id = device.GetId()?;
                let text = id.to_string().unwrap_or_default();
                CoTaskMemFree(Some(id.0 as *const _));
                let store = device.OpenPropertyStore(STGM_READ)?;
                let name = PropVariantToStringAlloc(&store.GetValue(&PKEY_Device_FriendlyName)?)?;
                let friendly = name.to_string().unwrap_or_default();
                CoTaskMemFree(Some(name.0 as *const _));
                out.push((text, friendly));
            }
            Ok(())
        })()
    };
    out
}

/// Reads one thing at a time; a new one cuts off the last.
#[derive(Default)]
pub struct Voice {
    voice: Option<ISpVoice>,
}

/// Long replies are for reading: this much is said.
const MOST: usize = 1200;

impl Voice {
    pub fn say(&mut self, text: &str) {
        let text: String = text.chars().take(MOST).collect();
        // SAFETY: COM runs on this thread; the words are copied by the call.
        unsafe {
            if self.voice.is_none() {
                self.voice = CoCreateInstance(&SpVoice, None, CLSCTX_ALL).ok();
            }
            if let Some(v) = &self.voice {
                let how = (SPF_ASYNC.0 | SPF_PURGEBEFORESPEAK.0 | SPF_IS_NOT_XML.0) as u32;
                let _ = v.Speak(&HSTRING::from(text), how, None);
            }
        }
    }

    pub fn hush(&mut self) {
        if let Some(v) = &self.voice {
            // SAFETY: as above; no words, only the cut.
            let _ = unsafe { v.Speak(None, SPF_PURGEBEFORESPEAK.0 as u32, None) };
        }
    }

    pub fn speaking(&self) -> bool {
        let Some(v) = &self.voice else { return false };
        let mut s = SPVOICESTATUS::default();
        // SAFETY: an out value of this function.
        unsafe { v.GetStatus(&mut s, std::ptr::null_mut()) }.is_ok() && s.dwRunningState == SPRS_IS_SPEAKING.0 as u32
    }
}
