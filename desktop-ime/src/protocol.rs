//! Wire protocol for `voice-device-v2`: a 5-byte header followed by a payload.
//!
//! The byte layout is frozen by `proto/voice-device-v2.md` and is byte-identical
//! to the v1 PoC, so a device that never sends `HELLO` keeps working.

use std::io::{self, Read};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

pub const FRAME_AUDIO_START: u8 = 0x01;
pub const FRAME_AUDIO_PCM: u8 = 0x02;
pub const FRAME_AUDIO_STOP: u8 = 0x03;
pub const FRAME_RESULT: u8 = 0x04;
pub const FRAME_PING: u8 = 0x05;
pub const FRAME_PONG: u8 = 0x06;
pub const FRAME_HELLO: u8 = 0x07;
pub const FRAME_HELLO_ACK: u8 = 0x08;
pub const FRAME_KEY_ACTION: u8 = 0x09;

/// Upper bound for one frame; a 60 s 16 kHz mono chunk is ~1.9 MB.
pub const MAX_PAYLOAD: usize = 4 << 20;
/// Upper bound for a `KEY_ACTION` JSON payload.
pub const MAX_KEY_ACTION_BYTES: usize = 256;
/// Maximum number of synthetic key presses accepted in a single `KEY_ACTION`.
pub const MAX_KEY_ACTION_REPEAT: u32 = 10;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: u8,
    pub payload: Vec<u8>,
}

#[derive(Debug)]
pub enum FrameError {
    Io(io::Error),
    PayloadTooLarge(u32),
    /// The wall-clock budget for receiving this frame ran out.
    Timeout,
    /// The owning connection was kicked or the server is stopping.
    Cancelled,
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FrameError::Io(e) => write!(f, "socket read failed: {e}"),
            FrameError::PayloadTooLarge(n) => {
                write!(f, "frame payload {n} exceeds {MAX_PAYLOAD} bytes")
            }
            FrameError::Timeout => f.write_str("frame receive deadline exceeded"),
            FrameError::Cancelled => f.write_str("connection cancelled while reading"),
        }
    }
}

impl std::error::Error for FrameError {}

impl From<io::Error> for FrameError {
    fn from(e: io::Error) -> Self {
        FrameError::Io(e)
    }
}

pub fn encode(kind: u8, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(kind);
    out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    out.extend_from_slice(payload);
    out
}

/// Reads one frame. Returns `Ok(None)` on a clean EOF before any header byte.
pub fn read_frame<R: Read>(r: &mut R) -> Result<Option<Frame>, FrameError> {
    let mut header = [0u8; 5];
    if !read_exact_or_eof(r, &mut header)? {
        return Ok(None);
    }
    let len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]);
    if len as usize > MAX_PAYLOAD {
        return Err(FrameError::PayloadTooLarge(len));
    }
    let mut payload = vec![0u8; len as usize];
    if !payload.is_empty() {
        r.read_exact(&mut payload)?;
    }
    Ok(Some(Frame {
        kind: header[0],
        payload,
    }))
}

/// Distinguishes "peer closed cleanly" from "peer closed mid-header".
fn read_exact_or_eof<R: Read>(r: &mut R, buf: &mut [u8]) -> io::Result<bool> {
    let mut filled = 0;
    while filled < buf.len() {
        match r.read(&mut buf[filled..]) {
            Ok(0) => {
                if filled == 0 {
                    return Ok(false);
                }
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "connection closed mid-header",
                ));
            }
            Ok(n) => filled += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(e),
        }
    }
    Ok(true)
}

/// A reader whose blocking `read` can be bounded by a wall-clock deadline.
///
/// The socket timeout is re-armed before *every* read using the time that is
/// actually left, so a peer that dribbles one byte at a time can never extend
/// a frame's total deadline.
pub trait TimedRead: Read {
    /// Sets the read timeout so the next blocking read cannot outlive `deadline`.
    fn set_read_deadline(&mut self, deadline: Instant) -> io::Result<()>;
}

/// Blocking socket reads are sliced to at most this long so a cancelled
/// connection is noticed promptly even on Windows, where `shutdown` does not
/// reliably wake a thread already blocked in `recv`. Expiry of a slice is not
/// an error: the caller re-checks wall-clock/cancellation and reads again.
const READ_POLL_SLICE: Duration = Duration::from_millis(50);

fn timeout_for(deadline: Instant) -> io::Result<Duration> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        return Err(io::Error::new(
            io::ErrorKind::TimedOut,
            "frame receive deadline elapsed",
        ));
    }
    // A zero timeout means "block forever" for `TcpStream`, so never round down
    // to zero. Anything under a millisecond is still checked wall-clock below.
    Ok(remaining.min(READ_POLL_SLICE).max(Duration::from_millis(1)))
}

impl TimedRead for TcpStream {
    fn set_read_deadline(&mut self, deadline: Instant) -> io::Result<()> {
        let timeout = timeout_for(deadline)?;
        TcpStream::set_read_timeout(self, Some(timeout))
    }
}

impl TimedRead for &TcpStream {
    fn set_read_deadline(&mut self, deadline: Instant) -> io::Result<()> {
        let timeout = timeout_for(deadline)?;
        TcpStream::set_read_timeout(self, Some(timeout))
    }
}

fn is_timeout(e: &io::Error) -> bool {
    matches!(
        e.kind(),
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock
    )
}

fn is_cancelled(cancel: Option<&AtomicBool>) -> bool {
    cancel.is_some_and(|flag| flag.load(Ordering::Acquire))
}

fn read_exact_timed<R: TimedRead + ?Sized>(
    r: &mut R,
    buf: &mut [u8],
    deadline: Instant,
    cancel: Option<&AtomicBool>,
) -> Result<(), FrameError> {
    let mut filled = 0usize;
    while filled < buf.len() {
        if is_cancelled(cancel) {
            return Err(FrameError::Cancelled);
        }
        if Instant::now() >= deadline {
            return Err(FrameError::Timeout);
        }
        match r.set_read_deadline(deadline) {
            Ok(()) => {}
            Err(e) if is_timeout(&e) => continue,
            Err(e) => return Err(FrameError::Io(e)),
        }
        match r.read(&mut buf[filled..]) {
            Ok(0) => {
                return Err(FrameError::Io(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "connection closed mid-frame",
                )));
            }
            Ok(n) => {
                filled += n;
                // A read can succeed with a partial chunk at the very edge of
                // the deadline; check wall-clock, not the socket's own timer.
                if filled < buf.len() && Instant::now() >= deadline {
                    return Err(FrameError::Timeout);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            // A poll slice expired. The loop head checks cancellation and the
            // real wall-clock deadline before trying again.
            Err(e) if is_timeout(&e) => continue,
            Err(e) => return Err(FrameError::Io(e)),
        }
    }
    Ok(())
}

/// Reads one frame under a *total* wall-clock budget.
///
/// * Waiting for the first byte of the frame is bounded by
///   `first_byte_deadline`.
/// * Once the first byte has arrived, the complete frame must arrive within
///   `frame_timeout`; `hard_deadline` (when given) caps both phases, which is
///   how the 3 s first-frame budget covers partial HELLOs too.
///
/// Returns `Ok(None)` for a clean EOF before the first byte. A peer that sends
/// slowly one byte at a time is cut off with [`FrameError::Timeout`] once the
/// budget is spent, because the socket timeout is re-armed before every read.
pub fn read_frame_timed<R: TimedRead + ?Sized>(
    r: &mut R,
    first_byte_deadline: Instant,
    frame_timeout: Duration,
    hard_deadline: Option<Instant>,
) -> Result<Option<Frame>, FrameError> {
    read_frame_timed_cancellable(r, first_byte_deadline, frame_timeout, hard_deadline, None)
}

/// Like [`read_frame_timed`], but `cancel` is polled at least every
/// [`READ_POLL_SLICE`] while waiting. This lets a kicked connection or a
/// stopping server abort a blocked read promptly on every platform.
pub fn read_frame_timed_cancellable<R: TimedRead + ?Sized>(
    r: &mut R,
    first_byte_deadline: Instant,
    frame_timeout: Duration,
    hard_deadline: Option<Instant>,
    cancel: Option<&AtomicBool>,
) -> Result<Option<Frame>, FrameError> {
    let mut first_deadline = first_byte_deadline;
    if let Some(hard) = hard_deadline {
        first_deadline = first_deadline.min(hard);
    }

    let mut first = [0u8; 1];
    loop {
        if is_cancelled(cancel) {
            return Err(FrameError::Cancelled);
        }
        if Instant::now() >= first_deadline {
            return Err(FrameError::Timeout);
        }
        match r.set_read_deadline(first_deadline) {
            Ok(()) => {}
            Err(e) if is_timeout(&e) => continue,
            Err(e) => return Err(FrameError::Io(e)),
        }
        match r.read(&mut first) {
            Ok(0) => return Ok(None),
            Ok(_) => break,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) if is_timeout(&e) => continue,
            Err(e) => return Err(FrameError::Io(e)),
        }
    }

    let mut deadline = Instant::now() + frame_timeout;
    if let Some(hard) = hard_deadline {
        deadline = deadline.min(hard);
    }

    let mut header = [0u8; 5];
    header[0] = first[0];
    read_exact_timed(r, &mut header[1..], deadline, cancel)?;
    let len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
    if len > MAX_PAYLOAD {
        return Err(FrameError::PayloadTooLarge(len as u32));
    }

    // Grow with the bytes that actually arrive: a peer that announces a 4 MiB
    // payload and then stalls cannot make us allocate 4 MiB up front.
    let mut payload = Vec::with_capacity(len.min(64 * 1024));
    let mut chunk = [0u8; 16 * 1024];
    let mut remaining = len;
    while remaining > 0 {
        let n = remaining.min(chunk.len());
        read_exact_timed(r, &mut chunk[..n], deadline, cancel)?;
        payload.extend_from_slice(&chunk[..n]);
        remaining -= n;
    }

    Ok(Some(Frame {
        kind: header[0],
        payload,
    }))
}

/// Parsed `AUDIO_START` metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioStart {
    pub rate: u32,
    pub channels: u16,
}

impl Default for AudioStart {
    fn default() -> Self {
        AudioStart {
            rate: 16_000,
            channels: 1,
        }
    }
}

/// Whisper only accepts a narrow band; anything else is clamped rather than
/// rejected so a misconfigured device still produces usable audio.
pub const MIN_RATE: u32 = 8_000;
pub const MAX_RATE: u32 = 48_000;

impl AudioStart {
    pub fn from_json(payload: &[u8]) -> Self {
        #[derive(serde::Deserialize)]
        struct Raw {
            #[serde(default)]
            rate: Option<u32>,
            #[serde(default)]
            ch: Option<u16>,
        }
        if payload.is_empty() {
            return AudioStart::default();
        }
        let raw: Raw = match serde_json::from_slice(payload) {
            Ok(v) => v,
            Err(_) => return AudioStart::default(),
        };
        let rate = match raw.rate {
            Some(r) if (MIN_RATE..=MAX_RATE).contains(&r) => r,
            _ => 16_000,
        };
        let channels = match raw.ch {
            Some(2) => 2,
            _ => 1,
        };
        AudioStart { rate, channels }
    }
}

/// Allowed remote key actions sent by `FRAME_KEY_ACTION` (`0x09`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    Backspace,
    Enter,
    Comma,
    Period,
}

impl KeyAction {
    pub fn label(self) -> &'static str {
        match self {
            KeyAction::Backspace => "退格",
            KeyAction::Enter => "回车",
            KeyAction::Comma => "逗号",
            KeyAction::Period => "句号",
        }
    }

    /// Direct Unicode text emitted via `KEYEVENTF_UNICODE` without touching the
    /// clipboard. Returns `None` for virtual-key actions (`Backspace`/`Enter`).
    pub fn unicode_text(self) -> Option<&'static str> {
        match self {
            KeyAction::Comma => Some("，"),
            KeyAction::Period => Some("。"),
            KeyAction::Backspace | KeyAction::Enter => None,
        }
    }
}

/// Parsed `KEY_ACTION` request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyActionRequest {
    pub key: KeyAction,
    pub repeat: u32,
}

impl KeyActionRequest {
    /// Parses a bounded JSON payload. Returns `None` for empty, oversized,
    /// malformed, or unknown keys so callers can safely ignore them without
    /// dropping the connection.
    pub fn from_json(payload: &[u8]) -> Option<Self> {
        if payload.is_empty() || payload.len() > MAX_KEY_ACTION_BYTES {
            return None;
        }
        #[derive(serde::Deserialize)]
        struct Raw {
            key: String,
            #[serde(default)]
            repeat: Option<u32>,
        }
        let raw: Raw = serde_json::from_slice(payload).ok()?;
        let key = match raw.key.trim().to_ascii_lowercase().as_str() {
            "backspace" => KeyAction::Backspace,
            "enter" => KeyAction::Enter,
            "comma" => KeyAction::Comma,
            "period" => KeyAction::Period,
            _ => return None,
        };
        let repeat = raw.repeat.unwrap_or(1).clamp(1, MAX_KEY_ACTION_REPEAT);
        Some(KeyActionRequest { key, repeat })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Cursor, Write};

    #[test]
    fn header_is_big_endian_and_five_bytes() {
        let f = encode(FRAME_AUDIO_PCM, &[1, 2, 3]);
        assert_eq!(f[0], FRAME_AUDIO_PCM);
        assert_eq!(&f[1..5], &[0, 0, 0, 3]);
        assert_eq!(&f[5..], &[1, 2, 3]);
    }

    #[test]
    fn round_trip_preserves_type_and_payload() {
        let payload = vec![7u8; 1000];
        let bytes = encode(FRAME_HELLO, &payload);
        let mut c = Cursor::new(bytes);
        let got = read_frame(&mut c).unwrap().unwrap();
        assert_eq!(got.kind, FRAME_HELLO);
        assert_eq!(got.payload, payload);
    }

    #[test]
    fn empty_payload_frames_round_trip() {
        let mut c = Cursor::new(encode(FRAME_AUDIO_STOP, &[]));
        let got = read_frame(&mut c).unwrap().unwrap();
        assert_eq!(got.kind, FRAME_AUDIO_STOP);
        assert!(got.payload.is_empty());
    }

    #[test]
    fn clean_eof_before_header_is_not_an_error() {
        let mut c = Cursor::new(Vec::new());
        assert!(read_frame(&mut c).unwrap().is_none());
    }

    #[test]
    fn truncated_header_is_an_error() {
        let mut c = Cursor::new(vec![FRAME_PING, 0, 0]);
        assert!(read_frame(&mut c).is_err());
    }

    #[test]
    fn oversized_length_is_rejected_before_allocating() {
        let mut bytes = vec![FRAME_AUDIO_PCM];
        bytes.extend_from_slice(&(MAX_PAYLOAD as u32 + 1).to_be_bytes());
        let mut c = Cursor::new(bytes);
        assert!(matches!(
            read_frame(&mut c),
            Err(FrameError::PayloadTooLarge(_))
        ));
    }

    #[test]
    fn audio_start_defaults_when_payload_is_empty_or_broken() {
        assert_eq!(AudioStart::from_json(&[]), AudioStart::default());
        assert_eq!(AudioStart::from_json(b"{oops"), AudioStart::default());
        assert_eq!(AudioStart::from_json(b"{}"), AudioStart::default());
    }

    #[test]
    fn audio_start_reads_rate_and_channels() {
        let s = AudioStart::from_json(br#"{"rate":44100,"ch":2}"#);
        assert_eq!(s.rate, 44_100);
        assert_eq!(s.channels, 2);
    }

    #[test]
    fn out_of_range_rate_falls_back_instead_of_failing() {
        assert_eq!(AudioStart::from_json(br#"{"rate":96000}"#).rate, 16_000);
        assert_eq!(AudioStart::from_json(br#"{"rate":1000}"#).rate, 16_000);
        // Three channels is not a thing we support; take the first one.
        assert_eq!(AudioStart::from_json(br#"{"ch":6}"#).channels, 1);
    }

    fn loopback() -> (TcpStream, TcpStream) {
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let writer = TcpStream::connect(("127.0.0.1", port)).unwrap();
        let (reader, _) = listener.accept().unwrap();
        (writer, reader)
    }

    #[test]
    fn timed_read_accepts_a_prompt_frame() {
        let (mut writer, stream) = loopback();
        writer.write_all(&encode(FRAME_PING, b"hi")).unwrap();
        let now = Instant::now();
        let mut reader = &stream;
        let frame = read_frame_timed(
            &mut reader,
            now + Duration::from_secs(1),
            Duration::from_secs(1),
            None,
        )
        .unwrap()
        .unwrap();
        assert_eq!(frame.kind, FRAME_PING);
        assert_eq!(frame.payload, b"hi");
        drop(writer);
    }

    #[test]
    fn timed_read_reports_clean_eof_before_the_first_byte() {
        let (writer, stream) = loopback();
        drop(writer);
        let now = Instant::now();
        let mut reader = &stream;
        let got = read_frame_timed(
            &mut reader,
            now + Duration::from_secs(1),
            Duration::from_secs(1),
            None,
        )
        .unwrap();
        assert!(got.is_none());
    }

    #[test]
    fn timed_read_bounds_waiting_for_the_first_byte() {
        let (_writer, stream) = loopback();
        let started = Instant::now();
        let mut reader = &stream;
        let got = read_frame_timed(
            &mut reader,
            started + Duration::from_millis(120),
            Duration::from_secs(5),
            None,
        );
        assert!(matches!(got, Err(FrameError::Timeout)), "{got:?}");
        let elapsed = started.elapsed();
        assert!(elapsed >= Duration::from_millis(100), "elapsed={elapsed:?}");
        assert!(elapsed < Duration::from_secs(2), "elapsed={elapsed:?}");
    }

    #[test]
    fn timed_read_rejects_a_frame_dribbled_past_its_total_deadline() {
        let (mut writer, stream) = loopback();
        let bytes = encode(FRAME_PING, &[7u8; 32]);
        let sender = std::thread::spawn(move || {
            // One byte every 60 ms: every individual read is prompt, yet the
            // complete frame takes far longer than its 250 ms budget.
            for b in bytes {
                if writer.write_all(&[b]).is_err() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(60));
            }
        });
        let started = Instant::now();
        let mut reader = &stream;
        let got = read_frame_timed(
            &mut reader,
            started + Duration::from_secs(2),
            Duration::from_millis(250),
            None,
        );
        let elapsed = started.elapsed();
        assert!(matches!(got, Err(FrameError::Timeout)), "{got:?}");
        assert!(elapsed >= Duration::from_millis(220), "elapsed={elapsed:?}");
        assert!(elapsed < Duration::from_secs(2), "elapsed={elapsed:?}");
        let _ = sender.join();
    }

    #[test]
    fn timed_read_hard_deadline_covers_a_slow_first_frame() {
        let (mut writer, stream) = loopback();
        let sender = std::thread::spawn(move || {
            let bytes = encode(FRAME_HELLO, &[b'x'; 64]);
            for b in bytes {
                if writer.write_all(&[b]).is_err() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        });
        let started = Instant::now();
        let hard = started + Duration::from_millis(200);
        let mut reader = &stream;
        let got = read_frame_timed(&mut reader, hard, Duration::from_secs(15), Some(hard));
        let elapsed = started.elapsed();
        assert!(matches!(got, Err(FrameError::Timeout)), "{got:?}");
        assert!(elapsed < Duration::from_secs(2), "elapsed={elapsed:?}");
        let _ = sender.join();
    }

    #[test]
    fn timed_read_rejects_an_announced_payload_without_buffering_it() {
        let (mut writer, stream) = loopback();
        let mut header = vec![FRAME_AUDIO_PCM];
        header.extend_from_slice(&(MAX_PAYLOAD as u32 + 1).to_be_bytes());
        writer.write_all(&header).unwrap();
        let now = Instant::now();
        let mut reader = &stream;
        let got = read_frame_timed(
            &mut reader,
            now + Duration::from_secs(1),
            Duration::from_secs(1),
            None,
        );
        assert!(
            matches!(got, Err(FrameError::PayloadTooLarge(_))),
            "{got:?}"
        );
    }

    #[test]
    fn key_action_parses_backspace_and_enter_with_clamped_repeat() {
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"backspace"}"#),
            Some(KeyActionRequest {
                key: KeyAction::Backspace,
                repeat: 1,
            })
        );
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"ENTER","repeat":3}"#),
            Some(KeyActionRequest {
                key: KeyAction::Enter,
                repeat: 3,
            })
        );
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"comma"}"#),
            Some(KeyActionRequest {
                key: KeyAction::Comma,
                repeat: 1,
            })
        );
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"PERIOD","repeat":2}"#),
            Some(KeyActionRequest {
                key: KeyAction::Period,
                repeat: 2,
            })
        );
        assert_eq!(KeyAction::Comma.unicode_text(), Some("，"));
        assert_eq!(KeyAction::Period.unicode_text(), Some("。"));
        assert_eq!(KeyAction::Backspace.unicode_text(), None);
        assert_eq!(KeyAction::Enter.unicode_text(), None);
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"backspace","repeat":0}"#),
            Some(KeyActionRequest {
                key: KeyAction::Backspace,
                repeat: 1,
            })
        );
        assert_eq!(
            KeyActionRequest::from_json(br#"{"key":"backspace","repeat":99}"#),
            Some(KeyActionRequest {
                key: KeyAction::Backspace,
                repeat: MAX_KEY_ACTION_REPEAT,
            })
        );
    }

    #[test]
    fn key_action_rejects_empty_oversized_broken_or_unknown_payloads() {
        assert!(KeyActionRequest::from_json(b"").is_none());
        assert!(KeyActionRequest::from_json(b"{oops").is_none());
        assert!(KeyActionRequest::from_json(br#"{"key":"escape"}"#).is_none());
        assert!(KeyActionRequest::from_json(br#"{"repeat":1}"#).is_none());
        let oversized = vec![b' '; MAX_KEY_ACTION_BYTES + 1];
        assert!(KeyActionRequest::from_json(&oversized).is_none());
    }
}
