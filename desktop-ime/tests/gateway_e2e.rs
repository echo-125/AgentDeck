//! End-to-end tests for `voice-device-v2.1` extensions, audio normalization /
//! IMA-ADPCM decoding, HTTP REST API, WebSocket gateway, and token auth.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use agentdeck_ime::audio::{self, ImaAdpcmEncoder};
use agentdeck_ime::config::Config;
use agentdeck_ime::engine::EngineManager;
use agentdeck_ime::gateway::ws_accept_key;
use agentdeck_ime::net::{AudioServer, ServerLimits, DISCOVERY_MAGIC};
use agentdeck_ime::protocol::{
    self, encode, Frame, FRAME_AUDIO_CANCEL, FRAME_AUDIO_PCM, FRAME_AUDIO_START, FRAME_AUDIO_STOP,
    FRAME_CONTROL, FRAME_HELLO, FRAME_HELLO_ACK, FRAME_IMAGE_ACTION, FRAME_KEY_ACTION,
    FRAME_PING, FRAME_PONG, FRAME_RESULT, FRAME_SERVER_STATE, FRAME_TEXT_ACTION,
};
use agentdeck_ime::state::AppState;

fn make_state(asr_port: u16, auth_token: &str) -> Arc<AppState> {
    let cfg = Config {
        auto_inject: false,
        auth_token: auth_token.to_string(),
        ..Config::default()
    };
    AppState::new(cfg, EngineManager::new(asr_port), None)
}

fn start_with_gateway(st: &Arc<AppState>) -> (AudioServer, u16, u16) {
    let limits = ServerLimits {
        gateway_port: Some(0),
        ..ServerLimits::default()
    };
    let server = AudioServer::try_start_with(st.clone(), 0, limits).expect("start server");
    let tcp_port = server.port();
    let gw_port = server.gateway_port().expect("gateway should bind");
    (server, tcp_port, gw_port)
}

fn connect(port: u16) -> TcpStream {
    let s = TcpStream::connect(("127.0.0.1", port)).expect("connect");
    s.set_read_timeout(Some(Duration::from_secs(5))).ok();
    s.set_write_timeout(Some(Duration::from_secs(5))).ok();
    s.set_nodelay(true).ok();
    s
}

fn read_frame(s: &mut TcpStream) -> Frame {
    protocol::read_frame(s)
        .expect("read frame")
        .expect("unexpected EOF")
}

fn wait_until(timeout: Duration, mut cond: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        if cond() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn tone_pcm(rate: u32, ms: u32, channels: u16) -> Vec<u8> {
    let frames = (rate as u64 * ms as u64 / 1000) as usize;
    let mut out = Vec::with_capacity(frames * channels as usize * 2);
    for i in 0..frames {
        let phase = i as f32 * 2.0 * std::f32::consts::PI * 300.0 / rate as f32;
        let v = (phase.sin() * 0.5 * 32767.0) as i16;
        for _ in 0..channels {
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    out
}

/// Fake whisper HTTP endpoint that captures uploaded WAV headers/bytes.
struct CapturingAsr {
    port: u16,
    running: Arc<AtomicBool>,
    captured_wavs: Arc<Mutex<Vec<Vec<u8>>>>,
    accept: Option<JoinHandle<()>>,
}

impl CapturingAsr {
    fn start(text: &str) -> Self {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fake asr");
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let running = Arc::new(AtomicBool::new(true));
        let captured_wavs = Arc::new(Mutex::new(Vec::new()));
        let r = running.clone();
        let cap = captured_wavs.clone();
        let reply_text = text.to_string();
        let accept = thread::spawn(move || {
            while r.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((mut stream, _)) => {
                        // On Windows, accepted sockets inherit non-blocking mode from the listener.
                        let _ = stream.set_nonblocking(false);
                        let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                        let mut buf = Vec::new();
                        let mut tmp = [0u8; 8192];
                        let mut expected: Option<usize> = None;
                        loop {
                            match stream.read(&mut tmp) {
                                Ok(0) => break,
                                Ok(n) => {
                                    buf.extend_from_slice(&tmp[..n]);
                                    if expected.is_none() {
                                        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                                            let head = String::from_utf8_lossy(&buf[..pos]);
                                            let len = head
                                                .lines()
                                                .find_map(|line| {
                                                    let (k, v) = line.split_once(':')?;
                                                    if k.eq_ignore_ascii_case("content-length") {
                                                        v.trim().parse::<usize>().ok()
                                                    } else {
                                                        None
                                                    }
                                                })
                                                .unwrap_or(0);
                                            expected = Some(pos + 4 + len);
                                        }
                                    }
                                    if expected.is_some_and(|tot| buf.len() >= tot) {
                                        break;
                                    }
                                }
                                Err(_) => break,
                            }
                        }
                        if let Some(wav_pos) = buf.windows(4).position(|w| w == b"RIFF") {
                            let wav_size = if wav_pos + 8 <= buf.len() {
                                let riff_len = u32::from_le_bytes([
                                    buf[wav_pos + 4],
                                    buf[wav_pos + 5],
                                    buf[wav_pos + 6],
                                    buf[wav_pos + 7],
                                ]) as usize;
                                (riff_len + 8).min(buf.len() - wav_pos)
                            } else {
                                buf.len() - wav_pos
                            };
                            cap.lock().unwrap().push(buf[wav_pos..wav_pos + wav_size].to_vec());
                        }
                        let body = serde_json::json!({ "text": reply_text }).to_string();
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            body.len(),
                            body
                        );
                        let _ = stream.write_all(resp.as_bytes());
                        let _ = stream.flush();
                        let _ = stream.shutdown(std::net::Shutdown::Write);
                        // Drain peer close briefly so Windows does not emit RST (10054).
                        let mut drain = [0u8; 64];
                        let _ = stream.set_read_timeout(Some(Duration::from_millis(50)));
                        let _ = stream.read(&mut drain);
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });
        CapturingAsr {
            port,
            running,
            captured_wavs,
            accept: Some(accept),
        }
    }

    fn wavs(&self) -> Vec<Vec<u8>> {
        self.captured_wavs.lock().unwrap().clone()
    }
}

impl Drop for CapturingAsr {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Release);
        if let Some(h) = self.accept.take() {
            let _ = h.join();
        }
    }
}

// ------------------------------------------------------------ HTTP helpers

fn http_request(
    port: u16,
    method: &str,
    target: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> (u16, String, Vec<u8>) {
    let mut s = connect(port);
    let mut req = format!(
        "{method} {target} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str("\r\n");
    s.write_all(req.as_bytes()).unwrap();
    if !body.is_empty() {
        s.write_all(body).unwrap();
    }
    s.flush().unwrap();

    let mut raw = Vec::new();
    s.read_to_end(&mut raw).unwrap();
    let split = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .expect("HTTP response separator");
    let head = String::from_utf8_lossy(&raw[..split]).to_string();
    let status = head
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse::<u16>()
        .unwrap();
    (status, head, raw[split + 4..].to_vec())
}

fn http_json(
    port: u16,
    method: &str,
    target: &str,
    headers: &[(&str, &str)],
    body: &[u8],
) -> (u16, serde_json::Value) {
    let (status, _, bytes) = http_request(port, method, target, headers, body);
    let json = serde_json::from_slice(&bytes)
        .unwrap_or_else(|e| panic!("invalid json ({e}): {}", String::from_utf8_lossy(&bytes)));
    (status, json)
}

// ------------------------------------------------------------ WS helpers

fn ws_handshake(port: u16, target: &str) -> Result<TcpStream, u16> {
    let mut s = connect(port);
    let key = "dGhlIHNhbXBsZSBub25jZQ==";
    let req = format!(
        "GET {target} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
    );
    s.write_all(req.as_bytes()).unwrap();
    let mut buf = Vec::new();
    let mut b = [0u8; 1];
    while !buf.ends_with(b"\r\n\r\n") {
        if s.read(&mut b).unwrap() == 0 {
            panic!("EOF during WS upgrade");
        }
        buf.push(b[0]);
    }
    let head = String::from_utf8_lossy(&buf);
    let status = head
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse::<u16>()
        .unwrap();
    if status != 101 {
        return Err(status);
    }
    let expected = ws_accept_key(key);
    assert!(
        head.contains(&expected),
        "bad Sec-WebSocket-Accept: {head}"
    );
    Ok(s)
}

fn ws_send_masked(s: &mut TcpStream, fin: bool, opcode: u8, payload: &[u8]) {
    let mask = [0x12u8, 0x34, 0x56, 0x78];
    let mut out = Vec::with_capacity(payload.len() + 14);
    out.push((if fin { 0x80 } else { 0 }) | (opcode & 0x0F));
    if payload.len() <= 125 {
        out.push(0x80 | payload.len() as u8);
    } else if payload.len() <= u16::MAX as usize {
        out.push(0x80 | 126);
        out.extend_from_slice(&(payload.len() as u16).to_be_bytes());
    } else {
        out.push(0x80 | 127);
        out.extend_from_slice(&(payload.len() as u64).to_be_bytes());
    }
    out.extend_from_slice(&mask);
    for (i, &byte) in payload.iter().enumerate() {
        out.push(byte ^ mask[i & 3]);
    }
    s.write_all(&out).unwrap();
}

fn ws_read_frame(s: &mut TcpStream) -> (u8, Vec<u8>) {
    let mut h = [0u8; 2];
    s.read_exact(&mut h).unwrap();
    let opcode = h[0] & 0x0F;
    let len7 = (h[1] & 0x7F) as u64;
    let len = match len7 {
        0..=125 => len7,
        126 => {
            let mut ext = [0u8; 2];
            s.read_exact(&mut ext).unwrap();
            u16::from_be_bytes(ext) as u64
        }
        127 => {
            let mut ext = [0u8; 8];
            s.read_exact(&mut ext).unwrap();
            u64::from_be_bytes(ext)
        }
        _ => unreachable!(),
    } as usize;
    let mut payload = vec![0u8; len];
    if len > 0 {
        s.read_exact(&mut payload).unwrap();
    }
    (opcode, payload)
}

fn ws_read_json(s: &mut TcpStream) -> serde_json::Value {
    let (op, data) = ws_read_frame(s);
    assert_eq!(op, 0x1, "expected WS text frame, got op={op}");
    serde_json::from_slice(&data).expect("valid ws json")
}

// ------------------------------------------------------------ TCP v2.1 tests

#[test]
fn v2_1_hello_state_sync_and_legacy_isolation() {
    let st = make_state(1, "");
    let (server, tcp_port, gw_port) = start_with_gateway(&st);

    // 1. Legacy v2 client WITHOUT `state_sync`.
    let mut legacy = connect(tcp_port);
    legacy
        .write_all(&encode(
            FRAME_HELLO,
            br#"{"device_id":"ios6-legacy","device_name":"iPhone 4s","platform":"ios6","proto":2}"#,
        ))
        .unwrap();
    let legacy_ack = read_frame(&mut legacy);
    assert_eq!(legacy_ack.kind, FRAME_HELLO_ACK);
    let legacy_json: serde_json::Value = serde_json::from_slice(&legacy_ack.payload).unwrap();
    assert_eq!(legacy_json["proto"], 2);
    assert_eq!(legacy_json["proto_minor"], 1);
    assert_eq!(legacy_json["ws_port"], gw_port);
    assert_eq!(legacy_json["auth_required"], false);
    assert!(legacy_json["capabilities"].is_array());

    // 2. Modern v2.1 client WITH `state_sync`.
    let mut modern = connect(tcp_port);
    modern
        .write_all(&encode(
            FRAME_HELLO,
            br#"{"device_id":"esp-1","device_type":"mcu","client_version":"0.2","capabilities":["state_sync","audio_ima_adpcm"]}"#,
        ))
        .unwrap();
    let modern_ack = read_frame(&mut modern);
    assert_eq!(modern_ack.kind, FRAME_HELLO_ACK);
    let init_state = read_frame(&mut modern);
    assert_eq!(init_state.kind, FRAME_SERVER_STATE);
    let init_json: serde_json::Value = serde_json::from_slice(&init_state.payload).unwrap();
    assert_eq!(init_json["auto_inject"], false);

    // Verify DeviceSession captures new v2.1 fields.
    assert!(wait_until(Duration::from_secs(2), || {
        st.device_snapshot()
            .sessions
            .iter()
            .any(|d| d.device_id == "esp-1")
    }));
    let esp = st
        .device_snapshot()
        .sessions
        .into_iter()
        .find(|d| d.device_id == "esp-1")
        .unwrap();
    assert_eq!(esp.device_type, "mcu");
    assert_eq!(esp.transport, "tcp");
    assert!(esp.has_capability("state_sync"));

    // 3. CONTROL toggles auto_enter -> modern receives SERVER_STATE, legacy does NOT.
    modern
        .write_all(&encode(
            FRAME_CONTROL,
            br#"{"op":"set_auto_enter","value":true}"#,
        ))
        .unwrap();
    let ctrl_state = read_frame(&mut modern);
    assert_eq!(ctrl_state.kind, FRAME_SERVER_STATE);
    let ctrl_json: serde_json::Value = serde_json::from_slice(&ctrl_state.payload).unwrap();
    assert_eq!(ctrl_json["auto_enter"], true);
    assert!(st.toggles.auto_enter());

    // Legacy client pings and must receive PONG immediately (no stray SERVER_STATE).
    legacy.write_all(&encode(FRAME_PING, b"ok")).unwrap();
    let pong = read_frame(&mut legacy);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"ok");

    // Reset auto_enter back to false.
    modern
        .write_all(&encode(
            FRAME_CONTROL,
            br#"{"op":"set_auto_enter","value":false}"#,
        ))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || !st.toggles.auto_enter()));

    drop(legacy);
    drop(modern);
    server.stop();
}

#[test]
fn tcp_audio_cancel_text_action_and_extended_keys() {
    let st = make_state(1, "");
    let (server, tcp_port, _) = start_with_gateway(&st);
    let mut sock = connect(tcp_port);
    sock.write_all(&encode(FRAME_HELLO, br#"{"device_id":"ctrl-dev"}"#))
        .unwrap();
    assert_eq!(read_frame(&mut sock).kind, FRAME_HELLO_ACK);

    // AUDIO_CANCEL clears buffer & resets phase without emitting RESULT.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &tone_pcm(16_000, 100, 1)))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || st.level().phase == "录音中"));
    sock.write_all(&encode(FRAME_AUDIO_CANCEL, b"")).unwrap();
    sock.write_all(&encode(FRAME_PING, b"after-cancel")).unwrap();
    let pong = read_frame(&mut sock);
    assert_eq!(pong.kind, FRAME_PONG, "cancel must not emit RESULT");
    assert_eq!(pong.payload, b"after-cancel");
    assert!(wait_until(Duration::from_secs(2), || st.level().phase == "空闲"));

    // TEXT_ACTION rejects empty and records valid text in history.
    sock.write_all(&encode(FRAME_TEXT_ACTION, br#"{"text":"  "}"#))
        .unwrap();
    let empty_res = read_frame(&mut sock);
    assert_eq!(empty_res.kind, FRAME_RESULT);
    let ej: serde_json::Value = serde_json::from_slice(&empty_res.payload).unwrap();
    assert_eq!(ej["ok"], false);

    sock.write_all(&encode(
        FRAME_TEXT_ACTION,
        br#"{"text":"direct-text-123","enter":false}"#,
    ))
    .unwrap();
    let ok_res = read_frame(&mut sock);
    assert_eq!(ok_res.kind, FRAME_RESULT);
    let hist = st.store.list();
    assert_eq!(hist.len(), 1);
    assert_eq!(hist[0].text, "direct-text-123");
    assert_eq!(hist[0].model, "direct");

    // Extended KEY_ACTION whitelist stays alive under auto_inject = false.
    for key in ["undo", "space", "tab", "esc", "delete", "up", "down", "left", "right"] {
        let body = serde_json::json!({ "key": key, "repeat": 1 }).to_string();
        sock.write_all(&encode(FRAME_KEY_ACTION, body.as_bytes()))
            .unwrap();
    }
    sock.write_all(&encode(FRAME_PING, b"after-ext-keys")).unwrap();
    assert_eq!(read_frame(&mut sock).payload, b"after-ext-keys");

    drop(sock);
    server.stop();
}

// ------------------------------------------------ Resampling & IMA-ADPCM

#[test]
fn tcp_resamples_48k_stereo_and_decodes_ima_adpcm_before_asr() {
    let asr = CapturingAsr::start("ok-audio");
    let st = make_state(asr.port, "");
    let (server, tcp_port, _) = start_with_gateway(&st);
    let mut sock = connect(tcp_port);
    sock.write_all(&encode(FRAME_HELLO, br#"{"device_id":"hw-audio"}"#))
        .unwrap();
    assert_eq!(read_frame(&mut sock).kind, FRAME_HELLO_ACK);

    // 1. 48 kHz stereo PCM -> ASR must receive 16 kHz mono WAV.
    let pcm48 = tone_pcm(48_000, 600, 2);
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":48000,"ch":2}"#))
        .unwrap();
    for chunk in pcm48.chunks(16 * 1024) {
        sock.write_all(&encode(FRAME_AUDIO_PCM, chunk)).unwrap();
    }
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let r1: serde_json::Value = serde_json::from_slice(&read_frame(&mut sock).payload).unwrap();
    assert_eq!(r1["ok"], true, "{r1}");

    // 2. IMA-ADPCM stream mode @ 16 kHz.
    let pcm16 = tone_pcm(16_000, 600, 1);
    let mut enc = ImaAdpcmEncoder::default();
    let adpcm_stream = enc.encode_stream(&pcm16);
    sock.write_all(&encode(
        FRAME_AUDIO_START,
        br#"{"rate":16000,"ch":1,"codec":"ima_adpcm"}"#,
    ))
    .unwrap();
    for chunk in adpcm_stream.chunks(1024) {
        sock.write_all(&encode(FRAME_AUDIO_PCM, chunk)).unwrap();
    }
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let r2: serde_json::Value = serde_json::from_slice(&read_frame(&mut sock).payload).unwrap();
    assert_eq!(r2["ok"], true, "{r2}");

    // 3. IMA-ADPCM framed header mode @ 16 kHz.
    let framed = ImaAdpcmEncoder::encode_framed_packet(&pcm16);
    sock.write_all(&encode(
        FRAME_AUDIO_START,
        br#"{"rate":16000,"ch":1,"codec":"ima_adpcm","adpcm_frame_header":true}"#,
    ))
    .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &framed)).unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let r3: serde_json::Value = serde_json::from_slice(&read_frame(&mut sock).payload).unwrap();
    assert_eq!(r3["ok"], true, "{r3}");

    let wavs = asr.wavs();
    assert_eq!(wavs.len(), 3);
    for (idx, wav) in wavs.iter().enumerate() {
        let info = audio::wav_info(wav).expect("valid wav sent to ASR");
        assert_eq!(info.rate, 16_000, "wav[{idx}] must be resampled to 16 kHz");
        assert_eq!(info.channels, 1, "wav[{idx}] must be mono");
        assert_eq!(info.bits, 16, "wav[{idx}] must be 16-bit");
    }

    drop(sock);
    server.stop();
}

// ------------------------------------------------------------ HTTP REST API

#[test]
fn http_rest_api_covers_all_endpoints_and_cors() {
    let asr = CapturingAsr::start("http-asr-ok");
    let st = make_state(asr.port, "");
    let (server, _tcp_port, gw_port) = start_with_gateway(&st);

    // CORS preflight
    let (status, head, _) = http_request(gw_port, "OPTIONS", "/api/v1/text", &[], b"");
    assert_eq!(status, 204);
    assert!(head.contains("Access-Control-Allow-Origin: *"));

    // GET /api/v1/health
    let (status, health) = http_json(gw_port, "GET", "/api/v1/health", &[], b"");
    assert_eq!(status, 200);
    assert_eq!(health["ok"], true);
    assert_eq!(health["proto"], "2.1");

    // GET /api/v1/status
    let (status, st_json) = http_json(gw_port, "GET", "/api/v1/status", &[], b"");
    assert_eq!(status, 200);
    assert_eq!(st_json["gateway_port"], gw_port);
    assert!(st_json["capabilities"].is_array());

    // POST /api/v1/text
    let (status, txt_json) = http_json(
        gw_port,
        "POST",
        "/api/v1/text",
        &[("Content-Type", "application/json")],
        br#"{"text":"http-direct","enter":false}"#,
    );
    assert_eq!(status, 200);
    assert!(txt_json["summary"].as_str().unwrap_or("").contains("自动上屏已关闭"));

    // POST /api/v1/key
    let (status, key_json) = http_json(
        gw_port,
        "POST",
        "/api/v1/key",
        &[("Content-Type", "application/json")],
        br#"{"key":"tab","repeat":2}"#,
    );
    assert_eq!(status, 200);
    assert_eq!(key_json["ok"], false); // auto_inject is false

    // Bad key -> 400
    let (status, _) = http_json(
        gw_port,
        "POST",
        "/api/v1/key",
        &[("Content-Type", "application/json")],
        br#"{"key":"not_a_key"}"#,
    );
    assert_eq!(status, 400);

    // POST /api/v1/control
    let (status, ctrl_json) = http_json(
        gw_port,
        "POST",
        "/api/v1/control",
        &[("Content-Type", "application/json")],
        br#"{"op":"set_auto_enter","value":true}"#,
    );
    assert_eq!(status, 200);
    assert_eq!(ctrl_json["ok"], true);
    assert_eq!(ctrl_json["state"]["auto_enter"], true);
    // Reset back to false.
    let _ = http_json(
        gw_port,
        "POST",
        "/api/v1/control",
        &[("Content-Type", "application/json")],
        br#"{"op":"set_auto_enter","value":false}"#,
    );

    // POST /api/v1/audio (audio/wav)
    let wav = audio::pcm_to_wav(&tone_pcm(16_000, 600, 1), 16_000, 1, 16);
    let (status, aud_wav) = http_json(
        gw_port,
        "POST",
        "/api/v1/audio",
        &[("Content-Type", "audio/wav")],
        &wav,
    );
    assert_eq!(status, 200);
    assert_eq!(aud_wav["ok"], true, "{aud_wav}");
    assert_eq!(aud_wav["text"], "http-asr-ok");

    // POST /api/v1/audio (raw IMA-ADPCM)
    let mut enc = ImaAdpcmEncoder::default();
    let adpcm = enc.encode_stream(&tone_pcm(16_000, 600, 1));
    let (status, aud_adpcm) = http_json(
        gw_port,
        "POST",
        "/api/v1/audio?rate=16000&ch=1&codec=ima_adpcm",
        &[("Content-Type", "application/octet-stream")],
        &adpcm,
    );
    assert_eq!(status, 200);
    assert_eq!(aud_adpcm["ok"], true, "{aud_adpcm}");

    // 404 & 405
    let (status, _) = http_json(gw_port, "GET", "/api/v1/missing", &[], b"");
    assert_eq!(status, 404);
    let (status, _) = http_json(gw_port, "GET", "/api/v1/text", &[], b"");
    assert_eq!(status, 405);

    server.stop();
}

// ------------------------------------------------------------ WebSocket

#[test]
fn websocket_full_flow_with_fragmentation_and_binary_audio() {
    let asr = CapturingAsr::start("ws-ok");
    let st = make_state(asr.port, "");
    let (server, _tcp_port, gw_port) = start_with_gateway(&st);

    let mut ws = ws_handshake(gw_port, "/ws").expect("ws upgrade");

    // Fragmented hello JSON message.
    let hello = br#"{"type":"hello","device_id":"web-1","device_type":"web","capabilities":["state_sync"]}"#;
    ws_send_masked(&mut ws, false, 0x1, &hello[..25]);
    ws_send_masked(&mut ws, true, 0x0, &hello[25..]);
    let ack = ws_read_json(&mut ws);
    assert_eq!(ack["type"], "hello_ack");
    assert_eq!(ack["ok"], true);
    let state_msg = ws_read_json(&mut ws);
    assert_eq!(state_msg["type"], "server_state");

    // WS native ping -> pong control frame.
    ws_send_masked(&mut ws, true, 0x9, b"hb");
    let (op, pong_bytes) = ws_read_frame(&mut ws);
    assert_eq!(op, 0xA);
    assert_eq!(pong_bytes, b"hb");

    // JSON ping -> pong.
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"ping","payload":"p1"}"#);
    let pong = ws_read_json(&mut ws);
    assert_eq!(pong["type"], "pong");
    assert_eq!(pong["payload"], "p1");

    // Audio start + binary 48kHz stereo + stop -> result.
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"audio_start","rate":48000,"ch":2}"#);
    let pcm = tone_pcm(48_000, 600, 2);
    for chunk in pcm.chunks(16 * 1024) {
        ws_send_masked(&mut ws, true, 0x2, chunk);
    }
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"audio_stop"}"#);

    let result = loop {
        let m = ws_read_json(&mut ws);
        if m["type"] == "result" {
            break m;
        }
    };
    assert_eq!(result["ok"], true, "{result}");
    assert_eq!(result["text"], "ws-ok");

    // Cancel path does not produce a result.
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"audio_start","rate":16000,"ch":1}"#);
    ws_send_masked(&mut ws, true, 0x2, &tone_pcm(16_000, 100, 1));
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"audio_cancel"}"#);
    ws_send_masked(&mut ws, true, 0x1, br#"{"type":"ping","payload":"after-cancel"}"#);
    let after = loop {
        let m = ws_read_json(&mut ws);
        if m["type"] == "pong" {
            break m;
        }
        assert_ne!(m["type"], "result", "cancel must not emit result: {m}");
    };
    assert_eq!(after["payload"], "after-cancel");

    // Verify WS close handshake.
    ws_send_masked(&mut ws, true, 0x8, &[]);
    let (close_op, _) = ws_read_frame(&mut ws);
    assert_eq!(close_op, 0x8);

    // Ensure ASR got 16 kHz mono WAV.
    let wavs = asr.wavs();
    assert_eq!(wavs.len(), 1);
    let info = audio::wav_info(&wavs[0]).unwrap();
    assert_eq!(info.rate, 16_000);
    assert_eq!(info.channels, 1);

    drop(ws);
    server.stop();
}

// ------------------------------------------------------------ Auth & UDP

#[test]
fn auth_token_protects_tcp_http_ws_and_udp_reports_auth_required() {
    let st = make_state(1, "deck-secret");
    let (server, tcp_port, gw_port) = start_with_gateway(&st);

    // UDP discovery reports gateway_port & auth_required: true.
    let probe = UdpSocket::bind(("127.0.0.1", 0)).unwrap();
    probe.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
    probe.send_to(DISCOVERY_MAGIC, ("127.0.0.1", tcp_port)).unwrap();
    let mut buf = [0u8; 1024];
    let (n, _) = probe.recv_from(&mut buf).unwrap();
    let disc: serde_json::Value = serde_json::from_slice(&buf[..n]).unwrap();
    assert_eq!(disc["gateway_port"], gw_port);
    assert_eq!(disc["auth_required"], true);
    assert_eq!(disc["proto_minor"], 1);
    assert!(disc["capabilities"].is_array());

    // TCP without token -> rejected.
    let mut bad_tcp = connect(tcp_port);
    bad_tcp
        .write_all(&encode(FRAME_HELLO, br#"{"device_id":"bad","token":"wrong"}"#))
        .unwrap();
    let bad_ack: serde_json::Value = serde_json::from_slice(&read_frame(&mut bad_tcp).payload).unwrap();
    assert_eq!(bad_ack["ok"], false);
    assert_eq!(bad_ack["err"], "unauthorized");

    // TCP with valid token -> accepted.
    let mut ok_tcp = connect(tcp_port);
    ok_tcp
        .write_all(&encode(FRAME_HELLO, br#"{"device_id":"ok","token":"deck-secret"}"#))
        .unwrap();
    let ok_ack: serde_json::Value = serde_json::from_slice(&read_frame(&mut ok_tcp).payload).unwrap();
    assert_eq!(ok_ack["ok"], true);
    assert_eq!(ok_ack["auth_required"], true);

    // HTTP health stays open; status requires Bearer token.
    let (status, _) = http_json(gw_port, "GET", "/api/v1/health", &[], b"");
    assert_eq!(status, 200);
    let (status, _) = http_json(gw_port, "GET", "/api/v1/status", &[], b"");
    assert_eq!(status, 401);
    let (status, _) = http_json(
        gw_port,
        "GET",
        "/api/v1/status",
        &[("Authorization", "Bearer wrong")],
        b"",
    );
    assert_eq!(status, 401);
    let (status, _) = http_json(
        gw_port,
        "GET",
        "/api/v1/status",
        &[("Authorization", "Bearer deck-secret")],
        b"",
    );
    assert_eq!(status, 200);

    // WS requires ?token=.
    assert_eq!(ws_handshake(gw_port, "/ws").unwrap_err(), 401);
    assert_eq!(ws_handshake(gw_port, "/ws?token=wrong").unwrap_err(), 401);
    let mut ok_ws = ws_handshake(gw_port, "/ws?token=deck-secret").expect("valid ws token");
    ws_send_masked(&mut ok_ws, true, 0x8, &[]);

    drop(bad_tcp);
    drop(ok_tcp);
    drop(ok_ws);
    server.stop();
}

// ------------------------------------------------------------ Image action

#[test]
fn tcp_and_http_image_action_decode_bmp_and_reject_invalid_payloads() {
    let cfg = Config {
        auto_inject: false,
        image_paste_mode: "clipboard_only".into(),
        ..Config::default()
    };
    let st = AppState::new(cfg, EngineManager::new(1), None);
    let (server, tcp_port, gw_port) = start_with_gateway(&st);

    // 1. TCP 0x0E IMAGE_ACTION with metadata header
    let mut sock = connect(tcp_port);
    sock.write_all(&encode(FRAME_HELLO, br#"{"device_id":"img-dev"}"#))
        .unwrap();
    let ack: serde_json::Value = serde_json::from_slice(&read_frame(&mut sock).payload).unwrap();
    assert!(
        ack["capabilities"]
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v == "image_action"),
        "HELLO_ACK must advertise image_action: {ack}"
    );

    let bmp = agentdeck_ime::win::image::make_test_bmp(4, 3, 0x20, 0x60, 0xA0);
    let meta = br#"{"mime":"image/bmp","filename":"tiny.bmp"}"#;
    let mut payload = Vec::new();
    payload.extend_from_slice(&(meta.len() as u16).to_be_bytes());
    payload.extend_from_slice(meta);
    payload.extend_from_slice(&bmp);

    sock.write_all(&encode(FRAME_IMAGE_ACTION, &payload))
        .unwrap();
    let res_frame = read_frame(&mut sock);
    assert_eq!(res_frame.kind, FRAME_RESULT);
    let r: serde_json::Value = serde_json::from_slice(&res_frame.payload).unwrap();
    assert_eq!(r["ok"], true, "{r}");
    assert_eq!(r["action"], "image");
    assert_eq!(r["clipboard"], true);
    assert_eq!(r["pasted"], false);
    assert_eq!(r["width"], 4);
    assert_eq!(r["height"], 3);

    // Corrupt image bytes over TCP -> ok: false, connection stays open
    let mut bad_payload = vec![0, 0];
    bad_payload.extend_from_slice(b"not-an-image");
    sock.write_all(&encode(FRAME_IMAGE_ACTION, &bad_payload))
        .unwrap();
    let bad_r: serde_json::Value = serde_json::from_slice(&read_frame(&mut sock).payload).unwrap();
    assert_eq!(bad_r["ok"], false, "{bad_r}");
    assert_eq!(bad_r["clipboard"], false);

    // 2. HTTP POST /api/v1/image
    let (status, hj) = http_json(
        gw_port,
        "POST",
        "/api/v1/image?filename=http.bmp",
        &[("Content-Type", "image/bmp")],
        &bmp,
    );
    assert_eq!(status, 200, "{hj}");
    assert_eq!(hj["ok"], true);
    assert_eq!(hj["clipboard"], true);
    assert_eq!(hj["pasted"], false);
    assert_eq!(hj["width"], 4);
    assert_eq!(hj["height"], 3);

    // Bad MIME -> 400
    let (status, _) = http_json(
        gw_port,
        "POST",
        "/api/v1/image",
        &[("Content-Type", "image/svg+xml")],
        b"<svg/>",
    );
    assert_eq!(status, 400);

    // Corrupt bytes with valid MIME -> 400
    let (status, _) = http_json(
        gw_port,
        "POST",
        "/api/v1/image",
        &[("Content-Type", "image/png")],
        b"corrupt",
    );
    assert_eq!(status, 400);

    drop(sock);
    server.stop();
}
