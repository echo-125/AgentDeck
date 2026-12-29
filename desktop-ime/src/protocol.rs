//! Wire protocol for `voice-device-v2`: a 5-byte header followed by a payload.
//!
//! The byte layout is frozen by `proto/voice-device-v2.md` and is byte-identical
//! to the v1 PoC, so a device that never sends `HELLO` keeps working.

use std::io::{self, Read};
use std::net::TcpStream;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

pub const PROTO_MAJOR: u32 = 2;
pub const PROTO_MINOR: u32 = 1;
pub const SERVER_NAME: &str = "AgentDeck IME";
pub const SERVER_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Capabilities advertised by this server in `HELLO_ACK`, UDP discovery, and
/// `/api/v1/status`.
pub const SERVER_CAPABILITIES: &[&str] = &[
    "audio_pcm",
    "audio_ima_adpcm",
    "audio_cancel",
    "key_action",
    "text_action",
    "image_action",
    "control",
    "state_sync",
    "ws",
    "http",
];

pub const FRAME_AUDIO_START: u8 = 0x01;
pub const FRAME_AUDIO_PCM: u8 = 0x02;
pub const FRAME_AUDIO_STOP: u8 = 0x03;
pub const FRAME_RESULT: u8 = 0x04;
pub const FRAME_PING: u8 = 0x05;
pub const FRAME_PONG: u8 = 0x06;
pub const FRAME_HELLO: u8 = 0x07;
pub const FRAME_HELLO_ACK: u8 = 0x08;
pub const FRAME_KEY_ACTION: u8 = 0x09;
pub const FRAME_AUDIO_CANCEL: u8 = 0x0A;
pub const FRAME_TEXT_ACTION: u8 = 0x0B;
pub const FRAME_SERVER_STATE: u8 = 0x0C;
pub const FRAME_CONTROL: u8 = 0x0D;
pub const FRAME_IMAGE_ACTION: u8 = 0x0E;

/// Upper bound for one frame; a 60 s 16 kHz mono chunk is ~1.9 MB.
pub const MAX_PAYLOAD: usize = 4 << 20;
/// Exclusive upper bound for `FRAME_IMAGE_ACTION` (`0x0E`).
pub const MAX_IMAGE_PAYLOAD: usize = 12 * 1024 * 1024;
/// Upper bound for `IMAGE_ACTION` JSON metadata prefix.
pub const MAX_IMAGE_META_BYTES: usize = 4 * 1024;

pub fn max_payload_for(kind: u8) -> usize {
    if kind == FRAME_IMAGE_ACTION {
        MAX_IMAGE_PAYLOAD
    } else {
        MAX_PAYLOAD
    }
}
/// Upper bound for a `KEY_ACTION` JSON payload.
pub const MAX_KEY_ACTION_BYTES: usize = 256;
/// Upper bound for an `AUDIO_CANCEL` payload.
pub const MAX_AUDIO_CANCEL_BYTES: usize = 256;
/// Upper bound for a `TEXT_ACTION` JSON payload.
pub const MAX_TEXT_ACTION_BYTES: usize = 8 * 1024;
/// Upper bound for a `CONTROL` JSON payload.
pub const MAX_CONTROL_BYTES: usize = 512;
/// Maximum number of synthetic key presses accepted in a single `KEY_ACTION`.
pub const MAX_KEY_ACTION_REPEAT: u32 = 10;

/// Constant-time string comparison for bearer/token validation.
pub fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    let max_len = ab.len().max(bb.len());
    let mut diff = ab.len() ^ bb.len();
    for i in 0..max_len {
        let x = ab.get(i).copied().unwrap_or(0);
        let y = bb.get(i).copied().unwrap_or(0);
        diff |= (x ^ y) as usize;
    }
    diff == 0
}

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
    if len as usize > max_payload_for(header[0]) {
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
    if len > max_payload_for(header[0]) {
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

/// Wire audio encoding announced in `AUDIO_START.codec` (or HTTP query).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AudioCodec {
    #[default]
    PcmS16Le,
    ImaAdpcm,
}

impl AudioCodec {
    pub fn from_str_lossy(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "ima_adpcm" | "ima-adpcm" | "adpcm" => AudioCodec::ImaAdpcm,
            _ => AudioCodec::PcmS16Le,
        }
    }

    pub fn parse_strict(raw: &str) -> Result<Self, &'static str> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "pcm" | "pcm_s16le" | "s16le" => Ok(AudioCodec::PcmS16Le),
            "ima_adpcm" | "ima-adpcm" | "adpcm" => Ok(AudioCodec::ImaAdpcm),
            _ => Err("不支持的音频编码格式"),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            AudioCodec::PcmS16Le => "pcm_s16le",
            AudioCodec::ImaAdpcm => "ima_adpcm",
        }
    }
}

/// Parsed `AUDIO_START` metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioStart {
    pub rate: u32,
    pub channels: u16,
    pub codec: AudioCodec,
    /// When `codec == ImaAdpcm` and true, every audio chunk begins with a
    /// 4-byte `[predictor: i16 LE][step_index: u8][reserved: u8]` header.
    pub adpcm_frame_header: bool,
    /// Optional per-utterance override for PC auto-injection.
    /// `None` follows the server's global `auto_inject` toggle; `Some(false)`
    /// runs full ASR + correction + history and returns `RESULT`, but skips
    /// injecting into the active PC window for this utterance only.
    pub inject: Option<bool>,
}

impl Default for AudioStart {
    fn default() -> Self {
        AudioStart {
            rate: 16_000,
            channels: 1,
            codec: AudioCodec::PcmS16Le,
            adpcm_frame_header: false,
            inject: None,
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
            #[serde(default)]
            codec: Option<String>,
            #[serde(default)]
            adpcm_frame_header: Option<bool>,
            #[serde(default)]
            inject: Option<bool>,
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
        let codec = raw
            .codec
            .as_deref()
            .map(AudioCodec::from_str_lossy)
            .unwrap_or(AudioCodec::PcmS16Le);
        // IMA-ADPCM streams are mono (1 ch) so each nibble unpacks cleanly.
        let channels = if codec == AudioCodec::ImaAdpcm {
            1
        } else {
            match raw.ch {
                Some(2) => 2,
                _ => 1,
            }
        };
        let adpcm_frame_header =
            codec == AudioCodec::ImaAdpcm && raw.adpcm_frame_header.unwrap_or(false);
        AudioStart {
            rate,
            channels,
            codec,
            adpcm_frame_header,
            inject: raw.inject,
        }
    }
}

/// Allowed remote key actions sent by `FRAME_KEY_ACTION` (`0x09`) and `/api/v1/key`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyAction {
    Backspace,
    Enter,
    Comma,
    Period,
    Undo,
    Space,
    Tab,
    Esc,
    Delete,
    Up,
    Down,
    Left,
    Right,
}

impl KeyAction {
    pub fn label(self) -> &'static str {
        match self {
            KeyAction::Backspace => "退格",
            KeyAction::Enter => "回车",
            KeyAction::Comma => "逗号",
            KeyAction::Period => "句号",
            KeyAction::Undo => "撤销",
            KeyAction::Space => "空格",
            KeyAction::Tab => "Tab",
            KeyAction::Esc => "Esc",
            KeyAction::Delete => "Delete",
            KeyAction::Up => "上",
            KeyAction::Down => "下",
            KeyAction::Left => "左",
            KeyAction::Right => "右",
        }
    }

    /// Direct Unicode text emitted via `KEYEVENTF_UNICODE` without touching the
    /// clipboard. Returns `None` for virtual-key actions.
    pub fn unicode_text(self) -> Option<&'static str> {
        match self {
            KeyAction::Comma => Some("，"),
            KeyAction::Period => Some("。"),
            _ => None,
        }
    }

    pub fn parse_name(name: &str) -> Option<Self> {
        match name.trim().to_ascii_lowercase().as_str() {
            "backspace" => Some(KeyAction::Backspace),
            "enter" => Some(KeyAction::Enter),
            "comma" => Some(KeyAction::Comma),
            "period" => Some(KeyAction::Period),
            "undo" => Some(KeyAction::Undo),
            "space" => Some(KeyAction::Space),
            "tab" => Some(KeyAction::Tab),
            "esc" | "escape" => Some(KeyAction::Esc),
            "delete" | "del" => Some(KeyAction::Delete),
            "up" => Some(KeyAction::Up),
            "down" => Some(KeyAction::Down),
            "left" => Some(KeyAction::Left),
            "right" => Some(KeyAction::Right),
            _ => None,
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
        let key = KeyAction::parse_name(&raw.key)?;
        let repeat = raw.repeat.unwrap_or(1).clamp(1, MAX_KEY_ACTION_REPEAT);
        Some(KeyActionRequest { key, repeat })
    }
}

/// Parsed `TEXT_ACTION` (`0x0B` / HTTP `/api/v1/text` / WS `text_action`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TextActionRequest {
    pub text: String,
    pub enter: bool,
}

impl TextActionRequest {
    pub fn from_json(payload: &[u8]) -> Result<Self, &'static str> {
        if payload.is_empty() {
            return Err("TEXT_ACTION payload 为空");
        }
        if payload.len() > MAX_TEXT_ACTION_BYTES {
            return Err("TEXT_ACTION payload 超过 8 KiB 上限");
        }
        #[derive(serde::Deserialize)]
        struct Raw {
            text: String,
            #[serde(default)]
            enter: Option<bool>,
        }
        let raw: Raw = serde_json::from_slice(payload).map_err(|_| "TEXT_ACTION JSON 格式错误")?;
        if raw.text.trim().is_empty() {
            return Err("文本不能为空");
        }
        Ok(TextActionRequest {
            text: raw.text,
            enter: raw.enter.unwrap_or(false),
        })
    }
}

/// Remote control operation (`0x0D CONTROL` / HTTP `/api/v1/control` / WS `control`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlOp {
    SetAutoInject(bool),
    SetAutoEnter(bool),
    GetState,
}

impl ControlOp {
    pub fn parse_json(payload: &[u8]) -> Result<Self, &'static str> {
        if payload.is_empty() {
            return Err("CONTROL payload 为空");
        }
        if payload.len() > MAX_CONTROL_BYTES {
            return Err("CONTROL payload 超过 512 字节上限");
        }
        #[derive(serde::Deserialize)]
        struct Raw {
            op: String,
            #[serde(default)]
            value: Option<bool>,
        }
        let raw: Raw = serde_json::from_slice(payload).map_err(|_| "CONTROL JSON 格式错误")?;
        Self::from_parts(&raw.op, raw.value)
    }

    pub fn from_parts(op: &str, value: Option<bool>) -> Result<Self, &'static str> {
        match op.trim().to_ascii_lowercase().as_str() {
            "set_auto_inject" => Ok(ControlOp::SetAutoInject(
                value.ok_or("缺少布尔字段 value")?,
            )),
            "set_auto_enter" => Ok(ControlOp::SetAutoEnter(
                value.ok_or("缺少布尔字段 value")?,
            )),
            "get_state" => Ok(ControlOp::GetState),
            _ => Err("不支持的 control op"),
        }
    }
}

/// Optional metadata header carried by `FRAME_IMAGE_ACTION` (`0x0E`).
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Deserialize)]
#[serde(default)]
pub struct ImageMeta {
    pub mime: String,
    pub filename: String,
}

/// Parses `[meta_len: 2B BE][meta_json][image_bytes]` from an `IMAGE_ACTION`
/// (`0x0E`) frame payload. When `meta_len == 0`, the remaining bytes are raw
/// image data.
pub fn parse_image_action(payload: &[u8]) -> Result<(ImageMeta, &[u8]), &'static str> {
    if payload.len() < 2 {
        return Err("IMAGE_ACTION payload 过短");
    }
    if payload.len() > MAX_IMAGE_PAYLOAD {
        return Err("IMAGE_ACTION payload 超过 12 MiB 上限");
    }
    let meta_len = u16::from_be_bytes([payload[0], payload[1]]) as usize;
    if meta_len > MAX_IMAGE_META_BYTES {
        return Err("IMAGE_ACTION meta 长度超过上限");
    }
    if 2 + meta_len > payload.len() {
        return Err("IMAGE_ACTION meta 长度越界");
    }
    let meta = if meta_len == 0 {
        ImageMeta::default()
    } else {
        serde_json::from_slice(&payload[2..2 + meta_len])
            .map_err(|_| "IMAGE_ACTION meta JSON 格式错误")?
    };
    let image_bytes = &payload[2 + meta_len..];
    if image_bytes.is_empty() {
        return Err("IMAGE_ACTION 图片内容为空");
    }
    Ok((meta, image_bytes))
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
        assert!(KeyActionRequest::from_json(br#"{"key":"f12"}"#).is_none());
        assert!(KeyActionRequest::from_json(br#"{"repeat":1}"#).is_none());
        let oversized = vec![b' '; MAX_KEY_ACTION_BYTES + 1];
        assert!(KeyActionRequest::from_json(&oversized).is_none());
    }

    #[test]
    fn key_action_supports_extended_whitelist() {
        for (name, expected) in [
            ("undo", KeyAction::Undo),
            ("space", KeyAction::Space),
            ("tab", KeyAction::Tab),
            ("esc", KeyAction::Esc),
            ("ESCAPE", KeyAction::Esc),
            ("delete", KeyAction::Delete),
            ("del", KeyAction::Delete),
            ("up", KeyAction::Up),
            ("down", KeyAction::Down),
            ("left", KeyAction::Left),
            ("right", KeyAction::Right),
        ] {
            let body = serde_json::json!({ "key": name, "repeat": 2 }).to_string();
            assert_eq!(
                KeyActionRequest::from_json(body.as_bytes()),
                Some(KeyActionRequest {
                    key: expected,
                    repeat: 2,
                }),
                "key={name}"
            );
        }
    }

    #[test]
    fn text_action_and_control_enforce_bounds_and_validation() {
        assert_eq!(
            TextActionRequest::from_json(br#"{"text":"hello","enter":true}"#).unwrap(),
            TextActionRequest {
                text: "hello".into(),
                enter: true,
            }
        );
        assert!(TextActionRequest::from_json(br#"{"text":"   "}"#).is_err());
        assert!(TextActionRequest::from_json(b"").is_err());
        let huge = format!(r#"{{"text":"{}"}}"#, "a".repeat(MAX_TEXT_ACTION_BYTES));
        assert!(TextActionRequest::from_json(huge.as_bytes()).is_err());

        assert_eq!(
            ControlOp::parse_json(br#"{"op":"set_auto_inject","value":false}"#).unwrap(),
            ControlOp::SetAutoInject(false)
        );
        assert_eq!(
            ControlOp::parse_json(br#"{"op":"set_auto_enter","value":true}"#).unwrap(),
            ControlOp::SetAutoEnter(true)
        );
        assert_eq!(
            ControlOp::parse_json(br#"{"op":"get_state"}"#).unwrap(),
            ControlOp::GetState
        );
        assert!(ControlOp::parse_json(br#"{"op":"set_auto_inject"}"#).is_err());
        assert!(ControlOp::parse_json(br#"{"op":"drop_db"}"#).is_err());
        let big_ctrl = vec![b' '; MAX_CONTROL_BYTES + 1];
        assert!(ControlOp::parse_json(&big_ctrl).is_err());
    }

    #[test]
    fn audio_start_parses_ima_adpcm_and_forces_mono() {
        let s = AudioStart::from_json(
            br#"{"rate":16000,"ch":2,"codec":"ima_adpcm","adpcm_frame_header":true}"#,
        );
        assert_eq!(s.codec, AudioCodec::ImaAdpcm);
        assert_eq!(s.channels, 1);
        assert!(s.adpcm_frame_header);
        assert!(
            !AudioStart::from_json(
                br#"{"rate":16000,"codec":"pcm_s16le","adpcm_frame_header":true}"#
            )
            .adpcm_frame_header
        );
    }

    #[test]
    fn audio_start_parses_optional_inject_override() {
        assert_eq!(AudioStart::from_json(br#"{"rate":16000}"#).inject, None);
        assert_eq!(
            AudioStart::from_json(br#"{"rate":16000,"inject":false}"#).inject,
            Some(false)
        );
        assert_eq!(
            AudioStart::from_json(br#"{"rate":16000,"inject":true}"#).inject,
            Some(true)
        );
    }

    #[test]
    fn constant_time_eq_compares_correctly() {
        assert!(constant_time_eq("secret-1", "secret-1"));
        assert!(!constant_time_eq("secret-1", "secret-2"));
        assert!(!constant_time_eq("short", "much-longer"));
        assert!(constant_time_eq("", ""));
    }

    #[test]
    fn image_action_parses_meta_and_raw_and_enforces_12m_cap() {
        let mut pkt = Vec::new();
        let meta = br#"{"mime":"image/png","filename":"a.png"}"#;
        pkt.extend_from_slice(&(meta.len() as u16).to_be_bytes());
        pkt.extend_from_slice(meta);
        pkt.extend_from_slice(&[1, 2, 3, 4]);
        let (parsed, bytes) = parse_image_action(&pkt).unwrap();
        assert_eq!(parsed.mime, "image/png");
        assert_eq!(parsed.filename, "a.png");
        assert_eq!(bytes, &[1, 2, 3, 4]);

        let mut raw_pkt = vec![0, 0];
        raw_pkt.extend_from_slice(&[0xFF, 0xD8, 0xFF]);
        let (m, b) = parse_image_action(&raw_pkt).unwrap();
        assert!(m.mime.is_empty());
        assert_eq!(b, &[0xFF, 0xD8, 0xFF]);

        assert!(parse_image_action(&[0, 0]).is_err());
        assert!(parse_image_action(&[0, 5, b'{']).is_err());
        assert_eq!(max_payload_for(FRAME_IMAGE_ACTION), MAX_IMAGE_PAYLOAD);
        assert_eq!(max_payload_for(FRAME_AUDIO_PCM), MAX_PAYLOAD);
    }
}
