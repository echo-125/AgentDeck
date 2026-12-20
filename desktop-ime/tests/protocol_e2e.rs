//! Wire-protocol tests against a real listener: the v2 `HELLO` handshake, the
//! v1 no-handshake path, and multi-device concurrency.

use std::io::Write;
use std::net::TcpStream;
use std::sync::Arc;
use std::time::Duration;

use agentdeck_ime::engine::EngineManager;
use agentdeck_ime::net::AudioServer;
use agentdeck_ime::protocol::{
    encode, FRAME_AUDIO_PCM, FRAME_AUDIO_START, FRAME_AUDIO_STOP, FRAME_HELLO, FRAME_HELLO_ACK,
    FRAME_PING, FRAME_PONG,
};
use agentdeck_ime::state::AppState;

fn free_port() -> u16 {
    let sock = std::net::TcpListener::bind("127.0.0.1:0").expect("bind ephemeral");
    sock.local_addr().unwrap().port()
}

fn state() -> Arc<AppState> {
    let cfg = agentdeck_ime::config::Config {
        auto_inject: false,
        ..Default::default()
    };
    AppState::new(cfg, EngineManager::new(1), None)
}

fn connect(port: u16) -> TcpStream {
    // The accept loop starts on a thread; give it a moment.
    for _ in 0..40 {
        if let Ok(s) = TcpStream::connect(("127.0.0.1", port)) {
            s.set_read_timeout(Some(Duration::from_secs(3))).ok();
            return s;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("listener never came up on port {port}");
}

fn read_frame(stream: &mut TcpStream) -> agentdeck_ime::protocol::Frame {
    let mut s = stream;
    agentdeck_ime::protocol::read_frame(&mut s)
        .expect("read frame")
        .expect("stream ended")
}

fn wait_for_device(st: &AppState, id: &str) -> bool {
    for _ in 0..60 {
        if st.device_snapshot().sessions.iter().any(|d| d.device_id == id) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

#[test]
fn a_v2_client_handshakes_and_is_acknowledged() {
    let st = state();
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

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
    })
    .to_string();
    sock.write_all(&encode(FRAME_HELLO, hello.as_bytes())).unwrap();

    let ack = read_frame(&mut sock);
    assert_eq!(ack.kind, FRAME_HELLO_ACK);
    let body: serde_json::Value = serde_json::from_slice(&ack.payload).unwrap();
    assert_eq!(body["ok"], true, "a HELLO must always be accepted");
    assert_eq!(body["session"], "iphone4s-test");
    assert_eq!(body["proto"], 2);

    assert!(wait_for_device(&st, "iphone4s-test"));
    let d = st
        .device_snapshot()
        .sessions
        .into_iter()
        .find(|d| d.device_id == "iphone4s-test")
        .unwrap();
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
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

    let mut sock = connect(port);
    // v1 behaviour: straight into audio, no HELLO at all.
    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &[0u8; 640])).unwrap();

    // Silence is enough: what matters is that the connection is accepted and a
    // device row appears without a handshake.
    let appeared = (0..60).any(|_| {
        let has = !st.device_snapshot().sessions.is_empty();
        if !has {
            std::thread::sleep(Duration::from_millis(50));
        }
        has
    });
    assert!(appeared, "a v1 client must appear in the device table");

    let d = &st.device_snapshot().sessions[0];
    assert!(!d.handshaked, "no HELLO means v1-compatible mode");
    assert_eq!(d.remote, "127.0.0.1");

    drop(sock);
    server.stop();
}

#[test]
fn ping_is_answered_with_a_matching_pong() {
    let st = state();
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

    let mut sock = connect(port);
    sock.write_all(&encode(FRAME_HELLO, b"{}")).unwrap();
    let _ack = read_frame(&mut sock);

    sock.write_all(&encode(FRAME_PING, b"abc")).unwrap();
    let pong = read_frame(&mut sock);
    assert_eq!(pong.kind, FRAME_PONG);
    assert_eq!(pong.payload, b"abc", "PONG must echo the PING payload");

    drop(sock);
    server.stop();
}

#[test]
fn two_devices_are_tracked_concurrently() {
    let st = state();
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

    let mut a = connect(port);
    a.write_all(&encode(
        FRAME_HELLO,
        br#"{"device_id":"dev-a","device_name":"Phone A","platform":"ios6"}"#,
    ))
    .unwrap();
    let _ = read_frame(&mut a);

    let mut b = connect(port);
    b.write_all(&encode(
        FRAME_HELLO,
        br#"{"device_id":"dev-b","device_name":"ESP32","platform":"esp32"}"#,
    ))
    .unwrap();
    let _ = read_frame(&mut b);

    assert!(wait_for_device(&st, "dev-a"));
    assert!(wait_for_device(&st, "dev-b"));
    let snap = st.device_snapshot();
    assert_eq!(snap.sessions.len(), 2, "v2 keeps every device, not just the newest");

    drop(a);
    drop(b);
    server.stop();
}

#[test]
fn a_reconnect_with_the_same_id_reuses_the_slot() {
    let st = state();
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

    let hello = br#"{"device_id":"dev-x","device_name":"Phone X","platform":"ios6"}"#;
    let mut first = connect(port);
    first.write_all(&encode(FRAME_HELLO, hello)).unwrap();
    let _ = read_frame(&mut first);
    assert!(wait_for_device(&st, "dev-x"));

    let mut second = connect(port);
    second.write_all(&encode(FRAME_HELLO, hello)).unwrap();
    let _ = read_frame(&mut second);

    // Wait for the duplicate to be registered, then assert it replaced rather
    // than duplicated.
    std::thread::sleep(Duration::from_millis(300));
    let snap = st.device_snapshot();
    assert_eq!(snap.sessions.len(), 1, "same device_id must reuse its slot");

    drop(first);
    drop(second);
    server.stop();
}

#[test]
fn audio_start_stop_with_silence_does_not_panic_or_hang() {
    let st = state();
    let port = free_port();
    let server = AudioServer::start(st.clone(), port);

    let mut sock = connect(port);
    sock.write_all(&encode(FRAME_HELLO, br#"{"device_id":"silent"}"#))
        .unwrap();
    let _ = read_frame(&mut sock);

    sock.write_all(&encode(FRAME_AUDIO_START, br#"{"rate":16000,"ch":1}"#))
        .unwrap();
    sock.write_all(&encode(FRAME_AUDIO_PCM, &vec![0u8; 16_000])).unwrap();
    sock.write_all(&encode(FRAME_AUDIO_STOP, b"")).unwrap();

    // The server answers every STOP with a RESULT, even for silence.
    let result = read_frame(&mut sock);
    assert_eq!(result.kind, agentdeck_ime::protocol::FRAME_RESULT);
    let body: serde_json::Value = serde_json::from_slice(&result.payload).unwrap();
    assert_eq!(body["ok"], false);
    assert!(body["err"].as_str().unwrap_or("").contains("静音"));

    drop(sock);
    server.stop();
}
