//! A microphone through WASAPI, shared with other apps: the default one, or
//! the one with this id while it is there. Windows converts to the rate and
//! format the engine takes. Opened by `start`, only for a run the user asked
//! to speak in, and closed by `stop`.
//!
//! `playback` reads what the PC plays instead, for meeting notes.
use std::time::Instant;

use handsfree_client_core::voice::{Microphone, RATE};
use windows::Win32::Foundation::E_ACCESSDENIED;
use windows::Win32::Media::Audio::{
    AUDCLNT_BUFFERFLAGS_SILENT, AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM,
    AUDCLNT_STREAMFLAGS_LOOPBACK, AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY, DEVICE_STATE_ACTIVE, IAudioCaptureClient,
    IAudioClient, IMMDeviceEnumerator, MMDeviceEnumerator, WAVE_FORMAT_PCM, WAVEFORMATEX, eCapture, eConsole, eRender,
};
use windows::Win32::System::Com::{CLSCTX_ALL, CoCreateInstance};
use windows::core::HSTRING;

const BUFFER_100NS: i64 = 10_000_000; // one second

#[derive(Default)]
pub struct WinMicrophone {
    open: Option<(IAudioClient, IAudioCaptureClient)>,
    /// Empty: the default one.
    id: String,
    playback: bool,
    /// Since when it is open, and how many samples were read.
    since: Option<(Instant, u64)>,
}

impl WinMicrophone {
    pub fn with_id(id: &str) -> Self {
        let mut m = Self::default();
        m.id = id.into();
        m
    }

    pub fn playback() -> Self {
        let mut m = Self::default();
        m.playback = true;
        m
    }
}

fn why(what: &str, e: windows::core::Error) -> String {
    if e.code() == E_ACCESSDENIED {
        return "microphone: Windows does not let apps use it. Turn on Settings > Privacy & security > Microphone > \
                Let desktop apps access your microphone"
            .into();
    }
    format!("microphone: {what}: {e}")
}

impl Microphone for WinMicrophone {
    fn start(&mut self) -> Result<(), String> {
        let format = WAVEFORMATEX {
            wFormatTag: WAVE_FORMAT_PCM as u16,
            nChannels: 1,
            nSamplesPerSec: RATE as u32,
            nAvgBytesPerSec: RATE as u32 * 2,
            nBlockAlign: 2,
            wBitsPerSample: 16,
            cbSize: 0,
        };
        // SAFETY: COM is initialized on this thread (win::init); `format`
        // outlives the call that reads it.
        unsafe {
            let devices: IMMDeviceEnumerator =
                CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| why("Windows audio", e))?;
            let named = (!self.id.is_empty() && !self.playback)
                .then(|| devices.GetDevice(&HSTRING::from(self.id.as_str())).ok())
                .flatten()
                .filter(|d| d.GetState().is_ok_and(|s| s == DEVICE_STATE_ACTIVE));
            let device = match named {
                Some(d) => d,
                None => devices
                    .GetDefaultAudioEndpoint(if self.playback { eRender } else { eCapture }, eConsole)
                    .map_err(|e| why("none found. Plug one in, or pick one in Settings > Sound", e))?,
            };
            let loopback = if self.playback { AUDCLNT_STREAMFLAGS_LOOPBACK } else { 0 };
            let client: IAudioClient = device
                .Activate(CLSCTX_ALL, None)
                .map_err(|e| why("could not be opened", e))?;
            client
                .Initialize(
                    AUDCLNT_SHAREMODE_SHARED,
                    AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY | loopback,
                    BUFFER_100NS,
                    0,
                    &format,
                    None,
                )
                .map_err(|e| why("could not be opened", e))?;
            let capture: IAudioCaptureClient = client.GetService().map_err(|e| why("could not be read", e))?;
            client.Start().map_err(|e| why("could not start", e))?;
            self.open = Some((client, capture));
            self.since = Some((Instant::now(), 0));
        }
        Ok(())
    }

    fn read(&mut self) -> Result<Vec<i16>, String> {
        let Some((_, capture)) = &self.open else {
            return Err("microphone: not open".into());
        };
        let mut out = Vec::new();
        // SAFETY: each buffer is `frames` samples of the one-channel 16-bit
        // format asked for, read before it is given back.
        unsafe {
            while capture.GetNextPacketSize().map_err(|e| why("stopped", e))? > 0 {
                let (mut data, mut frames, mut flags) = (std::ptr::null_mut(), 0u32, 0u32);
                capture
                    .GetBuffer(&mut data, &mut frames, &mut flags, None, None)
                    .map_err(|e| why("stopped", e))?;
                if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 || data.is_null() {
                    out.resize(out.len() + frames as usize, 0);
                } else {
                    out.extend_from_slice(std::slice::from_raw_parts(data as *const i16, frames as usize));
                }
                capture.ReleaseBuffer(frames).map_err(|e| why("stopped", e))?;
            }
        }
        if let Some((since, read)) = &mut self.since
            && self.playback
        {
            // Nothing comes while the PC is quiet, so the quiet is put in:
            // without it no sentence would ever end.
            let due = (since.elapsed().as_millis() as u64).saturating_sub(300) * RATE as u64 / 1000;
            let missing = due.saturating_sub(*read + out.len() as u64);
            if out.is_empty() && missing > 0 {
                out.resize(missing as usize, 0);
            }
            *read += out.len() as u64;
        }
        Ok(out)
    }

    fn stop(&mut self) {
        if let Some((client, _)) = self.open.take() {
            // SAFETY: a live client of this thread; it is released right after.
            unsafe {
                let _ = client.Stop();
            }
        }
    }
}

impl Drop for WinMicrophone {
    fn drop(&mut self) {
        self.stop();
    }
}
