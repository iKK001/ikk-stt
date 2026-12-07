//! Windows: the microphone opened with a named signal-processing mode.
//!
//! A shared-mode WASAPI stream gets whatever processing the device's
//! driver applies by default. On laptops with a microphone array that is
//! often made for calls: loud automatic gain and a gate that cuts quiet
//! sound to digital silence. A quiet or unclear voice loses whole words
//! that way before any recogniser hears them (measured 2026-12-07 with
//! one playback recorded in three modes at once: 60 % of the words read
//! in the default mode, 83 % raw, 90 % in the speech mode).
//!
//! `cpal` cannot name a mode, so this module opens the stream itself:
//! `IAudioClient2::SetClientProperties` with the category "speech" (the
//! processing Windows provides for speech recognition) or with the raw
//! option (no processing at all). The blocks go to the same channel as
//! `cpal`'s, as interleaved `f32` at the device's rate.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::Duration;

use tracing::{info, warn};
use windows::core::{HSTRING, PCWSTR};
use windows::Win32::Media::Audio::{
    eCapture, eConsole, AudioCategory_Other, AudioCategory_Speech, AudioClientProperties, IAudioCaptureClient,
    IAudioClient2, IMMDevice, IMMDeviceEnumerator, MMDeviceEnumerator, AUDCLNT_SHAREMODE_SHARED,
    AUDCLNT_STREAMOPTIONS_NONE, AUDCLNT_STREAMOPTIONS_RAW, WAVEFORMATEX, WAVEFORMATEXTENSIBLE,
};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED};

use crate::mmcss::elevate_audio_thread;
use crate::{AudioError, WindowsSignalMode};

/// The device buffer, in 100 ns units.
const BUFFER_HNS: i64 = 2_000_000;
/// How often the buffer is emptied.
const POLL: Duration = Duration::from_millis(5);
/// `AUDCLNT_BUFFERFLAGS_SILENT`: the block holds no sound.
const FLAG_SILENT: u32 = 2;
const FORMAT_PCM: u16 = 1;
const FORMAT_FLOAT: u16 = 3;
const FORMAT_EXTENSIBLE: u16 = 0xFFFE;

/// A running stream; dropping it ends the capture thread.
pub(crate) struct ModeStream {
    stop: Arc<AtomicBool>,
    thread: Option<thread::JoinHandle<()>>,
    pub channels: usize,
    pub rate_hz: u32,
}

impl Drop for ModeStream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}

/// The endpoint id inside one of `cpal`'s device ids (`wasapi:{…}.{…}`).
fn endpoint_id(device_id: &str) -> &str {
    device_id.strip_prefix("wasapi:").unwrap_or(device_id)
}

fn backend(e: windows::core::Error) -> AudioError {
    AudioError::Backend(e.to_string())
}

enum Samples {
    Float,
    Int16,
    Int32,
}

/// Opens the microphone in `mode` and starts it. An error leaves nothing
/// running; the caller may then open the device the ordinary way.
pub(crate) fn open(
    device_id: Option<&str>,
    mode: WindowsSignalMode,
    tx: mpsc::Sender<Vec<f32>>,
    device_error: Arc<AtomicBool>,
) -> Result<ModeStream, AudioError> {
    let stop = Arc::new(AtomicBool::new(false));
    let (ready_tx, ready_rx) = mpsc::channel::<Result<(usize, u32), AudioError>>();
    let id = device_id.map(|d| endpoint_id(d).to_string());
    let flag = stop.clone();
    let thread = thread::Builder::new()
        .name("ikk-capture-mode".into())
        .spawn(move || run(id, mode, tx, device_error, flag, ready_tx))
        .map_err(|e| AudioError::Backend(e.to_string()))?;
    match ready_rx.recv_timeout(Duration::from_secs(5)) {
        Ok(Ok((channels, rate_hz))) => Ok(ModeStream {
            stop,
            thread: Some(thread),
            channels,
            rate_hz,
        }),
        Ok(Err(e)) => {
            let _ = thread.join();
            Err(e)
        }
        Err(_) => {
            stop.store(true, Ordering::SeqCst);
            Err(AudioError::Backend("the microphone did not start in time".into()))
        }
    }
}

struct Opened {
    client: IAudioClient2,
    capture: IAudioCaptureClient,
    channels: usize,
    rate_hz: u32,
    block: usize,
    samples: Samples,
}

fn start(device_id: Option<&str>, mode: WindowsSignalMode) -> Result<Opened, AudioError> {
    unsafe {
        // A thread of its own: the result (already initialised or not)
        // does not matter.
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(backend)?;
        let device: IMMDevice = match device_id {
            Some(id) => devices.GetDevice(PCWSTR(HSTRING::from(id).as_ptr())).map_err(backend)?,
            None => devices.GetDefaultAudioEndpoint(eCapture, eConsole).map_err(backend)?,
        };
        let client: IAudioClient2 = device.Activate(CLSCTX_ALL, None).map_err(backend)?;
        let (category, options) = match mode {
            WindowsSignalMode::Raw => (AudioCategory_Other, AUDCLNT_STREAMOPTIONS_RAW),
            _ => (AudioCategory_Speech, AUDCLNT_STREAMOPTIONS_NONE),
        };
        let properties = AudioClientProperties {
            cbSize: std::mem::size_of::<AudioClientProperties>() as u32,
            bIsOffload: false.into(),
            eCategory: category,
            Options: options,
        };
        client.SetClientProperties(&properties).map_err(backend)?;
        let format: *mut WAVEFORMATEX = client.GetMixFormat().map_err(backend)?;
        let f = *format;
        let tag = if f.wFormatTag == FORMAT_EXTENSIBLE {
            // The sub-format's first field is the plain format tag.
            (*(format as *const WAVEFORMATEXTENSIBLE)).SubFormat.data1 as u16
        } else {
            f.wFormatTag
        };
        let samples = match (tag, f.wBitsPerSample) {
            (FORMAT_FLOAT, 32) => Samples::Float,
            (FORMAT_PCM, 16) => Samples::Int16,
            (FORMAT_PCM, 32) => Samples::Int32,
            (tag, bits) => {
                CoTaskMemFree(Some(format as *const _));
                return Err(AudioError::Backend(format!(
                    "unsupported device format {tag}/{bits} bit"
                )));
            }
        };
        let started = client.Initialize(AUDCLNT_SHAREMODE_SHARED, 0, BUFFER_HNS, 0, format, None);
        CoTaskMemFree(Some(format as *const _));
        started.map_err(backend)?;
        let capture: IAudioCaptureClient = client.GetService().map_err(backend)?;
        client.Start().map_err(backend)?;
        Ok(Opened {
            client,
            capture,
            channels: f.nChannels.max(1) as usize,
            rate_hz: f.nSamplesPerSec,
            block: f.nBlockAlign.max(1) as usize,
            samples,
        })
    }
}

fn run(
    device_id: Option<String>,
    mode: WindowsSignalMode,
    tx: mpsc::Sender<Vec<f32>>,
    device_error: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
    ready: mpsc::Sender<Result<(usize, u32), AudioError>>,
) {
    let open = match start(device_id.as_deref(), mode) {
        Ok(o) => o,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    info!(
        ?mode,
        channels = open.channels,
        rate = open.rate_hz,
        "microphone opened with a signal mode"
    );
    let _ = ready.send(Ok((open.channels, open.rate_hz)));
    elevate_audio_thread();
    let width = open.block / open.channels;
    while !stop.load(Ordering::SeqCst) {
        thread::sleep(POLL);
        loop {
            let packet = unsafe { open.capture.GetNextPacketSize() };
            let frames = match packet {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) => {
                    warn!(%e, "microphone stream ended");
                    device_error.store(true, Ordering::SeqCst);
                    return;
                }
            };
            let mut data = std::ptr::null_mut();
            let (mut got, mut flags) = (frames, 0u32);
            if let Err(e) = unsafe { open.capture.GetBuffer(&mut data, &mut got, &mut flags, None, None) } {
                warn!(%e, "microphone stream ended");
                device_error.store(true, Ordering::SeqCst);
                return;
            }
            let count = got as usize * open.channels;
            let block = if flags & FLAG_SILENT != 0 || data.is_null() {
                vec![0.0; count]
            } else {
                let bytes = unsafe { std::slice::from_raw_parts(data, got as usize * open.block) };
                bytes
                    .chunks_exact(width)
                    .map(|b| match open.samples {
                        Samples::Float => f32::from_le_bytes([b[0], b[1], b[2], b[3]]),
                        Samples::Int16 => i16::from_le_bytes([b[0], b[1]]) as f32 / 32768.0,
                        Samples::Int32 => i32::from_le_bytes([b[0], b[1], b[2], b[3]]) as f32 / 2_147_483_648.0,
                    })
                    .collect()
            };
            let _ = unsafe { open.capture.ReleaseBuffer(got) };
            if tx.send(block).is_err() {
                let _ = unsafe { open.client.Stop() };
                return;
            }
        }
    }
    let _ = unsafe { open.client.Stop() };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_endpoint_id_is_taken_from_the_device_id() {
        assert_eq!(endpoint_id("wasapi:{0.0.1.00000000}.{6c43}"), "{0.0.1.00000000}.{6c43}");
        assert_eq!(endpoint_id("{0.0.1.00000000}.{6c43}"), "{0.0.1.00000000}.{6c43}");
    }
}
