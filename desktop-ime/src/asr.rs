//! ASR backends behind one trait.
//!
//! The first implementation talks to a locally managed `whisper-server`. Adding
//! Qwen3-ASR or sherpa-onnx later means one more impl here and one more arm in
//! `EngineKind`; nothing above this module changes.

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

/// Largest WAV payload accepted by one transcript request: 32 MiB is about
/// 17 minutes of 16 kHz mono 16-bit audio. Bigger inputs are rejected before
/// the multipart body is built instead of inflating memory without bound.
pub const MAX_WAV_BYTES: usize = 32 * 1024 * 1024;

/// Largest HTTP response read from `whisper-server`. A response over this
/// limit is reported as an explicit error, never parsed from a truncated body.
pub const MAX_RESPONSE_BYTES: usize = 8 * 1024 * 1024;

#[derive(Debug)]
pub enum AsrError {
    Unreachable(String),
    Http(String),
    Decode(String),
    /// The request itself is unusable (empty or oversized audio).
    Input(String),
    Timeout,
}

impl std::fmt::Display for AsrError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AsrError::Unreachable(e) => write!(f, "ASR 服务不可达: {e}"),
            AsrError::Http(e) => write!(f, "ASR 返回错误: {e}"),
            AsrError::Decode(e) => write!(f, "ASR 响应无法解析: {e}"),
            AsrError::Input(e) => write!(f, "ASR 输入无效: {e}"),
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
        WhisperHttp {
            host: host.into(),
            port,
            label: label.into(),
        }
    }

    fn boundary() -> String {
        // Unique per request: a constant boundary can theoretically appear in
        // the audio or the user's hotword prompt and split the multipart body.
        use std::sync::atomic::{AtomicU64, Ordering};
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        format!("----agentdeckime{:08x}{:016x}", std::process::id(), n)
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

        field(
            &mut body,
            boundary,
            "temperature",
            &format!("{:.2}", opts.temperature),
        );
        field(&mut body, boundary, "response_format", "json");
        field(&mut body, boundary, "language", &opts.language);
        if opts.best_of > 0 {
            field(&mut body, boundary, "best_of", &opts.best_of.to_string());
        }
        if opts.beam_size > 0 {
            field(
                &mut body,
                boundary,
                "beam_size",
                &opts.beam_size.to_string(),
            );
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
fn http_post(
    host: &str,
    port: u16,
    path: &str,
    body: &[u8],
    content_type: &str,
    timeout: Duration,
) -> Result<String, AsrError> {
    let addr = format!("{host}:{port}");
    let sock = addr
        .to_socket_addrs()
        .map_err(|e| AsrError::Unreachable(e.to_string()))?
        .next()
        .ok_or_else(|| AsrError::Unreachable(format!("no address for {addr}")))?;
    let mut stream = TcpStream::connect_timeout(&sock, Duration::from_secs(3))
        .map_err(|e| AsrError::Unreachable(e.to_string()))?;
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
                if raw.len() + n > MAX_RESPONSE_BYTES {
                    return Err(AsrError::Http(format!(
                        "ASR 服务响应超过 {} MiB 上限，已中止读取",
                        MAX_RESPONSE_BYTES / (1024 * 1024)
                    )));
                }
                raw.extend_from_slice(&buf[..n]);
            }
            Err(e)
                if e.kind() == std::io::ErrorKind::WouldBlock
                    || e.kind() == std::io::ErrorKind::TimedOut =>
            {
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
        if wav.is_empty() {
            return Err(AsrError::Input("WAV 数据为空".into()));
        }
        if wav.len() > MAX_WAV_BYTES {
            return Err(AsrError::Input(format!(
                "WAV 数据 {:.1} MiB 超过 {} MiB 上限",
                wav.len() as f64 / (1024.0 * 1024.0),
                MAX_WAV_BYTES / (1024 * 1024)
            )));
        }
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
        let parsed: Resp = serde_json::from_str(&raw).map_err(|e| {
            AsrError::Decode(format!(
                "{e}: {}",
                raw.chars().take(200).collect::<String>()
            ))
        })?;
        Ok(parsed.text.trim().to_string())
    }
}

/// `llama.cpp` (`llama-server`) multimodal audio endpoint using the
/// OpenAI-compatible `POST /v1/audio/transcriptions` API (e.g. Qwen3-ASR).
pub struct LlamaHttp {
    host: String,
    port: u16,
    label: String,
}

impl LlamaHttp {
    pub fn new(host: impl Into<String>, port: u16, label: impl Into<String>) -> Self {
        LlamaHttp {
            host: host.into(),
            port,
            label: label.into(),
        }
    }

    fn build_body(wav: &[u8], opts: &DecodeOptions, model: &str, boundary: &str) -> Vec<u8> {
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

        let model_name = if model.trim().is_empty() {
            "qwen3-asr"
        } else {
            model.trim()
        };
        field(&mut body, boundary, "model", model_name);
        field(&mut body, boundary, "response_format", "json");
        field(
            &mut body,
            boundary,
            "temperature",
            &format!("{:.2}", opts.temperature),
        );
        let lang = opts.language.trim();
        if !lang.is_empty() && !lang.eq_ignore_ascii_case("auto") {
            field(&mut body, boundary, "language", lang);
        }
        if !opts.initial_prompt.trim().is_empty() {
            field(&mut body, boundary, "prompt", &opts.initial_prompt);
        }
        body.extend_from_slice(format!("--{boundary}--\r\n").as_bytes());
        body
    }
}

impl AsrEngine for LlamaHttp {
    fn name(&self) -> String {
        if self.label.is_empty() {
            "llama.cpp".into()
        } else {
            format!("llama.cpp / {}", self.label)
        }
    }

    fn transcribe(&self, wav: &[u8], opts: &DecodeOptions) -> Result<String, AsrError> {
        if wav.is_empty() {
            return Err(AsrError::Input("WAV 数据为空".into()));
        }
        if wav.len() > MAX_WAV_BYTES {
            return Err(AsrError::Input(format!(
                "WAV 数据 {:.1} MiB 超过 {} MiB 上限",
                wav.len() as f64 / (1024.0 * 1024.0),
                MAX_WAV_BYTES / (1024 * 1024)
            )));
        }
        let boundary = WhisperHttp::boundary();
        let body = Self::build_body(wav, opts, &self.label, &boundary);
        let content_type = format!("multipart/form-data; boundary={boundary}");
        let raw = http_post(
            &self.host,
            self.port,
            "/v1/audio/transcriptions",
            &body,
            &content_type,
            Duration::from_secs(120),
        )?;

        #[derive(serde::Deserialize)]
        struct Resp {
            #[serde(default)]
            text: String,
        }
        let parsed: Resp = serde_json::from_str(&raw).map_err(|e| {
            AsrError::Decode(format!(
                "{e}: {}",
                raw.chars().take(200).collect::<String>()
            ))
        })?;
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
        let opts = DecodeOptions {
            beam_size: 5,
            ..DecodeOptions::default()
        };
        let body = WhisperHttp::build_body(b"x", &opts, "B");
        assert!(String::from_utf8_lossy(&body).contains("name=\"beam_size\"\r\n\r\n5"));
    }

    #[test]
    fn empty_prompt_is_omitted_so_whisper_uses_its_own_default() {
        let opts = DecodeOptions {
            initial_prompt: "   ".into(),
            ..DecodeOptions::default()
        };
        let body = WhisperHttp::build_body(b"x", &opts, "B");
        assert!(!String::from_utf8_lossy(&body).contains("name=\"prompt\""));
    }

    #[test]
    fn llama_multipart_body_targets_openai_transcription_fields() {
        let opts = DecodeOptions {
            language: "auto".into(),
            temperature: 0.0,
            best_of: 2,
            beam_size: -1,
            initial_prompt: "AgentDeck".into(),
        };
        let body = LlamaHttp::build_body(b"RIFF", &opts, "Qwen3-ASR-0.6B-Q8_0.gguf", "B");
        let text = String::from_utf8_lossy(&body);
        assert!(text.contains("name=\"model\"\r\n\r\nQwen3-ASR-0.6B-Q8_0.gguf"));
        assert!(text.contains("name=\"response_format\"\r\n\r\njson"));
        assert!(text.contains("name=\"prompt\"\r\n\r\nAgentDeck"));
        // `auto` should be omitted so llama-server auto-detects language.
        assert!(!text.contains("name=\"language\""));
        assert_eq!(
            LlamaHttp::new("127.0.0.1", 8181, "qwen3").name(),
            "llama.cpp / qwen3"
        );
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
        assert_eq!(
            WhisperHttp::new("127.0.0.1", 1, "turbo").name(),
            "whisper.cpp / turbo"
        );
        assert_eq!(WhisperHttp::new("127.0.0.1", 1, "").name(), "whisper.cpp");
    }

    #[test]
    fn probe_fails_fast_on_a_closed_port() {
        assert!(!probe("127.0.0.1", 1, Duration::from_millis(150)));
    }

    #[test]
    fn boundaries_are_unique_per_request() {
        let a = WhisperHttp::boundary();
        let b = WhisperHttp::boundary();
        assert_ne!(a, b);
        assert!(a.starts_with("----agentdeckime"));
        let body = WhisperHttp::build_body(b"RIFF", &DecodeOptions::default(), &a);
        assert!(String::from_utf8_lossy(&body).starts_with(&format!("--{a}\r\n")));
    }

    #[test]
    fn empty_and_oversized_wavs_are_rejected_before_any_network_io() {
        // Port 1 is closed: reaching the network would surface as Unreachable.
        let engine = WhisperHttp::new("127.0.0.1", 1, "");
        let empty = engine
            .transcribe(&[], &DecodeOptions::default())
            .unwrap_err();
        assert!(
            matches!(empty, AsrError::Input(_)),
            "unexpected error: {empty}"
        );

        let oversized = vec![0u8; MAX_WAV_BYTES + 1];
        let err = engine
            .transcribe(&oversized, &DecodeOptions::default())
            .unwrap_err();
        assert!(matches!(err, AsrError::Input(_)), "unexpected error: {err}");
        assert!(err.to_string().contains("上限"), "unexpected error: {err}");
    }

    #[test]
    fn oversized_response_is_reported_instead_of_parsed_from_a_truncated_body() {
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            let (mut conn, _) = listener.accept().unwrap();
            let mut buf = [0u8; 4096];
            let _ = conn.read(&mut buf);
            let _ = conn.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n");
            let chunk = vec![b'x'; 64 * 1024];
            for _ in 0..(MAX_RESPONSE_BYTES / chunk.len() + 2) {
                if conn.write_all(&chunk).is_err() {
                    break;
                }
            }
        });
        let engine = WhisperHttp::new("127.0.0.1", port, "");
        let err = engine
            .transcribe(b"RIFFxxxxWAVE", &DecodeOptions::default())
            .unwrap_err();
        let _ = server.join();
        assert!(matches!(err, AsrError::Http(_)), "unexpected error: {err}");
        assert!(err.to_string().contains("8 MiB"), "unexpected error: {err}");
    }
}
