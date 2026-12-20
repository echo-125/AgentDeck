//! Wire protocol for `voice-device-v2`: a 5-byte header followed by a payload.
//!
//! The byte layout is frozen by `proto/voice-device-v2.md` and is byte-identical
//! to the v1 PoC, so a device that never sends `HELLO` keeps working.

use std::io::{self, Read};

pub const FRAME_AUDIO_START: u8 = 0x01;
pub const FRAME_AUDIO_PCM: u8 = 0x02;
pub const FRAME_AUDIO_STOP: u8 = 0x03;
pub const FRAME_RESULT: u8 = 0x04;
pub const FRAME_PING: u8 = 0x05;
pub const FRAME_PONG: u8 = 0x06;
pub const FRAME_HELLO: u8 = 0x07;
pub const FRAME_HELLO_ACK: u8 = 0x08;

/// Upper bound for one frame; a 60 s 16 kHz mono chunk is ~1.9 MB.
pub const MAX_PAYLOAD: usize = 4 << 20;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: u8,
    pub payload: Vec<u8>,
}

#[derive(Debug)]
pub enum FrameError {
    Io(io::Error),
    PayloadTooLarge(u32),
}

impl std::fmt::Display for FrameError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FrameError::Io(e) => write!(f, "socket read failed: {e}"),
            FrameError::PayloadTooLarge(n) => {
                write!(f, "frame payload {n} exceeds {MAX_PAYLOAD} bytes")
            }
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
    Ok(Some(Frame { kind: header[0], payload }))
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

/// Parsed `AUDIO_START` metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AudioStart {
    pub rate: u32,
    pub channels: u16,
}

impl Default for AudioStart {
    fn default() -> Self {
        AudioStart { rate: 16_000, channels: 1 }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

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
}
