//! ASR backends behind one trait.
//!
//! The first implementation talks to a locally managed `whisper-server`. Adding
//! Qwen3-ASR or sherpa-onnx later means one more impl here and one more arm in
//! `EngineKind`; nothing above this module changes.

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

#[derive(Debug)]
pub enum AsrError {
    Unreachable(String),
    Http(String),
    Decode(String),
    Timeout,
}

impl std::fmt::Display for AsrError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AsrError::Unreachable(e) => write!(f, "ASR 服务不可达: {e}"),
            AsrError::Http(e) => write!(f, "ASR 返回错误: {e}"),
            AsrError::Decode(e) => write!(f, "ASR 响应无法解析: {e}"),
            AsrError::Timeout => f.write_str("ASR 请求超时"),
        }
    }
}

impl std::error::Error for AsrError {}

/// Decoding knobs that are applied per request rather than at server start.
#[derive(Debug, Clone, PartialEq)]
pub struct DecodeOptions {
    /// `zh`, `en`, or `auto`.
    pub language: String,
    /// Whisper `temperature`. 0 with `no_fallback` is the anti-hallucination combo.
    pub temperature: f32,
    /// `best_of`; ignored by whisper when `beam_size > 0`.
    pub best_of: u32,
    /// `beam_size`; `-1` keeps whisper's greedy default.
    pub beam_size: i32,
    /// Hotword list sent as `prompt`.
    pub initial_prompt: String,
}

impl Default for DecodeOptions {
    fn default() -> Self {
        DecodeOptions {
            language: "zh".into(),
            temperature: 0.0,
            best_of: 2,
            beam_size: -1,
            initial_prompt: DEFAULT_PROMPT.to_string(),
        }
    }
}

pub const DEFAULT_PROMPT: &str = "以下是简体中文与英文编程术语混合的语音指令，请准确输出标点。DSH, DeepSeek Harness, Claude Code, Codex, Spring Boot, FastAPI, Rust, Go, Java, Python, Objective-C, iOS 6, git rebase, cargo build, Makefile, Docker, SQL, API。";

pub trait AsrEngine: Send + Sync {
    /// Shown next to every transcript.
    fn name(&self) -> String;
    /// Transcribes a 16-bit PCM WAV.
    fn transcribe(&self, wav: &[u8], opts: &DecodeOptions) -> Result<String, AsrError>;
}

/// `whisper.cpp` server over loopback HTTP.
pub struct WhisperHttp {
    host: String,
    port: u16,
    label: String,
}

impl WhisperHttp {
    pub fn new(host: impl Into<String>, port: u16, label: impl Into<String>) -> Self {
        WhisperHttp { host: host.into(), port, label: label.into() }
    }

    fn boundary() -> String {
        // Fixed: the request is built and parsed within one function call, so
        // there is nothing to collide with.
        "----agentdeckime7MA4YWxkTrZu0gW".to_string()
    }

    fn build_body(wav: &[u8], opts: &DecodeOptions, boundary: &str) -> Vec<u8> {
        fn field(body: &mut Vec<u8>, boundary: &str, name: &str, value: &str) {
            body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
            body.extend_from_slice(
                format!("Content-Disposition: form-data; name=\"{name}\"\r\n\r\n").as_bytes(),
            );
            body.extend_from_slice(value.as_bytes());
            body.extend_from_slice(b"\r\n");
        }

        let mut body = Vec::with_capacity(wav.len() + 1024);
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            b"Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n",
        );
        body.extend_from_slice(b"Content-Type: audio/wav\r\n\r\n");
        body.extend_from_slice(wav);
        body.extend_from_slice(b"\r\n");

        field(&mut body, boundary, "temperature", &format!("{:.2}", opts.temperature));
        field(&mut body, boundary, "response_format", "json");
        field(&mut body, boundary, "language", &opts.language);
        if opts.best_of > 0 {
            field(&mut body, boundary, "best_of", &opts.best_of.to_string());
        }
        if opts.beam_size > 0 {
            field(&mut body, boundary, "beam_size", &opts.beam_size.to_string());
        }
        if !opts.initial_prompt.trim().is_empty() {
            field(&mut body, boundary, "prompt", &opts.initial_prompt);
        }
        body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
        body
    }
}

/// Minimal HTTP/1.1 POST over loopback: no chunked responses, no TLS, no
/// redirects. That is all `whisper-server` ever answers with, and it keeps the
/// binary free of an HTTP stack.
fn http_post(host: &str, port: u16, path: &str, body: &[u8], content_type: &str, timeout: Duration) -> Result<String, AsrError> {
    let addr = format!("{host}:{port}");
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| AsrError::Unreachable(e.to_string()))?
        .next()
        .ok_or_else(|| AsrError::Unreachable(format!("no address for {addr}")))?;
    let mut stream =
        TcpStream::connect_timeout(&sock, Duration::from_secs(3)).map_err(|e| AsrError::Unreachable(e.to_string()))?;
    stream
        .set_read_timeout(Some(timeout))
        .map_err(|e| AsrError::Unreachable(e.to_string()))?;
    stream
        .set_write_timeout(Some(Duration::from_secs(30)))
        .map_err(|e| AsrError::Unreachable(e.to_string()))?;
    let _ = stream.set_nodelay(true);

    let head = format!(
        "POST {path} HTTP/1.1\r\nHost: {host}:{port}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream
        .write_all(head.as_bytes())
        .and_then(|_| stream.write_all(body))
        .map_err(|e| AsrError::Unreachable(e.to_string()))?;

    let mut raw = Vec::new();
    let mut buf = [0u8; 8192];
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                raw.extend_from_slice(&buf[..n]);
                if raw.len() > 8 << 20 {
                    break;
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut => {
                return Err(AsrError::Timeout);
            }
            Err(e) => return Err(AsrError::Unreachable(e.to_string())),
        }
    }
    if raw.is_empty() {
        return Err(AsrError::Unreachable("empty response".into()));
    }

    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| AsrError::Decode("no header terminator".into()))?;
    let head = String::from_utf8_lossy(&raw[..split]).to_string();
    let body_bytes = &raw[split + 4..];
    let status = head
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| AsrError::Decode("no status line".into()))?;
    let text = String::from_utf8_lossy(body_bytes).to_string();
    if status != 200 {
        return Err(AsrError::Http(format!("HTTP {status}: {}", text.trim())));
    }
    Ok(text)
}

impl AsrEngine for WhisperHttp {
    fn name(&self) -> String {
        if self.label.is_empty() {
            "whisper.cpp".into()
        } else {
            format!("whisper.cpp / {}", self.label)
        }
    }

    fn transcribe(&self, wav: &[u8], opts: &DecodeOptions) -> Result<String, AsrError> {
        let boundary = Self::boundary();
        let body = Self::build_body(wav, opts, &boundary);
        let content_type = format!("multipart/form-data; boundary={boundary}");
        let raw = http_post(
            &self.host,
            self.port,
            "/inference",
            &body,
            &content_type,
            Duration::from_secs(120),
        )?;

        #[derive(serde::Deserialize)]
        struct Resp {
            #[serde(default)]
            text: String,
        }
        let parsed: Resp = serde_json::from_str(&raw)
            .map_err(|e| AsrError::Decode(format!("{e}: {}", raw.chars().take(200).collect::<String>())))?;
        Ok(parsed.text.trim().to_string())
    }
}

/// Cheap liveness probe used by the GUI status light.
pub fn probe(host: &str, port: u16, timeout: Duration) -> bool {
    let addr = format!("{host}:{port}");
    let Ok(mut addrs) = addr.to_socket_addrs() else {
        return false;
    };
    let Some(first) = addrs.next() else {
        return false;
    };
    TcpStream::connect_timeout(&first, timeout).is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn multipart_body_carries_the_wav_and_the_decode_options() {
        let wav = b"RIFFxxxxWAVE";
        let opts = DecodeOptions {
            language: "zh".into(),
            temperature: 0.0,
            best_of: 3,
            beam_size: -1,
            initial_prompt: "DSH".into(),
        };
        let boundary = WhisperHttp::boundary();
        let body = WhisperHttp::build_body(wav, &opts, &boundary);
        let text = String::from_utf8_lossy(&body);

        assert!(text.contains("filename=\"audio.wav\""));
        assert!(text.contains("RIFFxxxxWAVE"));
        assert!(text.contains("name=\"language\"\r\n\r\nzh"));
        assert!(text.contains("name=\"best_of\"\r\n\r\n3"));
        assert!(text.contains("name=\"prompt\"\r\n\r\nDSH"));
        // Greedy beam means whisper ignores best_of, so we must not send it.
        assert!(!text.contains("name=\"beam_size\""));
        assert!(text.trim_end().ends_with("--"));
    }

    #[test]
    fn positive_beam_size_is_forwarded() {
        let opts = DecodeOptions { beam_size: 5, ..DecodeOptions::default() };
        let body = WhisperHttp::build_body(b"x", &opts, "B");
        assert!(String::from_utf8_lossy(&body).contains("name=\"beam_size\"\r\n\r\n5"));
    }

    #[test]
    fn empty_prompt_is_omitted_so_whisper_uses_its_own_default() {
        let opts = DecodeOptions { initial_prompt: "   ".into(), ..DecodeOptions::default() };
        let body = WhisperHttp::build_body(b"x", &opts, "B");
        assert!(!String::from_utf8_lossy(&body).contains("name=\"prompt\""));
    }

    #[test]
    fn default_options_match_the_accepted_poc() {
        let d = DecodeOptions::default();
        assert_eq!(d.language, "zh");
        assert_eq!(d.temperature, 0.0);
        assert_eq!(d.beam_size, -1);
        assert!(d.initial_prompt.contains("Claude Code"));
    }

    #[test]
    fn engine_name_includes_the_model_label() {
        assert_eq!(WhisperHttp::new("127.0.0.1", 1, "turbo").name(), "whisper.cpp / turbo");
        assert_eq!(WhisperHttp::new("127.0.0.1", 1, "").name(), "whisper.cpp");
    }

    #[test]
    fn probe_fails_fast_on_a_closed_port() {
        assert!(!probe("127.0.0.1", 1, Duration::from_millis(150)));
    }
}
