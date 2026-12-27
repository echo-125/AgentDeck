//! Wire-protocol tests against a real listener: the v2 `HELLO` handshake, the
//! v1 no-handshake path, reconnect ownership, service limits, wall-clock frame
//! deadlines, concurrent writes and shutdown.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use agentdeck_ime::engine::EngineManager;
use agentdeck_ime::net::{AudioServer, ServerLimits};
use agentdeck_ime::protocol::{
    self, encode, Frame, FRAME_AUDIO_PCM, FRAME_AUDIO_START, FRAME_AUDIO_STOP, FRAME_HELLO,
    FRAME_HELLO_ACK, FRAME_KEY_ACTION, FRAME_PING, FRAME_PONG, FRAME_RESULT,
};
use agentdeck_ime::state::{AppState, ConnectionId};

fn state() -> Arc<AppState> {
    state_with_engine(1)
}

fn state_with_engine(asr_port: u16) -> Arc<AppState> {
    let cfg = agentdeck_ime::config::Config {
        auto_inject: false,
        ..Default::default()
    };
    AppState::new(cfg, EngineManager::new(asr_port), None)
}

fn start_server(st: &Arc<AppState>, limits: ServerLimits) -> AudioServer {
    AudioServer::try_start_with(st.clone(), 0, limits).expect("server should start")
}

fn connect(port: u16) -> TcpStream {
    for _ in 0..80 {
        if let Ok(s) = TcpStream::connect(("127.0.0.1", port)) {
            s.set_read_timeout(Some(Duration::from_secs(5))).ok();
            s.set_write_timeout(Some(Duration::from_secs(5))).ok();
            s.set_nodelay(true).ok();
            return s;
        }
        thread::sleep(Duration::from_millis(25));
    }
    panic!("listener never came up on port {port}");
}

fn read_frame(stream: &mut TcpStream) -> Frame {
    protocol::read_frame(stream)
        .expect("read frame")
        .expect("stream ended")
}

fn read_json_frame(stream: &mut TcpStream, kind: u8) -> serde_json::Value {
    let frame = read_frame(stream);
    assert_eq!(
        frame.kind, kind,
        "expected frame kind {kind}, got {}",
        frame.kind
    );
    serde_json::from_slice(&frame.payload).expect("json payload")
}

fn read_result(stream: &mut TcpStream) -> serde_json::Value {
    loop {
        let frame = read_frame(stream);
        match frame.kind {
            FRAME_RESULT => {
                return serde_json::from_slice(&frame.payload).expect("result json");
            }
            FRAME_PONG => continue,
            other => panic!("unexpected frame kind {other} while waiting for RESULT"),
        }
    }
}

fn handshake(stream: &mut TcpStream, hello: &serde_json::Value) -> serde_json::Value {
    stream
        .write_all(&encode(FRAME_HELLO, hello.to_string().as_bytes()))
        .unwrap();
    read_json_frame(stream, FRAME_HELLO_ACK)
}

fn send_utterance(stream: &mut TcpStream, pcm: &[u8]) {
    stream
        .write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    stream.write_all(&encode(FRAME_AUDIO_PCM, pcm)).unwrap();
    stream.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
}

/// 16 kHz mono tone that passes the silence gate.
fn tone_pcm(samples: usize) -> Vec<u8> {
    let mut pcm = Vec::with_capacity(samples * 2);
    for i in 0..samples {
        let phase = i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 16_000.0;
        let v = (phase.sin() * 0.5 * 32767.0) as i16;
        pcm.extend_from_slice(&v.to_le_bytes());
    }
    pcm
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

fn wait_for_device(st: &AppState, id: &str) -> bool {
    wait_until(Duration::from_secs(3), || {
        st.device_snapshot()
            .sessions
            .iter()
            .any(|d| d.device_id == id)
    })
}

fn session_of(st: &AppState, id: &str) -> Option<agentdeck_ime::state::DeviceSession> {
    st.device_snapshot()
        .sessions
        .into_iter()
        .find(|d| d.device_id == id)
}

/// Fake `whisper-server` HTTP endpoint used to observe ASR concurrency and to
/// control the transcript (including the empty-text case).
struct FakeAsr {
    port: u16,
    running: Arc<AtomicBool>,
    active: Arc<AtomicUsize>,
    peak: Arc<AtomicUsize>,
    requests: Arc<AtomicUsize>,
    accept: Option<JoinHandle<()>>,
}

impl FakeAsr {
    fn start(delay_ms: u64, text: &str) -> Self {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fake asr");
        let port = listener.local_addr().unwrap().port();
        listener.set_nonblocking(true).unwrap();
        let running = Arc::new(AtomicBool::new(true));
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let requests = Arc::new(AtomicUsize::new(0));
        let accept_running = running.clone();
        let accept_active = active.clone();
        let accept_peak = peak.clone();
        let accept_requests = requests.clone();
        let text = text.to_string();
        let accept = thread::spawn(move || {
            while accept_running.load(Ordering::Acquire) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let active = accept_active.clone();
                        let peak = accept_peak.clone();
                        let requests = accept_requests.clone();
                        let text = text.clone();
                        thread::spawn(move || {
                            handle_fake_asr(stream, delay_ms, &text, &active, &peak, &requests)
                        });
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        });
        FakeAsr {
            port,
            running,
            active,
            peak,
            requests,
            accept: Some(accept),
        }
    }

    fn peak(&self) -> usize {
        self.peak.load(Ordering::Acquire)
    }

    fn active(&self) -> usize {
        self.active.load(Ordering::Acquire)
    }

    fn requests(&self) -> usize {
        self.requests.load(Ordering::Acquire)
    }
}

impl Drop for FakeAsr {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Release);
        if let Some(handle) = self.accept.take() {
            let _ = handle.join();
        }
    }
}

fn handle_fake_asr(
    mut stream: TcpStream,
    delay_ms: u64,
    text: &str,
    active: &AtomicUsize,
    peak: &AtomicUsize,
    requests: &AtomicUsize,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(800)));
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
                        let length = head
                            .lines()
                            .find_map(|line| {
                                let (name, value) = line.split_once(':')?;
                                if name.eq_ignore_ascii_case("content-length") {
                                    value.trim().parse::<usize>().ok()
                                } else {
                                    None
                                }
                            })
                            .unwrap_or(0);
                        expected = Some(pos + 4 + length);
                    }
                }
                if expected.is_some_and(|total| buf.len() >= total) {
                    break;
                }
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                break;
            }
            Err(_) => break,
        }
    }

    let current = active.fetch_add(1, Ordering::AcqRel) + 1;
    peak.fetch_max(current, Ordering::AcqRel);
    requests.fetch_add(1, Ordering::AcqRel);
    thread::sleep(Duration::from_millis(delay_ms));

    let body = serde_json::json!({ "text": text }).to_string();
    let response = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
        body.len(),
        body
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
    active.fetch_sub(1, Ordering::AcqRel);
}

// ---------------------------------------------------------------- handshake

#[test]
fn a_v2_client_handshakes_and_is_acknowledged() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let hello = serde_json::json!({
        "device_id": "iphone4s-test",
        "device_name": "iPhone 4s",
        "platform": "ios6",
        "trigger_mode": "hold",
        "sample_rate": 16000,
        "channels": 1,
        "proto": 2,
        "app_version": "1.0.0",
    });
    let ack = handshake(&mut sock, &hello);
    assert_eq!(ack["ok"], true, "a HELLO must always be accepted");
    assert_eq!(ack["session"], "iphone4s-test");
    assert_eq!(ack["proto"], 2);

    assert!(wait_for_device(&st, "iphone4s-test"));
    let d = session_of(&st, "iphone4s-test").unwrap();
    assert_eq!(d.device_name, "iPhone 4s");
    assert_eq!(d.platform, "ios6");
    assert_eq!(d.trigger_mode, "hold");
    assert!(d.handshaked);
    assert!(d.detail.contains("proto2"), "detail={}", d.detail);

    drop(sock);
    server.stop();
}

#[test]
fn a_v1_client_that_never_handshakes_still_gets_through() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    // v1 behaviour: straight into audio, no HELLO at all.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &[0u8; 640]))
        .unwrap();

    assert!(
        wait_until(Duration::from_secs(3), || !st
            .device_snapshot()
            .sessions
            .is_empty()),
        "a v1 client must appear in the device table"
    );
    let snap = st.device_snapshot();
    let d = &snap.sessions[0];
    assert!(!d.handshaked, "no HELLO means v1-compatible mode");
    assert_eq!(d.remote, "127.0.0.1");
    assert!(
        d.device_id.starts_with("anon-127.0.0.1-"),
        "id={}",
        d.device_id
    );
    assert!(d.recording);

    drop(sock);
    server.stop();
}

#[test]
fn ping_is_answered_with_a_matching_pong() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({}));
    assert_eq!(ack["ok"], true);

    sock.write_all(&encode(FRAME_PING, b"abc")).unwrap();
    let pong = read_frame(&mut sock);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"abc", "PONG must echo the PING payload");

    // Unknown frame types are ignored without dropping the connection.
    sock.write_all(&encode(0x7f, b"future")).unwrap();
    sock.write_all(&encode(FRAME_PING, b"still-here")).unwrap();
    let pong = read_frame(&mut sock);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"still-here");

    drop(sock);
    server.stop();
}

#[test]
fn two_devices_are_tracked_concurrently() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut a = connect(port);
    let _ = handshake(
        &mut a,
        &serde_json::json!({"device_id":"dev-a","device_name":"Phone A","platform":"ios6"}),
    );

    let mut b = connect(port);
    let _ = handshake(
        &mut b,
        &serde_json::json!({"device_id":"dev-b","device_name":"ESP32","platform":"esp32"}),
    );

    assert!(wait_for_device(&st, "dev-a"));
    assert!(wait_for_device(&st, "dev-b"));
    assert_eq!(st.device_snapshot().sessions.len(), 2);

    drop(a);
    drop(b);
    server.stop();
}

#[test]
fn v1_clients_from_the_same_ip_get_distinct_connection_ids_and_sessions() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut a = connect(port);
    a.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    a.write_all(&encode(FRAME_PING, b"a")).unwrap();
    assert_eq!(read_frame(&mut a).payload, b"a");

    let mut b = connect(port);
    b.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    b.write_all(&encode(FRAME_PING, b"b")).unwrap();
    assert_eq!(read_frame(&mut b).payload, b"b");

    assert!(wait_until(Duration::from_secs(3), || st
        .device_snapshot()
        .sessions
        .len()
        == 2));
    let snap = st.device_snapshot();
    let ids: Vec<&str> = snap.sessions.iter().map(|d| d.device_id.as_str()).collect();
    assert_ne!(ids[0], ids[1], "same-IP clients must not share an anon id");
    assert!(ids.iter().all(|id| id.starts_with("anon-127.0.0.1-")));
    let conns: Vec<ConnectionId> = snap.sessions.iter().map(|d| d.connection_id).collect();
    assert_ne!(conns[0], conns[1]);
    assert_eq!(snap.recording, 2);

    drop(a);
    drop(b);
    server.stop();
}

// ----------------------------------------------------- reconnect / ownership

#[test]
fn a_reconnect_with_the_same_id_kicks_the_old_connection_and_keeps_the_new_slot() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut first = connect(port);
    let ack = handshake(
        &mut first,
        &serde_json::json!({"device_id":"dev-x","device_name":"Phone X","platform":"ios6"}),
    );
    assert_eq!(ack["session"], "dev-x");
    assert!(wait_for_device(&st, "dev-x"));
    let first_conn = session_of(&st, "dev-x").unwrap().connection_id;

    let mut second = connect(port);
    let ack = handshake(
        &mut second,
        &serde_json::json!({"device_id":"dev-x","device_name":"Phone X2","platform":"ios6"}),
    );
    assert_eq!(ack["session"], "dev-x");

    assert!(
        wait_until(Duration::from_secs(3), || {
            let snap = st.device_snapshot();
            snap.sessions.len() == 1
                && snap.sessions[0].device_id == "dev-x"
                && snap.sessions[0].connection_id != first_conn
        }),
        "the new connection must own the single slot"
    );
    let new_conn = session_of(&st, "dev-x").unwrap().connection_id;
    assert_ne!(new_conn, first_conn);
    assert_eq!(session_of(&st, "dev-x").unwrap().device_name, "Phone X2");

    // The old socket must have been closed by the server.
    first
        .set_read_timeout(Some(Duration::from_secs(1)))
        .unwrap();
    let old = protocol::read_frame(&mut first);
    assert!(
        !matches!(old, Ok(Some(_))),
        "kicked connection must not receive more frames: {old:?}"
    );

    // Give the old connection thread time to run its cleanup path; it must not
    // delete or mutate the new slot.
    thread::sleep(Duration::from_millis(250));
    let snap = st.device_snapshot();
    assert_eq!(snap.sessions.len(), 1, "old cleanup deleted the new slot");
    assert_eq!(snap.sessions[0].connection_id, new_conn);
    assert_eq!(snap.sessions[0].device_name, "Phone X2");
    assert!(!snap.sessions[0].recording);

    // The new connection is fully functional.
    second.write_all(&encode(FRAME_PING, b"alive")).unwrap();
    let pong = read_frame(&mut second);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"alive");

    drop(second);
    server.stop();
}

// -------------------------------------------------------- protocol state

#[test]
fn empty_stops_and_invalid_sequences_return_result_errors_and_never_count() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"state-machine"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "state-machine"));

    // PCM before any AUDIO_START is dropped and reported once.
    sock.write_all(&encode(FRAME_AUDIO_PCM, &[1, 2, 3, 4]))
        .unwrap();
    let r = read_result(&mut sock);
    assert_eq!(r["ok"], false);
    assert!(!r["err"].as_str().unwrap_or("").is_empty(), "{r}");
    assert_eq!(r["text"], "");

    // STOP while idle: error RESULT, no utterance counted.
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let r = read_result(&mut sock);
    assert_eq!(r["ok"], false);
    assert!(!r["err"].as_str().unwrap_or("").is_empty(), "{r}");
    assert_eq!(session_of(&st, "state-machine").unwrap().utterances, 0);

    // Spec §4: a repeated AUDIO_START drops the old unsubmitted buffer and
    // restarts counting without emitting an extra error RESULT. An empty STOP
    // afterwards returns one error RESULT and still does not count.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &[0u8; 640]))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();

    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let empty = read_result(&mut sock);
    assert_eq!(empty["ok"], false);
    assert_eq!(empty["text"], "");
    assert_eq!(empty["ms"], 0);
    assert!(
        empty["err"].as_str().unwrap_or("").contains("为空"),
        "expected empty STOP error after repeated START reset buffer: {empty}"
    );
    thread::sleep(Duration::from_millis(80));
    let d = session_of(&st, "state-machine").unwrap();
    assert!(!d.recording);
    assert_eq!(d.utterances, 0, "empty STOP must not be counted");

    // A real (silent) utterance gets its RESULT and counts exactly once.
    send_utterance(&mut sock, &vec![0u8; 16_000]);
    let silent = read_result(&mut sock);
    assert_eq!(silent["ok"], false);
    assert!(
        silent["err"].as_str().unwrap_or("").contains("静音"),
        "{silent}"
    );
    assert!(
        wait_until(Duration::from_secs(2), || {
            session_of(&st, "state-machine").map(|d| d.utterances) == Some(1)
        }),
        "valid STOP should count one utterance"
    );
    assert!(!session_of(&st, "state-machine").unwrap().recording);

    // Another stray STOP must not bump the counter again.
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let stray = read_result(&mut sock);
    assert_eq!(stray["ok"], false);
    assert!(!stray["err"].as_str().unwrap_or("").is_empty(), "{stray}");
    thread::sleep(Duration::from_millis(80));
    assert_eq!(session_of(&st, "state-machine").unwrap().utterances, 1);

    drop(sock);
    server.stop();
}

#[test]
fn late_hello_upgrades_identity_without_resetting_an_active_recording() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    // v1-style start of a recording before any handshake.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 8_000]))
        .unwrap();
    assert!(wait_until(Duration::from_secs(3), || {
        let snap = st.device_snapshot();
        snap.sessions.len() == 1 && snap.sessions[0].recording && !snap.sessions[0].handshaked
    }));
    let anon = st.device_snapshot().sessions[0].clone();
    assert!(anon.device_id.starts_with("anon-127.0.0.1-"));

    // Late HELLO arrives mid-recording: it must upgrade identity/mode while
    // keeping the PCM buffer, audio params and recording flag intact.
    let ack = handshake(
        &mut sock,
        &serde_json::json!({
            "device_id": "late-dev",
            "device_name": "Late Phone",
            "platform": "ios6",
            "proto": 2,
            "app_version": "1.0",
        }),
    );
    assert_eq!(ack["ok"], true);
    assert_eq!(ack["session"], "late-dev");
    assert!(wait_until(Duration::from_secs(3), || {
        let snap = st.device_snapshot();
        snap.sessions.len() == 1
            && snap.sessions[0].device_id == "late-dev"
            && snap.sessions[0].handshaked
            && snap.sessions[0].recording
    }));
    let upgraded = session_of(&st, "late-dev").unwrap();
    assert_eq!(upgraded.device_name, "Late Phone");
    assert_eq!(upgraded.connection_id, anon.connection_id);
    assert!(
        session_of(&st, &anon.device_id).is_none(),
        "old anon slot must be gone"
    );

    // The rest of the recording still reaches ASR (a zero RMS buffer means the
    // pipeline reports silence; an empty buffer would have been rejected).
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 8_000]))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let result = read_result(&mut sock);
    assert_eq!(result["ok"], false);
    assert!(
        result["err"].as_str().unwrap_or("").contains("静音"),
        "buffered audio before the late HELLO was lost: {result}"
    );
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "late-dev").map(|d| d.utterances) == Some(1)
    }));

    // A re-handshake with the same device_id during a new recording must also
    // not reset the recording state.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 16_000]))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "late-dev").is_some_and(|d| d.recording)
    }));
    let ack = handshake(
        &mut sock,
        &serde_json::json!({"device_id":"late-dev","device_name":"Late Phone 2","platform":"ios6"}),
    );
    assert_eq!(ack["ok"], true);
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "late-dev")
            .is_some_and(|d| d.recording && d.device_name == "Late Phone 2" && d.utterances == 1)
    }));
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let result = read_result(&mut sock);
    assert!(
        result["err"].as_str().unwrap_or("").contains("静音"),
        "{result}"
    );
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "late-dev").map(|d| d.utterances) == Some(2)
    }));

    drop(sock);
    server.stop();
}

// --------------------------------------------------------------- limits

#[test]
fn oversized_hello_is_rejected_with_an_error_ack_and_compat_mode_continues() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    // One byte over the whole-frame 4 KiB cap (5-byte header included).
    let base = r#"{"device_id":"big","pad":""}"#;
    let pad = 4092 - base.len();
    let oversized = format!(r#"{{"device_id":"big","pad":"{}"}}"#, "a".repeat(pad));
    assert_eq!(oversized.len(), 4092);

    let mut too_big = connect(port);
    too_big
        .write_all(&encode(FRAME_HELLO, oversized.as_bytes()))
        .unwrap();
    let ack = read_json_frame(&mut too_big, FRAME_HELLO_ACK);
    assert_eq!(ack["ok"], false, "{ack}");
    assert!(!ack["err"].as_str().unwrap_or("").is_empty(), "{ack}");

    // The connection stays usable in v1-compatible (anonymous) mode.
    too_big.write_all(&encode(FRAME_PING, b"compat")).unwrap();
    let pong = read_frame(&mut too_big);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"compat");

    assert!(wait_until(Duration::from_secs(2), || st
        .device_snapshot()
        .sessions
        .len()
        == 1));
    let compat = st.device_snapshot().sessions[0].clone();
    assert!(!compat.handshaked, "oversized HELLO must not handshake");
    assert!(compat.device_id.starts_with("anon-127.0.0.1-"));
    assert_ne!(compat.device_id, "big");

    // Exactly at the 4 KiB whole-frame boundary is accepted.
    let base = r#"{"device_id":"edge","pad":""}"#;
    let pad = 4091 - base.len();
    let exact = format!(r#"{{"device_id":"edge","pad":"{}"}}"#, "a".repeat(pad));
    assert_eq!(exact.len() + 5, 4096);

    let mut boundary = connect(port);
    boundary
        .write_all(&encode(FRAME_HELLO, exact.as_bytes()))
        .unwrap();
    let ack = read_json_frame(&mut boundary, FRAME_HELLO_ACK);
    assert_eq!(ack["ok"], true, "{ack}");
    assert_eq!(ack["session"], "edge");
    assert!(wait_for_device(&st, "edge"));
    assert!(session_of(&st, "edge").unwrap().handshaked);

    drop(too_big);
    drop(boundary);
    server.stop();
}

#[test]
fn pcm_longer_than_60_seconds_is_rejected_and_the_connection_recovers() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"too-long"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "too-long"));

    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    // 16 kHz mono 16-bit = 32 000 B/s, so 60 s is 1 920 000 bytes.
    for _ in 0..29 {
        sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 64 * 1024]))
            .unwrap();
    }
    // 29 * 64 KiB = 1 900 544 bytes (legal). This frame pushes it over 60 s.
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 20_000]))
        .unwrap();
    // Spec §4: trailing PCM after overflow is discarded and reported once on STOP.
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 1024]))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();

    let over = read_result(&mut sock);
    assert_eq!(over["ok"], false, "{over}");
    assert_eq!(over["text"], "");
    assert!(
        over["err"].as_str().unwrap_or("").contains("60"),
        "expected the 60 s limit to be reported: {over}"
    );
    let d = session_of(&st, "too-long").unwrap();
    assert!(!d.recording, "overflow must reset the utterance state");
    assert_eq!(d.utterances, 0, "rejected audio must not count");

    // After the reset a new, in-budget utterance works normally.
    send_utterance(&mut sock, &vec![0u8; 16_000]);
    let silent = read_result(&mut sock);
    assert_eq!(silent["ok"], false);
    assert!(
        silent["err"].as_str().unwrap_or("").contains("静音"),
        "{silent}"
    );
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "too-long").map(|d| d.utterances) == Some(1)
    }));

    drop(sock);
    server.stop();
}

#[test]
fn connection_limit_is_32_and_frees_a_slot_after_disconnect() {
    let st = state();
    let limits = ServerLimits::default();
    assert_eq!(limits.max_connections, 32);
    let server = start_server(&st, limits);
    let port = server.port();

    let mut clients = Vec::new();
    for i in 0..32 {
        let mut sock = connect(port);
        let ack = handshake(
            &mut sock,
            &serde_json::json!({"device_id": format!("cap-{i:02}"), "device_name": format!("Phone {i}")}),
        );
        assert_eq!(ack["ok"], true, "client {i} must be accepted: {ack}");
        clients.push(sock);
    }
    assert!(wait_until(Duration::from_secs(3), || st
        .device_snapshot()
        .sessions
        .len()
        == 32));
    assert_eq!(server.active_connections(), 32);

    // The 33rd connection is accepted by the TCP backlog and then closed
    // immediately without being registered or acknowledged.
    let mut extra = connect(port);
    extra
        .write_all(&encode(
            FRAME_HELLO,
            br#"{"device_id":"cap-extra","device_name":"Over Limit"}"#,
        ))
        .unwrap_or(());
    extra
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    let extra_reply = protocol::read_frame(&mut extra);
    assert!(
        !matches!(extra_reply, Ok(Some(ref f)) if f.kind == FRAME_HELLO_ACK),
        "33rd connection must not be acknowledged: {extra_reply:?}"
    );
    thread::sleep(Duration::from_millis(200));
    assert_eq!(st.device_snapshot().sessions.len(), 32);
    assert!(session_of(&st, "cap-extra").is_none());
    assert_eq!(server.active_connections(), 32);

    // Dropping one client frees its slot for a new connection.
    drop(clients.pop());
    assert!(
        wait_until(Duration::from_secs(3), || {
            server.active_connections() < 32 && st.device_snapshot().sessions.len() < 32
        }),
        "slot was not freed after disconnect"
    );
    let mut replacement = connect(port);
    let ack = handshake(
        &mut replacement,
        &serde_json::json!({"device_id":"cap-new","device_name":"Replacement"}),
    );
    assert_eq!(ack["ok"], true, "{ack}");
    assert!(wait_for_device(&st, "cap-new"));
    assert_eq!(st.device_snapshot().sessions.len(), 32);

    drop(replacement);
    drop(clients);
    drop(extra);
    server.stop();
}

// ------------------------------------------------------------- deadlines

#[test]
fn silent_first_frame_is_closed_after_the_default_three_seconds() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    assert!(wait_until(Duration::from_secs(2), || {
        server.active_connections() == 1
    }));
    let started = Instant::now();
    assert!(
        wait_until(Duration::from_secs(6), || {
            server.active_connections() == 0
        }),
        "silent connection was never closed"
    );
    let elapsed = started.elapsed();
    assert!(
        elapsed >= Duration::from_millis(2500),
        "closed too early: {elapsed:?}"
    );
    assert!(
        elapsed < Duration::from_secs(5),
        "3 s first-frame deadline took too long: {elapsed:?}"
    );
    sock.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let tail = protocol::read_frame(&mut sock);
    assert!(!matches!(tail, Ok(Some(_))), "unexpected frame: {tail:?}");

    drop(sock);
    server.stop();
}

#[test]
fn slow_dribbled_first_frame_cannot_extend_the_first_frame_budget() {
    let st = state();
    let limits = ServerLimits {
        first_frame_timeout: Duration::from_millis(300),
        frame_timeout: Duration::from_secs(2),
        idle_timeout: Duration::from_secs(2),
        ..ServerLimits::default()
    };
    let server = start_server(&st, limits);
    let port = server.port();

    let mut sock = connect(port);
    assert!(wait_until(Duration::from_secs(2), || {
        server.active_connections() == 1
    }));
    let hello = encode(
        FRAME_HELLO,
        br#"{"device_id":"dribble-first","device_name":"Slow","platform":"ios6"}"#,
    );
    let bytes = hello.clone();
    let writer = thread::spawn(move || {
        for b in bytes {
            if sock.write_all(&[b]).is_err() {
                break;
            }
            thread::sleep(Duration::from_millis(80));
        }
    });

    let started = Instant::now();
    assert!(
        wait_until(Duration::from_secs(3), || {
            server.active_connections() == 0
        }),
        "dribbled first frame bypassed the 3 s budget"
    );
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_millis(1800),
        "took {elapsed:?}; each byte arrived within the per-read timeout but the whole frame was over budget"
    );
    assert!(
        st.device_snapshot().sessions.is_empty(),
        "rejected handshake must not register a device"
    );
    let _ = writer.join();
    server.stop();
}

#[test]
fn slow_frame_after_start_is_cut_off_by_the_frame_total_deadline() {
    let st = state();
    let limits = ServerLimits {
        first_frame_timeout: Duration::from_secs(2),
        frame_timeout: Duration::from_millis(250),
        idle_timeout: Duration::from_secs(2),
        ..ServerLimits::default()
    };
    let server = start_server(&st, limits);
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"dribble-frame"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "dribble-frame"));

    let ping = encode(FRAME_PING, &[9u8; 16]);
    let mut writer = sock.try_clone().unwrap();
    let writer = thread::spawn(move || {
        for b in ping {
            if writer.write_all(&[b]).is_err() {
                break;
            }
            thread::sleep(Duration::from_millis(60));
        }
    });

    let started = Instant::now();
    assert!(
        wait_until(Duration::from_secs(3), || {
            server.active_connections() == 0
        }),
        "dribbled frame bypassed the per-frame total deadline"
    );
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_millis(1500),
        "frame deadline was extended: {elapsed:?}"
    );
    sock.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let reply = protocol::read_frame(&mut sock);
    assert!(
        !matches!(reply, Ok(Some(ref f)) if f.kind == FRAME_PONG),
        "incomplete slow PING must not get a PONG: {reply:?}"
    );
    let _ = writer.join();
    drop(sock);
    server.stop();
}

#[test]
fn idle_connection_is_closed_after_the_idle_budget() {
    let st = state();
    let limits = ServerLimits {
        first_frame_timeout: Duration::from_secs(2),
        frame_timeout: Duration::from_secs(2),
        idle_timeout: Duration::from_millis(300),
        ..ServerLimits::default()
    };
    let server = start_server(&st, limits);
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"idle-dev"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "idle-dev"));
    let started = Instant::now();
    assert!(
        wait_until(Duration::from_secs(3), || {
            server.active_connections() == 0
        }),
        "idle connection was never closed"
    );
    let elapsed = started.elapsed();
    assert!(
        elapsed >= Duration::from_millis(250),
        "closed before the idle budget: {elapsed:?}"
    );
    assert!(
        elapsed < Duration::from_millis(1800),
        "idle budget took too long: {elapsed:?}"
    );
    assert!(
        wait_until(Duration::from_secs(2), || st
            .device_snapshot()
            .sessions
            .is_empty()),
        "idle disconnect must clear its device slot"
    );
    sock.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let tail = protocol::read_frame(&mut sock);
    assert!(!matches!(tail, Ok(Some(_))), "unexpected frame: {tail:?}");

    drop(sock);
    server.stop();
}

#[test]
fn defaults_match_the_documented_limits() {
    let limits = ServerLimits::default();
    assert_eq!(limits.max_connections, 32);
    assert_eq!(limits.asr_workers, 2);
    assert_eq!(limits.first_frame_timeout, Duration::from_secs(3));
    assert_eq!(limits.frame_timeout, Duration::from_secs(15));
    assert_eq!(limits.idle_timeout, Duration::from_secs(120));
    assert_eq!(limits.max_pcm_bytes, 16 * 1024 * 1024);
    assert_eq!(limits.max_pcm_duration, Duration::from_secs(60));
    assert_eq!(limits.max_hello_frame_bytes, 4096);
}

// -------------------------------------------------------- concurrent writes

#[test]
fn concurrent_pong_and_result_writes_never_interleave_frames() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"concurrent"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "concurrent"));

    const PINGS: usize = 12;
    const UTTERANCES: usize = 6;
    const PING_PAYLOAD: usize = 128 * 1024;

    let mut reader_sock = sock.try_clone().unwrap();
    reader_sock
        .set_read_timeout(Some(Duration::from_secs(8)))
        .unwrap();
    #[derive(Default)]
    struct Collected {
        pongs: Vec<Vec<u8>>,
        results: Vec<Vec<u8>>,
    }
    let collected: Arc<Mutex<Collected>> = Arc::new(Mutex::new(Collected::default()));
    let reader_collected = collected.clone();
    let reader = thread::spawn(move || loop {
        {
            let guard = reader_collected.lock().unwrap();
            if guard.pongs.len() >= PINGS && guard.results.len() >= UTTERANCES {
                break;
            }
        }
        match protocol::read_frame(&mut reader_sock) {
            Ok(Some(frame)) if frame.kind == FRAME_PONG => {
                reader_collected.lock().unwrap().pongs.push(frame.payload);
            }
            Ok(Some(frame)) if frame.kind == FRAME_RESULT => {
                reader_collected.lock().unwrap().results.push(frame.payload);
            }
            Ok(Some(frame)) => panic!("unexpected frame kind {}", frame.kind),
            Ok(None) => break,
            Err(e) => panic!("corrupt or interleaved frame on the wire: {e}"),
        }
    });

    let mut sent: Vec<Vec<u8>> = Vec::new();
    for round in 0..UTTERANCES {
        for slot in 0..2 {
            let seq = round * 2 + slot;
            let mut payload = vec![(seq as u8).wrapping_mul(17).wrapping_add(3); PING_PAYLOAD];
            payload[..8].copy_from_slice(&(seq as u64).to_be_bytes());
            sock.write_all(&encode(FRAME_PING, &payload)).unwrap();
            sent.push(payload);
        }
        // Triggers an ASR-worker RESULT while the reader thread is still
        // writing the large PONGs above.
        send_utterance(&mut sock, &vec![0u8; 16_000]);
        // Wait for this utterance's RESULT before starting the next one: the
        // server allows only one ASR job in flight per connection. PONGs keep
        // flowing from the reader thread in the meantime.
        let deadline = Instant::now() + Duration::from_secs(8);
        loop {
            let results_so_far = collected.lock().unwrap().results.len();
            if results_so_far > round {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "timed out waiting for RESULT of utterance {round}"
            );
            thread::sleep(Duration::from_millis(5));
        }
        // in_flight is cleared before RESULT is sent, so the next utterance
        // can start immediately without sleeping.
    }

    reader.join().expect("reader thread must not panic");
    let guard = collected.lock().unwrap();
    let pongs = &guard.pongs;
    let results = &guard.results;
    assert_eq!(pongs.len(), PINGS, "missing PONG frames");
    assert_eq!(results.len(), UTTERANCES, "missing RESULT frames");

    let mut seen = vec![false; PINGS];
    for pong in pongs {
        let seq = u64::from_be_bytes(pong[..8].try_into().unwrap()) as usize;
        assert!(seq < PINGS, "bad sequence {seq}");
        assert!(!seen[seq], "duplicate PONG for {seq}");
        seen[seq] = true;
        assert_eq!(
            pong, &sent[seq],
            "PONG payload for {seq} was corrupted or interleaved with another frame"
        );
    }
    assert!(seen.into_iter().all(|v| v));

    for raw in results {
        let body: serde_json::Value = serde_json::from_slice(raw).expect("RESULT json");
        assert_eq!(body["ok"], false, "{body}");
        assert_eq!(body["text"], "");
        assert!(
            body["err"].as_str().unwrap_or("").contains("静音"),
            "{body}"
        );
    }

    let _ = st;
    drop(sock);
    server.stop();
}

#[test]
fn stalled_reader_hits_the_bounded_write_queue_and_the_connection_is_dropped() {
    let st = state();
    let limits = ServerLimits {
        write_queue_frames: 4,
        write_queue_bytes: 200 * 1024,
        ..ServerLimits::default()
    };
    let server = start_server(&st, limits);
    let port = server.port();

    let mut stalled = connect(port);
    stalled
        .set_write_timeout(Some(Duration::from_millis(500)))
        .unwrap();
    let ack = handshake(&mut stalled, &serde_json::json!({"device_id":"stalled"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "stalled"));

    // Never read the replies: the writer blocks on the socket, the queue fills
    // and the server must drop this connection instead of buffering forever.
    let payload = vec![0x5au8; 64 * 1024];
    for _ in 0..48 {
        if stalled.write_all(&encode(FRAME_PING, &payload)).is_err() {
            break;
        }
    }
    assert!(
        wait_until(Duration::from_secs(5), || {
            server.active_connections() == 0 && session_of(&st, "stalled").is_none()
        }),
        "slow reader should have hit the bounded queue and been disconnected"
    );
    assert!(
        server.is_running(),
        "server must survive one stalled client"
    );

    // A fresh client still works.
    let mut healthy = connect(port);
    let ack = handshake(&mut healthy, &serde_json::json!({"device_id":"healthy"}));
    assert_eq!(ack["ok"], true);
    healthy.write_all(&encode(FRAME_PING, b"ok")).unwrap();
    let pong = read_frame(&mut healthy);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"ok");

    drop(stalled);
    drop(healthy);
    server.stop();
}

// --------------------------------------------------------------------- ASR

#[test]
fn asr_runs_at_most_two_jobs_concurrently_across_connections() {
    let fake = FakeAsr::start(400, "transcript-42");
    let st = state_with_engine(fake.port);
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut clients = Vec::new();
    for i in 0..3 {
        let mut sock = connect(port);
        let ack = handshake(
            &mut sock,
            &serde_json::json!({"device_id": format!("asr-{i}"), "device_name": format!("Phone {i}")}),
        );
        assert_eq!(ack["ok"], true);
        clients.push(sock);
    }
    let tone = tone_pcm(12_800); // 0.8 s, passes the silence gate
    for sock in clients.iter_mut() {
        send_utterance(sock, &tone);
    }
    for (i, sock) in clients.iter_mut().enumerate() {
        let result = read_result(sock);
        assert_eq!(result["ok"], true, "client {i}: {result}");
        assert!(
            result["text"].as_str().unwrap_or("").contains("transcript"),
            "client {i}: {result}"
        );
        assert_eq!(result["err"], "");
        assert!(result["ms"].is_number());
    }
    assert_eq!(fake.requests(), 3);
    assert!(
        fake.peak() <= 2,
        "fake ASR saw {} concurrent requests, limit is 2",
        fake.peak()
    );
    assert_eq!(fake.peak(), 2, "two workers should overlap on three jobs");
    assert!(server.peak_asr() <= 2, "peak_asr={}", server.peak_asr());
    assert_eq!(server.peak_asr(), 2);
    assert!(
        wait_until(Duration::from_secs(2), || {
            server.active_asr() == 0 && fake.active() == 0
        }),
        "ASR jobs should be finished"
    );

    for sock in &mut clients {
        let _ = sock.write_all(&encode(FRAME_PING, b"done"));
        assert_eq!(read_frame(sock).payload, b"done");
    }
    drop(clients);
    server.stop();
}

#[test]
fn a_connection_has_at_most_one_asr_job_in_flight() {
    let fake = FakeAsr::start(500, "first-result");
    let st = state_with_engine(fake.port);
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"one-in-flight"}));
    assert_eq!(ack["ok"], true);
    assert!(wait_for_device(&st, "one-in-flight"));

    let tone = tone_pcm(12_800);
    // First utterance enters ASR. Immediately start a second one while the
    // first is still running.
    send_utterance(&mut sock, &tone);
    send_utterance(&mut sock, &tone);

    let busy = read_result(&mut sock);
    assert_eq!(busy["ok"], false, "{busy}");
    assert_eq!(busy["text"], "");
    assert_eq!(busy["ms"], 0);
    assert!(
        busy["err"].as_str().unwrap_or("").contains("仍在识别"),
        "expected a busy error for the second in-flight utterance: {busy}"
    );

    let first = read_result(&mut sock);
    assert_eq!(first["ok"], true, "{first}");
    assert!(
        first["text"]
            .as_str()
            .unwrap_or("")
            .contains("first-result"),
        "{first}"
    );
    assert_eq!(fake.requests(), 1, "the busy utterance must not reach ASR");
    assert!(
        wait_until(Duration::from_secs(2), || {
            session_of(&st, "one-in-flight").map(|d| d.utterances) == Some(1)
        }),
        "only the accepted utterance should be counted"
    );

    // Once the first job is done the connection can submit immediately without sleeping.
    send_utterance(&mut sock, &tone);
    let next = read_result(&mut sock);
    assert_eq!(next["ok"], true, "{next}");
    assert!(wait_until(Duration::from_secs(2), || {
        session_of(&st, "one-in-flight").map(|d| d.utterances) == Some(2)
    }));
    assert_eq!(fake.requests(), 2);

    drop(sock);
    server.stop();
}

#[test]
fn v1_client_starting_directly_with_audio_pcm_is_accepted() {
    let fake = FakeAsr::start(0, "compat-pcm");
    let st = state_with_engine(fake.port);
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    sock.write_all(&encode(FRAME_AUDIO_PCM, &tone_pcm(12_800)))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();

    let result = read_result(&mut sock);
    assert_eq!(result["ok"], true, "{result}");
    assert!(
        result["text"].as_str().unwrap_or("").contains("compat-pcm"),
        "{result}"
    );
    assert_eq!(fake.requests(), 1);

    drop(sock);
    server.stop();
}

#[test]
fn an_empty_transcript_still_reports_ok_false_and_an_error() {
    let fake = FakeAsr::start(0, "");
    let st = state_with_engine(fake.port);
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"empty-text"}));
    assert_eq!(ack["ok"], true);
    send_utterance(&mut sock, &tone_pcm(12_800));

    let result = read_result(&mut sock);
    assert_eq!(result["ok"], false, "{result}");
    assert_eq!(result["text"], "", "{result}");
    assert!(
        !result["err"].as_str().unwrap_or("").is_empty(),
        "empty text must carry a non-empty err: {result}"
    );

    drop(sock);
    server.stop();
}

// ---------------------------------------------------------------- lifecycle

#[test]
fn stop_joins_all_threads_closes_the_listener_and_is_idempotent() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(&mut sock, &serde_json::json!({"device_id":"stop-me"}));
    assert_eq!(ack["ok"], true);
    send_utterance(&mut sock, &vec![0u8; 16_000]);
    let _ = read_result(&mut sock);
    assert!(server.is_running());

    let started = Instant::now();
    server.stop();
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_secs(3),
        "stop took too long: {elapsed:?}"
    );
    assert!(!server.is_running());
    assert_eq!(server.active_connections(), 0);
    assert_eq!(server.active_asr(), 0);

    // Idempotent: repeated calls return promptly without panicking.
    for _ in 0..3 {
        let again = Instant::now();
        server.stop();
        assert!(again.elapsed() < Duration::from_millis(500));
    }

    // Existing sockets were shut down.
    sock.set_read_timeout(Some(Duration::from_secs(1))).unwrap();
    let tail = protocol::read_frame(&mut sock);
    assert!(
        !matches!(tail, Ok(Some(_))),
        "unexpected frame after stop: {tail:?}"
    );

    // The listener is closed after stop joined the accept thread.
    let refused = TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([127, 0, 0, 1], port)),
        Duration::from_millis(800),
    );
    assert!(
        refused.is_err(),
        "listener still accepting after stop: {refused:?}"
    );

    drop(sock);
    drop(server);
}

#[test]
fn bind_failure_is_diagnosable_from_try_start_and_the_compat_start() {
    let blocker = TcpListener::bind(("0.0.0.0", 0)).expect("bind blocker");
    let busy_port = blocker.local_addr().unwrap().port();
    let st = state();

    let err = match AudioServer::try_start(st.clone(), busy_port) {
        Ok(server) => {
            server.stop();
            panic!("starting on an occupied port should fail");
        }
        Err(message) => message,
    };
    assert!(
        err.contains("监听端口") && err.contains(&busy_port.to_string()),
        "unhelpful bind error: {err}"
    );
    assert!(!err.is_empty(), "error must not be empty");
    assert_eq!(st.last_inject(), err);

    // The compatibility `start` keeps the old return type for `main.rs`, but
    // exposes the same diagnosable failure instead of silently doing nothing.
    let failed = AudioServer::start(st.clone(), busy_port);
    let recorded = failed.start_error().expect("start_error must be set");
    assert!(recorded.contains("监听端口"), "recorded={recorded}");
    assert!(!failed.is_running());
    assert_eq!(failed.active_connections(), 0);
    failed.stop();
    failed.stop();
    assert!(!failed.is_running());

    drop(blocker);
}

#[test]
fn key_action_handles_valid_and_invalid_payloads_without_dropping_connection() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let mut sock = connect(port);
    let ack = handshake(
        &mut sock,
        &serde_json::json!({"device_id":"key-dev","device_name":"iPhone 4s","platform":"ios6"}),
    );
    assert_eq!(ack["ok"], true);

    // Malformed, empty, oversized and unknown key payloads must be ignored
    // without tearing down the TCP connection.
    sock.write_all(&encode(FRAME_KEY_ACTION, b"")).unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, b"{not json")).unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, br#"{"key":"f12"}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, &vec![b'a'; 300]))
        .unwrap();

    // Valid actions run through the server handler (auto_inject is false in
    // this test harness so no real keystrokes leave the process).
    sock.write_all(&encode(FRAME_KEY_ACTION, br#"{"key":"backspace"}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, br#"{"key":"enter","repeat":2}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, br#"{"key":"comma"}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_KEY_ACTION, br#"{"key":"period","repeat":2}"#))
        .unwrap();

    sock.write_all(&encode(FRAME_PING, b"after-keys")).unwrap();
    let pong = read_frame(&mut sock);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"after-keys");

    assert!(
        wait_until(Duration::from_secs(2), || st
            .last_inject()
            .contains("句号")),
        "expected last_inject to record remote period action, got {:?}",
        st.last_inject()
    );

    drop(sock);
    server.stop();
}

#[test]
fn udp_discovery_answers_magic_probe_with_server_port() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let port = server.port();

    let probe = std::net::UdpSocket::bind(("127.0.0.1", 0)).expect("bind udp probe");
    probe
        .set_read_timeout(Some(Duration::from_secs(2)))
        .expect("set read timeout");

    // Non-matching packets are ignored.
    probe
        .send_to(b"RANDOM_NOISE", ("127.0.0.1", port))
        .expect("send noise");
    probe
        .send_to(
            agentdeck_ime::net::DISCOVERY_MAGIC,
            ("127.0.0.1", port),
        )
        .expect("send magic probe");

    let mut buf = [0u8; 512];
    let (n, _) = probe.recv_from(&mut buf).expect("receive discovery reply");
    let json: serde_json::Value = serde_json::from_slice(&buf[..n]).expect("valid reply json");
    assert_eq!(json["proto"], 2);
    assert_eq!(json["port"], port);
    assert_eq!(json["server"], "AgentDeck IME");

    server.stop();
}

#[test]
fn empty_audio_stop_clears_recording_phase_immediately() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let mut sock = connect(server.port());
    handshake(
        &mut sock,
        &serde_json::json!({ "device_id": "empty-stop", "device_name": "phone" }),
    );
    assert!(wait_for_device(&st, "empty-stop"));

    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || {
        st.level().phase == "录音中"
    }));

    // Client cancel or ultra-quick stop: AUDIO_STOP with no PCM.
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let res = read_result(&mut sock);
    assert_eq!(res["ok"], false);

    assert!(
        wait_until(Duration::from_secs(2), || {
            st.level().phase == "空闲" && st.level().rms == 0.0
        }),
        "expected phase to return to idle after empty STOP, got {:?}",
        st.level()
    );

    drop(sock);
    server.stop();
}

#[test]
fn overflow_audio_stop_clears_recording_phase() {
    let st = state();
    let limits = ServerLimits {
        max_pcm_bytes: 64,
        ..ServerLimits::default()
    };
    let server = start_server(&st, limits);
    let mut sock = connect(server.port());
    handshake(
        &mut sock,
        &serde_json::json!({ "device_id": "overflow-stop", "device_name": "phone" }),
    );
    assert!(wait_for_device(&st, "overflow-stop"));

    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &[1u8; 128]))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let res = read_result(&mut sock);
    assert_eq!(res["ok"], false);

    assert!(
        wait_until(Duration::from_secs(2), || {
            st.level().phase == "空闲" && st.level().rms == 0.0
        }),
        "expected phase to return to idle after overflow STOP, got {:?}",
        st.level()
    );

    drop(sock);
    server.stop();
}

#[test]
fn disconnect_mid_recording_clears_recording_phase() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let mut sock = connect(server.port());
    handshake(
        &mut sock,
        &serde_json::json!({ "device_id": "drop-mid", "device_name": "phone" }),
    );
    assert!(wait_for_device(&st, "drop-mid"));

    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &tone_pcm(1600)))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || {
        st.level().phase == "录音中"
    }));

    drop(sock);
    assert!(
        wait_until(Duration::from_secs(2), || {
            st.device_snapshot().sessions.is_empty()
                && st.level().phase == "空闲"
                && st.level().rms == 0.0
        }),
        "expected phase to clear after mid-recording disconnect, got {:?}",
        st.level()
    );

    server.stop();
}

#[test]
fn audio_stop_transitions_to_processing_then_idle_without_leaving_recording() {
    let asr = FakeAsr::start(250, "你好世界");
    let st = state_with_engine(asr.port);
    let server = start_server(&st, ServerLimits::default());
    let mut sock = connect(server.port());
    handshake(
        &mut sock,
        &serde_json::json!({ "device_id": "normal-stop", "device_name": "phone" }),
    );
    assert!(wait_for_device(&st, "normal-stop"));

    send_utterance(&mut sock, &tone_pcm(12_800));
    assert!(
        wait_until(Duration::from_secs(2), || {
            st.level().phase == "推理中"
        }),
        "expected phase to enter processing promptly after STOP, got {:?}",
        st.level()
    );

    let res = read_result(&mut sock);
    assert_eq!(res["ok"], true);
    assert!(
        wait_until(Duration::from_secs(2), || {
            st.level().phase == "空闲" && st.pending_asr_count() == 0
        }),
        "expected phase to return to idle after ASR completes, got {:?}",
        st.level()
    );

    drop(sock);
    server.stop();
}

#[test]
fn stopping_one_device_keeps_recording_phase_for_another_device() {
    let st = state();
    let server = start_server(&st, ServerLimits::default());
    let mut a = connect(server.port());
    let mut b = connect(server.port());
    handshake(
        &mut a,
        &serde_json::json!({ "device_id": "dev-a", "device_name": "A" }),
    );
    handshake(
        &mut b,
        &serde_json::json!({ "device_id": "dev-b", "device_name": "B" }),
    );
    assert!(wait_for_device(&st, "dev-a"));
    assert!(wait_for_device(&st, "dev-b"));

    a.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    b.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    assert!(wait_until(Duration::from_secs(2), || {
        st.active_recording_count() == 2 && st.level().phase == "录音中"
    }));

    // Empty STOP on A must clear A's flag while keeping B's "录音中" phase.
    a.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let res_a = read_result(&mut a);
    assert_eq!(res_a["ok"], false);
    assert!(wait_until(Duration::from_secs(2), || {
        st.active_recording_count() == 1
    }));
    assert_eq!(st.level().phase, "录音中");

    // Once B also stops, phase returns to idle.
    b.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();
    let res_b = read_result(&mut b);
    assert_eq!(res_b["ok"], false);
    assert!(wait_until(Duration::from_secs(2), || {
        st.active_recording_count() == 0 && st.level().phase == "空闲"
    }));

    drop(a);
    drop(b);
    server.stop();
}
