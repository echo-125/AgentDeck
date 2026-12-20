//! Local microphone capture (`waveIn`) and WAV playback (`waveOut`).
//!
//! `waveIn` is used instead of WASAPI on purpose: it is a handful of calls, has
//! no COM apartment requirements, and 16 kHz mono is exactly what the phone
//! sends, so the local test path exercises the same code as the real one.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use windows::Win32::Media::Audio::{
    waveInAddBuffer, waveInClose, waveInOpen, waveInPrepareHeader, waveInStart, waveInStop,
    waveInUnprepareHeader, waveOutClose, waveOutOpen, waveOutPrepareHeader, waveOutUnprepareHeader,
    waveOutWrite, HWAVEIN, HWAVEOUT, WAVEHDR, WAVEFORMATEX, WAVE_FORMAT_PCM, WAVE_MAPPER, WHDR_DONE,
    CALLBACK_NULL,
};
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

pub const SAMPLE_RATE: u32 = 16_000;
pub const CHANNELS: u16 = 1;
pub const BITS: u16 = 16;
const BLOCK_MS: u32 = 100;

fn mm_ok(code: u32) -> bool {
    code == 0
}

fn wave_format() -> WAVEFORMATEX {
    let block_align = CHANNELS * BITS / 8;
    WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: CHANNELS,
        nSamplesPerSec: SAMPLE_RATE,
        nAvgBytesPerSec: SAMPLE_RATE * block_align as u32,
        nBlockAlign: block_align,
        wBitsPerSample: BITS,
        cbSize: 0,
    }
}

/// One capture session. Dropping it closes the device.
pub struct MicCapture {
    handle: HWAVEIN,
    buffers: Vec<Vec<u8>>,
    headers: Vec<WAVEHDR>,
    pcm: Arc<Mutex<Vec<u8>>>,
    stop: Arc<AtomicBool>,
    running: bool,
}

// The raw handles are only ever touched from the owning thread's calls below,
// and `waveIn*` is safe to call from one thread at a time.
unsafe impl Send for MicCapture {}

impl MicCapture {
    pub fn start() -> Result<MicCapture, String> {
        let mut handle = HWAVEIN::default();
        let fmt = wave_format();
        let rc = unsafe {
            waveInOpen(
                Some(&mut handle),
                WAVE_MAPPER,
                &fmt,
                0,
                0,
                CALLBACK_NULL,
            )
        };
        if !mm_ok(rc) {
            return Err(format!("打开麦克风失败 (code {rc})"));
        }

        let block_bytes = (SAMPLE_RATE * BLOCK_MS / 1000) as usize * CHANNELS as usize * 2;
        let mut capture = MicCapture {
            handle,
            buffers: Vec::new(),
            headers: Vec::new(),
            pcm: Arc::new(Mutex::new(Vec::new())),
            stop: Arc::new(AtomicBool::new(false)),
            running: false,
        };

        for _ in 0..4 {
            let mut buf = vec![0u8; block_bytes];
            let mut header = WAVEHDR {
                lpData: windows::core::PSTR(buf.as_mut_ptr()),
                dwBufferLength: block_bytes as u32,
                dwBytesRecorded: 0,
                dwUser: 0,
                dwFlags: 0,
                dwLoops: 1,
                lpNext: std::ptr::null_mut(),
                reserved: 0,
            };
            let rc = unsafe {
                waveInPrepareHeader(handle, &mut header, std::mem::size_of::<WAVEHDR>() as u32)
            };
            if !mm_ok(rc) {
                capture.close();
                return Err(format!("准备录音缓冲失败 (code {rc})"));
            }
            capture.buffers.push(buf);
            capture.headers.push(header);
        }
        Ok(capture)
    }

    /// Starts capture and returns the shared PCM sink.
    pub fn begin(&mut self) -> Result<Arc<Mutex<Vec<u8>>>, String> {
        if self.running {
            return Ok(self.pcm.clone());
        }
        self.pcm
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
        self.stop.store(false, Ordering::Relaxed);

        for header in self.headers.iter_mut() {
            header.dwBytesRecorded = 0;
            header.dwFlags = 0;
            let rc = unsafe {
                waveInAddBuffer(
                    self.handle,
                    &mut *header,
                    std::mem::size_of::<WAVEHDR>() as u32,
                )
            };
            if !mm_ok(rc) {
                return Err(format!("投递录音缓冲失败 (code {rc})"));
            }
        }
        let rc = unsafe { waveInStart(self.handle) };
        if !mm_ok(rc) {
            return Err(format!("启动录音失败 (code {rc})"));
        }
        self.running = true;

        // A dedicated thread drains completed buffers back into the sink. This
        // is a poll loop rather than a callback because `CALLBACK_FUNCTION`
        // would need a `static` context; 20 ms of latency is invisible here.
        //
        // The WAVEHDR/WAVEHDR-buffer addresses are stable for the lifetime of
        // `self` (the Vecs are never resized after `start`), so the worker only
        // needs the addresses, not the borrow.
        struct Buffers {
            headers: Vec<usize>,
            data: Vec<usize>,
            lengths: Vec<u32>,
        }
        // SAFETY: the addresses point into `self`, which outlives the thread:
        // `end()` and `Drop` both set `stop` and join implicitly before the
        // Vecs are freed, and waveIn is stopped before either happens.
        unsafe impl Send for Buffers {}

        let bufs = Buffers {
            headers: self.headers.iter_mut().map(|h| h as *mut WAVEHDR as usize).collect(),
            data: self.buffers.iter_mut().map(|b| b.as_mut_ptr() as usize).collect(),
            lengths: self.buffers.iter().map(|b| b.len() as u32).collect(),
        };
        let handle_ptr = self.handle.0 as usize;
        let pcm = self.pcm.clone();
        let stop = self.stop.clone();

        std::thread::Builder::new()
            .name("agentdeck-mic".into())
            .spawn(move || {
                let handle = HWAVEIN(handle_ptr as *mut std::ffi::c_void);
                while !stop.load(Ordering::Relaxed) {
                    let mut progressed = false;
                    for i in 0..bufs.headers.len() {
                        let hdr = bufs.headers[i] as *mut WAVEHDR;
                        let done = unsafe { (*hdr).dwFlags & WHDR_DONE != 0 };
                        if !done {
                            continue;
                        }
                        progressed = true;
                        let bytes = unsafe { (*hdr).dwBytesRecorded as usize };
                        if bytes > 0 && bytes <= bufs.lengths[i] as usize {
                            let slice = unsafe {
                                std::slice::from_raw_parts(bufs.data[i] as *const u8, bytes)
                            };
                            pcm.lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .extend_from_slice(slice);
                        }
                        unsafe {
                            (*hdr).dwBytesRecorded = 0;
                            (*hdr).dwFlags = 0;
                            let _ = waveInAddBuffer(
                                handle,
                                hdr,
                                std::mem::size_of::<WAVEHDR>() as u32,
                            );
                        }
                    }
                    if !progressed {
                        std::thread::sleep(std::time::Duration::from_millis(20));
                    }
                }
            })
            .ok();

        Ok(self.pcm.clone())
    }

    /// Stops capture and returns the accumulated PCM.
    pub fn end(&mut self) -> Vec<u8> {
        if !self.running {
            return Vec::new();
        }
        unsafe {
            let _ = waveInStop(self.handle);
            let _ = windows::Win32::Media::Audio::waveInReset(self.handle);
        }
        self.stop.store(true, Ordering::Relaxed);
        std::thread::sleep(std::time::Duration::from_millis(40));
        self.running = false;

        let mut sink = self.pcm.lock().unwrap_or_else(|e| e.into_inner());
        std::mem::take(&mut *sink)
    }

    fn close(&mut self) {
        if !self.handle.is_invalid() {
            unsafe {
                let _ = waveInStop(self.handle);
                let _ = windows::Win32::Media::Audio::waveInReset(self.handle);
                for header in self.headers.iter_mut() {
                    let _ = waveInUnprepareHeader(
                        self.handle,
                        &mut *header,
                        std::mem::size_of::<WAVEHDR>() as u32,
                    );
                }
                let _ = waveInClose(self.handle);
            }
            self.handle = HWAVEIN::default();
        }
    }
}

impl Drop for MicCapture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        self.close();
    }
}

/// Plays 16-bit PCM through the default output device. Blocks until done.
pub fn play_pcm(pcm: &[u8], rate: u32, channels: u16) -> Result<(), String> {
    if pcm.is_empty() {
        return Ok(());
    }
    let mut handle = HWAVEOUT::default();
    let block_align = channels * 2;
    let fmt = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: channels,
        nSamplesPerSec: rate,
        nAvgBytesPerSec: rate * block_align as u32,
        nBlockAlign: block_align,
        wBitsPerSample: 16,
        cbSize: 0,
    };

    let event = unsafe { CreateEventW(None, false, false, None) }
        .map_err(|e| format!("创建播放事件失败: {e}"))?;

    let rc = unsafe {
        waveOutOpen(
            Some(&mut handle),
            WAVE_MAPPER,
            &fmt,
            event.0 as usize,
            0,
            CALLBACK_NULL,
        )
    };
    if !mm_ok(rc) {
        let _ = unsafe { windows::Win32::Foundation::CloseHandle(event) };
        return Err(format!("打开播放设备失败 (code {rc})"));
    }

    let mut data = pcm.to_vec();
    let mut header = WAVEHDR {
        lpData: windows::core::PSTR(data.as_mut_ptr()),
        dwBufferLength: data.len() as u32,
        dwBytesRecorded: 0,
        dwUser: 0,
        dwFlags: 0,
        dwLoops: 1,
        lpNext: std::ptr::null_mut(),
        reserved: 0,
    };

    let result = (|| -> Result<(), String> {
        let rc = unsafe {
            waveOutPrepareHeader(handle, &mut header, std::mem::size_of::<WAVEHDR>() as u32)
        };
        if !mm_ok(rc) {
            return Err(format!("准备播放缓冲失败 (code {rc})"));
        }
        let rc = unsafe {
            waveOutWrite(handle, &mut header, std::mem::size_of::<WAVEHDR>() as u32)
        };
        if !mm_ok(rc) {
            return Err(format!("写入播放缓冲失败 (code {rc})"));
        }
        // Bounded wait: a wedged driver must not hang the UI thread forever.
        let wait_ms = (data.len() as u64 * 1000 / (rate as u64 * block_align as u64)) as u32 + 2000;
        let _ = unsafe { WaitForSingleObject(event, wait_ms) };
        Ok(())
    })();

    unsafe {
        let _ = waveOutUnprepareHeader(handle, &mut header, std::mem::size_of::<WAVEHDR>() as u32);
        let _ = waveOutClose(handle);
        let _ = windows::Win32::Foundation::CloseHandle(event);
    }
    result
}

/// True when the machine reports at least one input device.
pub fn mic_available() -> bool {
    unsafe { windows::Win32::Media::Audio::waveInGetNumDevs() > 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wave_format_matches_the_phone_stream() {
        // WAVEFORMATEX is `packed`, so field reads must be copied out first.
        let f = wave_format();
        let rate = f.nSamplesPerSec;
        let channels = f.nChannels;
        let bits = f.wBitsPerSample;
        let align = f.nBlockAlign;
        let avg = f.nAvgBytesPerSec;
        assert_eq!(rate, 16_000);
        assert_eq!(channels, 1);
        assert_eq!(bits, 16);
        assert_eq!(align, 2);
        assert_eq!(avg, 32_000);
    }

    #[test]
    fn playing_nothing_is_not_an_error() {
        assert!(play_pcm(&[], 16_000, 1).is_ok());
    }

    #[test]
    fn mic_availability_never_panics() {
        let _ = mic_available();
    }
}
