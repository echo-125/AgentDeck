//! Local microphone capture (`waveIn`) and WAV playback (`waveOut`).
//!
//! `waveIn` is used instead of WASAPI on purpose: it is a handful of calls, has
//! no COM apartment requirements, and 16 kHz mono is exactly what the phone
//! sends, so the local test path exercises the same code as the real one.
//!
//! Ownership rule for capture: once `start()` returns, the worker thread is the
//! only owner of the `HWAVEIN`, every `WAVEHDR` and every PCM buffer. The
//! headers and buffers live in heap boxes for their whole lifetime, so their
//! addresses never change after `waveInPrepareHeader`. `end()` / `Drop` stop
//! the device and join that thread before any of the allocations are released.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Sender, SyncSender};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use windows::core::PSTR;
use windows::Win32::Foundation::{
    CloseHandle, GetLastError, HANDLE, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows::Win32::Media::Audio::{
    waveInAddBuffer, waveInClose, waveInOpen, waveInPrepareHeader, waveInReset, waveInStart,
    waveInStop, waveInUnprepareHeader, waveOutClose, waveOutOpen, waveOutPrepareHeader,
    waveOutReset, waveOutUnprepareHeader, waveOutWrite, CALLBACK_EVENT, CALLBACK_NULL, HWAVEIN,
    HWAVEOUT, WAVEFORMATEX, WAVEHDR, WAVERR_STILLPLAYING, WAVE_FORMAT_PCM, WAVE_MAPPER, WHDR_DONE,
    WHDR_PREPARED,
};
use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

pub const SAMPLE_RATE: u32 = 16_000;
pub const CHANNELS: u16 = 1;
pub const BITS: u16 = 16;
const BLOCK_MS: u32 = 100;
const NUM_BUFFERS: usize = 4;
const POLL_MS: u64 = 10;
const WAVEHDR_SIZE: u32 = std::mem::size_of::<WAVEHDR>() as u32;

fn mm_ok(code: u32) -> bool {
    code == 0
}

/// Clears only the completion flag; `WHDR_PREPARED` must survive every reuse
/// and reset, otherwise WinMM refuses/dawdles when unpreparing or closing.
fn clear_done_flag(flags: u32) -> u32 {
    flags & !WHDR_DONE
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

fn lock_pcm(pcm: &Mutex<Vec<u8>>) -> std::sync::MutexGuard<'_, Vec<u8>> {
    pcm.lock().unwrap_or_else(|e| e.into_inner())
}

// ------------------------------------------------------------------ capture

/// Device state owned exclusively by the capture worker thread.
struct CaptureDevice {
    handle: HWAVEIN,
    /// Boxed headers: their heap addresses stay put after `waveInPrepareHeader`.
    #[allow(clippy::vec_box)]
    headers: Vec<Box<WAVEHDR>>,
    /// Boxed PCM buffers whose addresses are stored in `headers[i].lpData`.
    buffers: Vec<Box<[u8]>>,
    prepared: Vec<bool>,
    closed: bool,
}

impl CaptureDevice {
    fn open() -> Result<CaptureDevice, String> {
        let mut handle = HWAVEIN::default();
        let fmt = wave_format();
        let rc = unsafe { waveInOpen(Some(&mut handle), WAVE_MAPPER, &fmt, 0, 0, CALLBACK_NULL) };
        if !mm_ok(rc) {
            return Err(format!("打开麦克风失败 (code {rc})"));
        }

        let block_bytes =
            ((SAMPLE_RATE as usize * BLOCK_MS as usize / 1000) * CHANNELS as usize * 2).max(2);
        let mut buffers: Vec<Box<[u8]>> = (0..NUM_BUFFERS)
            .map(|_| vec![0u8; block_bytes].into_boxed_slice())
            .collect();
        let headers: Vec<Box<WAVEHDR>> = buffers
            .iter_mut()
            .map(|buf| {
                Box::new(WAVEHDR {
                    lpData: PSTR(buf.as_mut_ptr()),
                    dwBufferLength: buf.len() as u32,
                    dwBytesRecorded: 0,
                    dwUser: 0,
                    dwFlags: 0,
                    dwLoops: 1,
                    lpNext: std::ptr::null_mut(),
                    reserved: 0,
                })
            })
            .collect();

        // If preparing one of the headers fails, dropping `device` runs the
        // cleanup path (stop/reset, unprepare the ones already prepared, close).
        let mut device = CaptureDevice {
            handle,
            headers,
            buffers,
            prepared: vec![false; NUM_BUFFERS],
            closed: false,
        };
        for i in 0..device.headers.len() {
            let dev_handle = device.handle;
            let hdr_ptr: *mut WAVEHDR = &mut *device.headers[i];
            let rc = unsafe { waveInPrepareHeader(dev_handle, hdr_ptr, WAVEHDR_SIZE) };
            if !mm_ok(rc) {
                return Err(format!("准备录音缓冲失败 (code {rc})"));
            }
            device.prepared[i] = true;
        }
        Ok(device)
    }

    /// Queues every prepared buffer and starts recording.
    fn begin_capture(&mut self, pcm: &Mutex<Vec<u8>>) -> Result<(), String> {
        if self.closed {
            return Err("录音设备已关闭".into());
        }
        lock_pcm(pcm).clear();
        for i in 0..self.headers.len() {
            if !self.prepared[i] {
                return Err(format!("录音缓冲 {i} 尚未准备"));
            }
            let dev_handle = self.handle;
            let hdr_ptr: *mut WAVEHDR = &mut *self.headers[i];
            unsafe {
                (*hdr_ptr).dwBytesRecorded = 0;
                (*hdr_ptr).dwFlags = clear_done_flag((*hdr_ptr).dwFlags);
                if (*hdr_ptr).dwFlags & WHDR_PREPARED == 0 {
                    return Err(format!("录音缓冲 {i} 丢失 WHDR_PREPARED 标记"));
                }
                let rc = waveInAddBuffer(dev_handle, hdr_ptr, WAVEHDR_SIZE);
                if !mm_ok(rc) {
                    return Err(format!("投递录音缓冲失败 (code {rc})"));
                }
            }
        }
        let rc = unsafe { waveInStart(self.handle) };
        if !mm_ok(rc) {
            return Err(format!("启动录音失败 (code {rc})"));
        }
        Ok(())
    }

    /// Collects completed buffers and requeues them. Returns whether at least
    /// one buffer had completed this round, or an error if requeueing failed.
    fn pump(&mut self, pcm: &Mutex<Vec<u8>>) -> Result<bool, String> {
        let mut progressed = false;
        for i in 0..self.headers.len() {
            let dev_handle = self.handle;
            let hdr_ptr: *mut WAVEHDR = &mut *self.headers[i];
            let flags = unsafe { std::ptr::read_volatile(std::ptr::addr_of!((*hdr_ptr).dwFlags)) };
            if flags & WHDR_DONE == 0 {
                continue;
            }
            let recorded = unsafe {
                std::ptr::read_volatile(std::ptr::addr_of!((*hdr_ptr).dwBytesRecorded)) as usize
            };
            let bytes = recorded.min(self.buffers[i].len());
            if bytes > 0 {
                progressed = true;
                let chunk = &self.buffers[i][..bytes];
                lock_pcm(pcm).extend_from_slice(chunk);
            }
            unsafe {
                std::ptr::write_volatile(std::ptr::addr_of_mut!((*hdr_ptr).dwBytesRecorded), 0);
                // Keep WHDR_PREPARED; only the DONE bit is cleared before reuse.
                std::ptr::write_volatile(
                    std::ptr::addr_of_mut!((*hdr_ptr).dwFlags),
                    clear_done_flag(flags),
                );
                let rc = waveInAddBuffer(dev_handle, hdr_ptr, WAVEHDR_SIZE);
                if !mm_ok(rc) {
                    return Err(format!("回收录音缓冲后重新投递失败 (code {rc})"));
                }
            }
        }
        Ok(progressed)
    }

    fn unprepare_all(&mut self) -> Option<String> {
        let mut first_error = None;
        for i in 0..self.headers.len() {
            if !self.prepared[i] {
                continue;
            }
            let dev_handle = self.handle;
            let hdr_ptr: *mut WAVEHDR = &mut *self.headers[i];
            let mut rc = unsafe { waveInUnprepareHeader(dev_handle, hdr_ptr, WAVEHDR_SIZE) };
            // A buffer can still be queued if reset failed or a previous
            // unprepare raced with the driver. Reset and retry a few times.
            let mut tries = 0;
            while rc == WAVERR_STILLPLAYING && tries < 3 {
                unsafe {
                    let _ = waveInReset(dev_handle);
                }
                rc = unsafe { waveInUnprepareHeader(dev_handle, hdr_ptr, WAVEHDR_SIZE) };
                tries += 1;
            }
            if mm_ok(rc) {
                self.prepared[i] = false;
            } else if first_error.is_none() {
                first_error = Some(format!("释放录音缓冲 {i} 失败 (code {rc})"));
            }
        }
        first_error
    }

    fn close_handle(&mut self) -> Option<String> {
        if self.closed {
            return None;
        }
        self.closed = true;
        let mut rc = unsafe { waveInClose(self.handle) };
        let mut tries = 0;
        while rc == WAVERR_STILLPLAYING && tries < 3 {
            unsafe {
                let _ = waveInReset(self.handle);
            }
            let _ = self.unprepare_all();
            rc = unsafe { waveInClose(self.handle) };
            tries += 1;
        }
        self.handle = HWAVEIN::default();
        if mm_ok(rc) {
            None
        } else {
            Some(format!("关闭录音设备失败 (code {rc})"))
        }
    }

    /// Stops and resets the device, drains every buffer that reset returned
    /// (including the last partial block), then unprepares and closes.
    fn finish(&mut self, pcm: &Mutex<Vec<u8>>) {
        unsafe {
            let stop_rc = waveInStop(self.handle);
            if !mm_ok(stop_rc) {
                eprintln!("[mic] waveInStop failed (code {stop_rc})");
            }
        }
        let reset_rc = unsafe { waveInReset(self.handle) };
        if !mm_ok(reset_rc) {
            eprintln!("[mic] waveInReset failed (code {reset_rc})");
        }
        // waveInReset marks all pending buffers as done and returns them. Drain
        // once more without requeueing so no recorded tail is lost.
        for i in 0..self.headers.len() {
            let hdr_ptr: *mut WAVEHDR = &mut *self.headers[i];
            unsafe {
                let flags = std::ptr::read_volatile(std::ptr::addr_of!((*hdr_ptr).dwFlags));
                if flags & WHDR_DONE == 0 {
                    continue;
                }
                let recorded =
                    std::ptr::read_volatile(std::ptr::addr_of!((*hdr_ptr).dwBytesRecorded))
                        as usize;
                let bytes = recorded.min(self.buffers[i].len());
                if bytes > 0 {
                    let chunk = &self.buffers[i][..bytes];
                    lock_pcm(pcm).extend_from_slice(chunk);
                }
                std::ptr::write_volatile(std::ptr::addr_of_mut!((*hdr_ptr).dwBytesRecorded), 0);
                std::ptr::write_volatile(
                    std::ptr::addr_of_mut!((*hdr_ptr).dwFlags),
                    clear_done_flag(flags),
                );
            }
        }
        if let Some(e) = self.unprepare_all() {
            eprintln!("[mic] {e}");
        }
        if let Some(e) = self.close_handle() {
            eprintln!("[mic] {e}");
        }
    }
}

impl Drop for CaptureDevice {
    fn drop(&mut self) {
        if self.closed {
            return;
        }
        unsafe {
            let _ = waveInStop(self.handle);
            let _ = waveInReset(self.handle);
        }
        if let Some(e) = self.unprepare_all() {
            eprintln!("[mic] {e}");
        }
        if let Some(e) = self.close_handle() {
            eprintln!("[mic] {e}");
        }
    }
}

enum CaptureCmd {
    Begin(Sender<Result<(), String>>),
}

/// Runs on the capture thread and owns the device for its whole lifetime.
fn worker_main(
    pcm: Arc<Mutex<Vec<u8>>>,
    stop: Arc<AtomicBool>,
    rx: mpsc::Receiver<CaptureCmd>,
    init_tx: SyncSender<Result<(), String>>,
) {
    let mut device = match CaptureDevice::open() {
        Ok(device) => {
            let _ = init_tx.send(Ok(()));
            device
        }
        Err(e) => {
            let _ = init_tx.send(Err(e));
            return;
        }
    };

    // Stay idle (device open, nothing queued) until `begin()` asks to record.
    // If `begin()` is never called, dropping the sender makes `recv` fail and
    // the device is cleaned up by the guard below.
    let Ok(CaptureCmd::Begin(ack)) = rx.recv() else {
        return;
    };
    if let Err(e) = device.begin_capture(&pcm) {
        let _ = ack.send(Err(e));
        return;
    }
    let _ = ack.send(Ok(()));

    loop {
        if stop.load(Ordering::Acquire) {
            break;
        }
        match device.pump(&pcm) {
            Ok(true) => {}
            Ok(false) => std::thread::sleep(Duration::from_millis(POLL_MS)),
            Err(e) => {
                // Device error: stop capturing but keep every sample already
                // delivered to the sink; `finish` below still resets/unprepares.
                eprintln!("[mic] {e}");
                break;
            }
        }
    }
    device.finish(&pcm);
    // `device` drops here; it is already closed, so Drop is a no-op.
}

/// One capture session. Dropping it stops the worker and closes the device.
pub struct MicCapture {
    pcm: Arc<Mutex<Vec<u8>>>,
    stop: Arc<AtomicBool>,
    tx: Option<Sender<CaptureCmd>>,
    worker: Option<JoinHandle<()>>,
    running: bool,
}

impl MicCapture {
    pub fn start() -> Result<MicCapture, String> {
        let (init_tx, init_rx) = mpsc::sync_channel::<Result<(), String>>(1);
        let (tx, rx) = mpsc::channel::<CaptureCmd>();
        let pcm = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let worker_pcm = pcm.clone();
        let worker_stop = stop.clone();
        let worker = std::thread::Builder::new()
            .name("agentdeck-mic".into())
            .spawn(move || worker_main(worker_pcm, worker_stop, rx, init_tx))
            .map_err(|e| format!("启动录音线程失败: {e}"))?;

        match init_rx.recv() {
            Ok(Ok(())) => Ok(MicCapture {
                pcm,
                stop,
                tx: Some(tx),
                worker: Some(worker),
                running: false,
            }),
            Ok(Err(e)) => {
                drop(tx);
                let _ = worker.join();
                Err(e)
            }
            Err(_) => {
                drop(tx);
                let _ = worker.join();
                Err("录音线程初始化失败".into())
            }
        }
    }

    /// Starts capture and returns the shared PCM sink.
    pub fn begin(&mut self) -> Result<Arc<Mutex<Vec<u8>>>, String> {
        if self.running {
            return Ok(self.pcm.clone());
        }
        let Some(tx) = self.tx.as_ref() else {
            return Err("录音会话已结束".into());
        };
        self.stop.store(false, Ordering::Release);
        let (ack_tx, ack_rx) = mpsc::channel::<Result<(), String>>();
        tx.send(CaptureCmd::Begin(ack_tx))
            .map_err(|_| "录音线程已退出".to_string())?;
        match ack_rx.recv() {
            Ok(Ok(())) => {
                self.running = true;
                Ok(self.pcm.clone())
            }
            Ok(Err(e)) => {
                self.join_worker();
                self.tx = None;
                Err(e)
            }
            Err(_) => {
                self.join_worker();
                self.tx = None;
                Err("录音线程未能启动".into())
            }
        }
    }

    fn join_worker(&mut self) {
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }

    /// Stops capture, waits for the worker to finish/cleanup/exit, and returns
    /// the accumulated PCM.
    pub fn end(&mut self) -> Vec<u8> {
        self.stop.store(true, Ordering::Release);
        // Dropping the sender wakes an idle worker blocked in `recv`.
        self.tx.take();
        self.join_worker();
        let was_running = self.running;
        self.running = false;
        if !was_running {
            return Vec::new();
        }
        let mut sink = lock_pcm(&self.pcm);
        std::mem::take(&mut *sink)
    }
}

impl Drop for MicCapture {
    fn drop(&mut self) {
        // Same order as `end`: signal, wake, join. The worker's `finish` / Drop
        // resets, unprepares and closes the device before the thread exits.
        self.stop.store(true, Ordering::Release);
        self.tx.take();
        self.join_worker();
    }
}

// ----------------------------------------------------------------- playback

/// Validates a 16-bit PCM playback format and returns its block alignment.
fn validate_play_format(pcm_len: usize, rate: u32, channels: u16) -> Result<u16, String> {
    if rate == 0 {
        return Err("播放格式无效：采样率为 0".into());
    }
    if channels == 0 {
        return Err("播放格式无效：声道数为 0".into());
    }
    let block_align = channels
        .checked_mul(2)
        .ok_or_else(|| "播放格式无效：声道数溢出".to_string())?;
    rate.checked_mul(block_align as u32)
        .ok_or_else(|| "播放格式无效：字节率溢出".to_string())?;
    if pcm_len > u32::MAX as usize {
        return Err("播放 PCM 数据过大".into());
    }
    if pcm_len == 0 || pcm_len % block_align as usize != 0 {
        return Err(format!(
            "播放格式无效：PCM 长度 {pcm_len} 不是 {block_align} 字节帧的整数倍"
        ));
    }
    Ok(block_align)
}

/// Owns the opened output device, event and header so every exit path resets
/// the queue, unprepares, closes the device and closes the event.
struct Playback {
    handle: HWAVEOUT,
    header: Box<WAVEHDR>,
    event: HANDLE,
    prepared: bool,
    written: bool,
    closed: bool,
}

impl Playback {
    fn cleanup(&mut self) -> Option<String> {
        if self.closed {
            return None;
        }
        self.closed = true;
        let mut errs: Vec<String> = Vec::new();
        unsafe {
            if self.written {
                let rc = waveOutReset(self.handle);
                if !mm_ok(rc) && rc != WAVERR_STILLPLAYING {
                    errs.push(format!("取消播放失败 (code {rc})"));
                }
            }
            if self.prepared {
                let mut rc = waveOutUnprepareHeader(self.handle, &mut *self.header, WAVEHDR_SIZE);
                let mut tries = 0;
                while rc == WAVERR_STILLPLAYING && tries < 3 {
                    // Still queued: reset the device (cancel) and retry.
                    let _ = waveOutReset(self.handle);
                    rc = waveOutUnprepareHeader(self.handle, &mut *self.header, WAVEHDR_SIZE);
                    tries += 1;
                }
                if rc == WAVERR_STILLPLAYING {
                    errs.push(format!("释放播放缓冲失败：设备仍在播放 (code {rc})"));
                } else if !mm_ok(rc) {
                    errs.push(format!("释放播放缓冲失败 (code {rc})"));
                } else {
                    self.prepared = false;
                }
            }
            let mut rc = waveOutClose(self.handle);
            let mut tries = 0;
            while rc == WAVERR_STILLPLAYING && tries < 3 {
                let _ = waveOutReset(self.handle);
                rc = waveOutClose(self.handle);
                tries += 1;
            }
            if !mm_ok(rc) {
                errs.push(format!("关闭播放设备失败 (code {rc})"));
            }
            let _ = CloseHandle(self.event);
        }
        if errs.is_empty() {
            None
        } else {
            Some(errs.join("；"))
        }
    }
}

impl Drop for Playback {
    fn drop(&mut self) {
        let _ = self.cleanup();
    }
}

/// Plays 16-bit PCM through the default output device with a WinMM event
/// callback. Blocks until the buffer completes, is cancelled or times out.
pub fn play_pcm(pcm: &[u8], rate: u32, channels: u16) -> Result<(), String> {
    if pcm.is_empty() {
        return Ok(());
    }
    let block_align = validate_play_format(pcm.len(), rate, channels)?;
    let avg_bytes = rate * block_align as u32;
    let fmt = WAVEFORMATEX {
        wFormatTag: WAVE_FORMAT_PCM as u16,
        nChannels: channels,
        nSamplesPerSec: rate,
        nAvgBytesPerSec: avg_bytes,
        nBlockAlign: block_align,
        wBitsPerSample: 16,
        cbSize: 0,
    };

    let event = unsafe { CreateEventW(None, false, false, None) }
        .map_err(|e| format!("创建播放事件失败: {e}"))?;

    let mut handle = HWAVEOUT::default();
    let rc = unsafe {
        waveOutOpen(
            Some(&mut handle),
            WAVE_MAPPER,
            &fmt,
            event.0 as usize,
            0,
            CALLBACK_EVENT,
        )
    };
    if !mm_ok(rc) {
        unsafe {
            let _ = CloseHandle(event);
        }
        return Err(format!("打开播放设备失败 (code {rc})"));
    }

    // `data` is declared before `playback`, so it outlives the guard; `header`
    // is boxed before `waveOutPrepareHeader`, so the driver sees a fixed address.
    let data = pcm.to_vec();
    let header = Box::new(WAVEHDR {
        lpData: PSTR(data.as_ptr() as *mut u8),
        dwBufferLength: data.len() as u32,
        dwBytesRecorded: 0,
        dwUser: 0,
        dwFlags: 0,
        dwLoops: 1,
        lpNext: std::ptr::null_mut(),
        reserved: 0,
    });
    let mut playback = Playback {
        handle,
        header,
        event,
        prepared: false,
        written: false,
        closed: false,
    };

    let result: Result<(), String> = (|| {
        let rc =
            unsafe { waveOutPrepareHeader(playback.handle, &mut *playback.header, WAVEHDR_SIZE) };
        if !mm_ok(rc) {
            return Err(format!("准备播放缓冲失败 (code {rc})"));
        }
        playback.prepared = true;
        let rc = unsafe { waveOutWrite(playback.handle, &mut *playback.header, WAVEHDR_SIZE) };
        if !mm_ok(rc) {
            return Err(format!("写入播放缓冲失败 (code {rc})"));
        }
        playback.written = true;

        // Bounded wait: a wedged driver must not hang the caller forever.
        let duration_ms =
            (data.len() as u64).saturating_mul(1000) / (rate as u64 * block_align as u64);
        let timeout_ms = duration_ms.saturating_add(2000).min(u32::MAX as u64) as u32;
        let timeout = Duration::from_millis(timeout_ms as u64);
        let started = Instant::now();
        loop {
            let hdr_ptr: *const WAVEHDR = &*playback.header;
            let flags = unsafe { std::ptr::read_volatile(std::ptr::addr_of!((*hdr_ptr).dwFlags)) };
            if flags & WHDR_DONE != 0 {
                return Ok(());
            }
            let elapsed = started.elapsed();
            if elapsed >= timeout {
                return Err(format!("播放超时（超过 {timeout_ms} ms），已取消"));
            }
            let remaining_ms = timeout.saturating_sub(elapsed).as_millis();
            let remaining = remaining_ms.min(u32::MAX as u128) as u32;
            let wait = unsafe { WaitForSingleObject(playback.event, remaining.max(1)) };
            if wait == WAIT_OBJECT_0 {
                // Auto-reset event fired; loop and check WHDR_DONE.
                continue;
            }
            if wait == WAIT_TIMEOUT {
                return Err(format!("播放超时（超过 {timeout_ms} ms），已取消"));
            }
            if wait == WAIT_FAILED {
                let code = unsafe { GetLastError().0 };
                return Err(format!("等待播放完成失败 (GetLastError={code})"));
            }
            return Err(format!("等待播放完成失败 (wait code {})", wait.0));
        }
    })();

    let cleanup = playback.cleanup();
    match (result, cleanup) {
        (Ok(()), None) => Ok(()),
        (Ok(()), Some(e)) => Err(format!("播放完成但清理播放设备失败：{e}")),
        (Err(e), None) => Err(e),
        (Err(e), Some(c)) => Err(format!("{e}；清理播放设备失败：{c}")),
    }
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

    #[test]
    fn clearing_done_preserves_the_prepared_flag() {
        let flags = WHDR_PREPARED | WHDR_DONE;
        let cleared = clear_done_flag(flags);
        assert_eq!(cleared & WHDR_DONE, 0, "WHDR_DONE must be cleared");
        assert_eq!(
            cleared & WHDR_PREPARED,
            WHDR_PREPARED,
            "WHDR_PREPARED must survive"
        );
        // Clearing an already-reused buffer keeps PREPARED set as well.
        assert_eq!(clear_done_flag(cleared), WHDR_PREPARED);
    }

    #[test]
    fn playback_format_validation_rejects_bad_inputs_before_touching_the_device() {
        assert!(validate_play_format(2, 0, 1).is_err(), "zero rate");
        assert!(validate_play_format(2, 16_000, 0).is_err(), "zero channels");
        assert!(
            validate_play_format(3, 16_000, 1).is_err(),
            "odd mono byte count"
        );
        assert!(
            validate_play_format(6, 16_000, 2).is_err(),
            "unaligned stereo frame"
        );
        assert_eq!(validate_play_format(4, 16_000, 2).unwrap(), 4);
        assert!(
            validate_play_format(16, u32::MAX, 1).is_err(),
            "byte-rate overflow"
        );
        assert!(play_pcm(&[1, 2, 3], 16_000, 1).is_err());
        assert!(play_pcm(&[1, 2], 0, 1).is_err());
    }
}
