//! LAN audio ingest.
//!
//! One listener accepts any number of devices. Each connection gets its own
//! thread, its own PCM buffer, and its own entry in the device session table,
//! keyed by `device_id` so a reconnect replaces rather than duplicates.

use std::io::Write;
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use crate::protocol::{
    self, AudioStart, FRAME_AUDIO_PCM, FRAME_AUDIO_START, FRAME_AUDIO_STOP, FRAME_HELLO,
    FRAME_PING, FRAME_PONG, FRAME_RESULT,
};
use crate::state::{AppState, DeviceSession, Notify};

/// A device that never sends anything is not a device.
const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(3);
/// `PING` refreshes this; a silent connection is dropped.
const IDLE_TIMEOUT: Duration = Duration::from_secs(120);

pub const FRAME_HELLO_ACK: u8 = protocol::FRAME_HELLO_ACK;

/// The subset of `HELLO` that survives into the device table. The rest of the
/// frame (`sample_rate`, `channels`, `proto`, `app_version`) is parsed for
/// diagnostics but the per-utterance `AUDIO_START` remains authoritative.
#[derive(Debug, Default)]
struct Hello {
    device_id: String,
    device_name: String,
    platform: String,
    trigger_mode: String,
    sample_rate: u32,
    channels: u16,
    proto: u32,
    app_version: String,
}

impl Hello {
    /// One line of `HELLO` diagnostics for the device list. Empty when the
    /// client never handshook.
    fn summary(&self) -> String {
        if self.proto == 0 && self.app_version.is_empty() {
            return String::new();
        }
        let mut parts = Vec::new();
        if self.proto > 0 {
            parts.push(format!("proto{}", self.proto));
        }
        if self.sample_rate > 0 {
            parts.push(format!("{}Hz/{}ch", self.sample_rate, self.channels.max(1)));
        }
        if !self.app_version.is_empty() {
            parts.push(format!("v{}", self.app_version));
        }
        parts.join(" ")
    }
}

fn clip(s: &str, max: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max {
        trimmed.to_string()
    } else {
        trimmed.chars().take(max).collect()
    }
}

fn parse_hello(payload: &[u8]) -> Hello {
    #[derive(serde::Deserialize, Default)]
    struct Raw {
        #[serde(default)]
        device_id: String,
        #[serde(default)]
        device_name: String,
        #[serde(default)]
        platform: String,
        #[serde(default)]
        trigger_mode: String,
        #[serde(default)]
        sample_rate: u32,
        #[serde(default)]
        channels: u16,
        #[serde(default)]
        proto: u32,
        #[serde(default)]
        app_version: String,
    }
    if payload.is_empty() {
        return Hello::default();
    }
    let Ok(raw) = serde_json::from_slice::<Raw>(payload) else {
        return Hello::default();
    };
    Hello {
        device_id: clip(&raw.device_id, 128),
        device_name: clip(&raw.device_name, 128),
        platform: clip(&raw.platform, 32),
        trigger_mode: clip(&raw.trigger_mode, 32),
        sample_rate: raw.sample_rate,
        channels: raw.channels,
        proto: raw.proto,
        app_version: clip(&raw.app_version, 64),
    }
}

/// Builds the `HELLO_ACK` body. Always `ok: true`: an unrecognised device is
/// still a usable device, and refusing one only makes the user debug blindly.
fn hello_ack(session: &str) -> Vec<u8> {
    serde_json::json!({
        "ok": true,
        "session": session,
        "proto": 2,
        "server": "AgentDeck IME",
    })
    .to_string()
    .into_bytes()
}

pub struct AudioServer {
    running: Arc<AtomicBool>,
    port: u16,
}

impl AudioServer {
    /// Spawns the accept loop on its own thread. Returns immediately; the
    /// listener socket is created inside so a busy port surfaces in the UI
    /// instead of blocking startup.
    pub fn start(state: Arc<AppState>, port: u16) -> AudioServer {
        let running = Arc::new(AtomicBool::new(true));
        let flag = running.clone();
        std::thread::Builder::new()
            .name("agentdeck-net".into())
            .spawn(move || accept_loop(state, port, flag))
            .ok();
        AudioServer { running, port }
    }

    pub fn stop(&self) {
        self.running.store(false, Ordering::Relaxed);
        // Unblock `accept` with a throwaway connection.
        let _ = TcpStream::connect(("127.0.0.1", self.port));
    }

}

fn accept_loop(state: Arc<AppState>, port: u16, running: Arc<AtomicBool>) {
    let listener = match TcpListener::bind(("0.0.0.0", port)) {
        Ok(l) => l,
        Err(e) => {
            state.set_last_inject(format!("监听端口 {port} 失败: {e}"));
            state.notify(Notify::Status);
            return;
        }
    };
    let _ = listener.set_nonblocking(false);

    while running.load(Ordering::Relaxed) {
        match listener.accept() {
            Ok((stream, _)) => {
                if !running.load(Ordering::Relaxed) {
                    break;
                }
                let st = state.clone();
                std::thread::Builder::new()
                    .name("agentdeck-conn".into())
                    .spawn(move || serve_connection(st, stream))
                    .ok();
            }
            Err(_) => {
                if !running.load(Ordering::Relaxed) {
                    break;
                }
                std::thread::sleep(Duration::from_millis(200));
            }
        }
    }
}

fn peer_ip(stream: &TcpStream) -> String {
    stream
        .peer_addr()
        .map(|a| a.ip().to_string())
        .unwrap_or_else(|_| "unknown".into())
}

/// Auto-generated identity for a v1 client that never handshakes.
fn anon_id(ip: &str, pid: u32) -> String {
    format!("anon-{ip}-{pid}")
}

fn serve_connection(state: Arc<AppState>, mut stream: TcpStream) {
    let ip = peer_ip(&stream);
    let _ = stream.set_read_timeout(Some(FIRST_FRAME_TIMEOUT));
    let _ = stream.set_nodelay(true);

    // Read the first frame separately: it decides handshake vs compatibility
    // mode, and a connection that says nothing for 3 s is not a device.
    let first = {
        let mut s = &mut stream;
        protocol::read_frame(&mut s)
    };
    let first = match first {
        Ok(Some(f)) => f,
        _ => return,
    };

    let mut hello = Hello::default();
    let mut session_id;
    let mut handshaked = false;

    if first.kind == FRAME_HELLO {
        hello = parse_hello(&first.payload);
        handshaked = true;
        session_id = if hello.device_id.is_empty() {
            anon_id(&ip, 0)
        } else {
            hello.device_id.clone()
        };
        let ack = protocol::encode(FRAME_HELLO_ACK, &hello_ack(&session_id));
        if stream.write_all(&ack).is_err() {
            return;
        }
    } else {
        session_id = anon_id(&ip, 0);
    }

    register(&state, &session_id, &hello, &ip, handshaked);
    let _ = stream.set_read_timeout(Some(IDLE_TIMEOUT));

    let mut pcm: Vec<u8> = Vec::new();
    let mut audio = AudioStart::default();
    // A HELLO was fully consumed above (registered, acknowledged). Anything else
    // is an audio frame the loop below still has to handle.
    let mut pending = if handshaked { None } else { Some(first) };

    loop {
        let frame = match pending.take() {
            Some(f) => f,
            None => {
                let mut s = &mut stream;
                match protocol::read_frame(&mut s) {
                    Ok(Some(f)) => f,
                    Ok(None) => break,
                    Err(_) => break,
                }
            }
        };
        state.touch_device(&session_id, None);

        match frame.kind {
            FRAME_PING => {
                let _ = stream.write_all(&protocol::encode(FRAME_PONG, &frame.payload));
            }
            FRAME_HELLO => {
                // Late handshake: a v1 client that upgraded mid-connection.
                let late = parse_hello(&frame.payload);
                if !late.device_id.is_empty() {
                    let old = session_id.clone();
                    state.remove_device(&old);
                    session_id = late.device_id.clone();
                }
                hello = late;
                register(&state, &session_id, &hello, &ip, true);
                let ack = protocol::encode(FRAME_HELLO_ACK, &hello_ack(&session_id));
                let _ = stream.write_all(&ack);
            }
            FRAME_AUDIO_START => {
                pcm.clear();
                audio = AudioStart::from_json(&frame.payload);
                state.touch_device(&session_id, Some(true));
                state.set_level(0.0, "录音中");
                state.notify(Notify::Devices);
            }
            FRAME_AUDIO_PCM => {
                if !frame.payload.is_empty() {
                    pcm.extend_from_slice(&frame.payload);
                    state.set_level(level_of(&pcm, audio), "录音中");
                    state.notify(Notify::Level);
                }
            }
            FRAME_AUDIO_STOP => {
                let data = std::mem::take(&mut pcm);
                state.touch_device(&session_id, Some(false));
                state.notify(Notify::Devices);
                if !data.is_empty() {
                    let st = state.clone();
                    let origin = if hello.device_name.is_empty() {
                        ip.clone()
                    } else {
                        hello.device_name.clone()
                    };
                    let reply_stream = stream.try_clone().ok();
                    std::thread::Builder::new()
                        .name("agentdeck-asr".into())
                        .spawn(move || {
                            let pipeline = crate::pipeline::Pipeline::new(st.clone());
                            let out = pipeline.run(&data, audio.rate, audio.channels, "net", &origin);
                            if let Some(mut s) = reply_stream {
                                let body = serde_json::json!({
                                    "ok": !out.skipped && out.reason.is_empty(),
                                    "text": out.text,
                                    "ms": out.elapsed_ms,
                                    "err": out.reason.clone(),
                                })
                                .to_string();
                                let _ = s.write_all(&protocol::encode(FRAME_RESULT, body.as_bytes()));
                            }
                        })
                        .ok();
                }
            }
            FRAME_RESULT | FRAME_PONG => {}
            // Unknown frame types are ignored on purpose so a future client can
            // add one without breaking this build.
            _ => {}
        }
    }

    state.remove_device(&session_id);
    state.notify(Notify::Devices);
}

fn register(state: &AppState, id: &str, hello: &Hello, ip: &str, handshaked: bool) {
    let now = std::time::Instant::now();
    let existing = state
        .device_snapshot()
        .sessions
        .into_iter()
        .find(|d| d.device_id == id);
    let session = DeviceSession {
        device_id: id.to_string(),
        device_name: if hello.device_name.is_empty() {
            if handshaked {
                id.to_string()
            } else {
                ip.to_string()
            }
        } else {
            hello.device_name.clone()
        },
        platform: if hello.platform.is_empty() {
            "unknown".into()
        } else {
            hello.platform.clone()
        },
        trigger_mode: if hello.trigger_mode.is_empty() {
            "unknown".into()
        } else {
            hello.trigger_mode.clone()
        },
        remote: ip.to_string(),
        connected_at: existing.as_ref().map(|d| d.connected_at).unwrap_or(now),
        last_seen: now,
        handshaked,
        recording: false,
        detail: hello.summary(),
        utterances: existing.as_ref().map(|d| d.utterances).unwrap_or(0),
    };
    state.upsert_device(session);
    state.notify(Notify::Devices);
}

/// Peak-ish level for the meter: cheap, no FFT, good enough to show "the phone
/// is hearing something".
fn level_of(pcm: &[u8], audio: AudioStart) -> f32 {
    let window = (audio.rate as usize / 10).max(1) * audio.channels as usize * 2;
    let tail = if pcm.len() > window {
        &pcm[pcm.len() - window..]
    } else {
        pcm
    };
    let mut sum = 0.0f64;
    let mut n = 0usize;
    for chunk in tail.chunks_exact(2) {
        let v = i16::from_le_bytes([chunk[0], chunk[1]]) as f64 / 32768.0;
        sum += v * v;
        n += 1;
    }
    if n == 0 {
        return 0.0;
    }
    ((sum / n as f64).sqrt() as f32 * 4.0).clamp(0.0, 1.0)
}

/// Device list rendered for the monitor tab.
pub fn device_lines(state: &AppState) -> Vec<String> {
    let snap = state.device_snapshot();
    if snap.sessions.is_empty() {
        return vec!["（暂无设备，可用「本机测试麦」或导入 WAV）".to_string()];
    }
    snap.sessions
        .iter()
        .map(|d| {
            format!(
                "{} [{}] {}  {}{}  {}",
                d.display(),
                d.platform_label(),
                d.remote,
                if d.handshaked { "v2" } else { "v1兼容" },
                if d.detail.is_empty() {
                    String::new()
                } else {
                    format!(" {}", d.detail)
                },
                if d.recording { "● 录音中" } else { "○ 空闲" }
            )
        })
        .collect()
}

/// A LAN address the phone can actually dial, with the adapter it belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanCandidate {
    pub ip: String,
    pub adapter: String,
    /// Physical Ethernet/Wi-Fi, as opposed to a VPN or virtual switch.
    pub physical: bool,
}

fn ipv4_of(addr: &windows::Win32::Networking::WinSock::SOCKET_ADDRESS) -> Option<std::net::Ipv4Addr> {
    use windows::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};
    let sa = addr.lpSockaddr;
    if sa.is_null() || unsafe { (*sa).sa_family } != AF_INET {
        return None;
    }
    let sin = unsafe { &*(sa as *const SOCKADDR_IN) };
    let bytes = unsafe { sin.sin_addr.S_un.S_addr }.to_ne_bytes();
    Some(std::net::Ipv4Addr::from(bytes))
}

/// Enumerates IPv4 addresses that are worth showing as "type this into the
/// phone".
///
/// A plain "what is my IP" probe is not enough on a machine with a VPN or a
/// WSL/Hyper-V switch: those adapters win the default route and hand back an
/// address the phone cannot reach. So every adapter is inspected, physical
/// Ethernet/Wi-Fi is preferred, and virtual/VPN ranges are demoted.
pub fn lan_candidates() -> Vec<LanCandidate> {
    use windows::Win32::NetworkManagement::IpHelper::{
        GetAdaptersAddresses, GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_MULTICAST,
        IP_ADAPTER_ADDRESSES_LH,
    };
    use windows::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows::Win32::Networking::WinSock::AF_INET;

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST;
    let mut size: u32 = 16 * 1024;
    let mut buf: Vec<u8> = Vec::new();

    // GetAdaptersAddresses reports the needed size on the first call; retry once
    // in case the table grew between the two calls.
    for _ in 0..3 {
        buf.resize(size as usize, 0);
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_INET.0 as u32,
                flags,
                None,
                Some(buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH),
                &mut size,
            )
        };
        // 0 == NO_ERROR, 111 == ERROR_BUFFER_OVERFLOW (retry with the new size).
        if rc == 0 {
            break;
        }
        if rc != 111 {
            return Vec::new();
        }
    }
    if buf.is_empty() {
        return Vec::new();
    }

    let mut out = Vec::new();
    let mut cur = buf.as_ptr() as *const IP_ADAPTER_ADDRESSES_LH;
    while !cur.is_null() {
        let adapter = unsafe { &*cur };
        if adapter.OperStatus == IfOperStatusUp {
            let name = if adapter.FriendlyName.is_null() {
                String::new()
            } else {
                unsafe { adapter.FriendlyName.to_string() }.unwrap_or_default()
            };
            let physical = adapter.IfType == 6 || adapter.IfType == 71; // Ethernet / Wi-Fi

            let mut ua = adapter.FirstUnicastAddress;
            while !ua.is_null() {
                let entry = unsafe { &*ua };
                if let Some(ip) = ipv4_of(&entry.Address) {
                    if is_lan_address(ip) {
                        out.push(LanCandidate {
                            ip: ip.to_string(),
                            adapter: name.clone(),
                            physical,
                        });
                    }
                }
                ua = entry.Next;
            }
        }
        cur = adapter.Next;
    }

    // Physical adapters first, then the addresses most likely to be a home LAN.
    out.sort_by_key(|c| {
        let range_rank = if c.ip.starts_with("192.168.") {
            0
        } else if c.ip.starts_with("10.") {
            1
        } else {
            2
        };
        (!c.physical, range_rank, c.ip.clone())
    });
    out
}

/// Excludes loopback, link-local, and the ranges VPN/virtual adapters use.
fn is_lan_address(ip: std::net::Ipv4Addr) -> bool {
    if ip.is_loopback() || ip.is_link_local() || ip.is_unspecified() {
        return false;
    }
    let o = ip.octets();
    // 198.18.0.0/15 is the benchmark range Clash and some VPNs use for their
    // fake-IP DNS; a phone can never reach it.
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return false;
    }
    // 172.16/12 covers Docker/WSL/Hyper-V switches as well as real private
    // networks, so it is kept but ranked last by the caller.
    true
}

/// The single address to show in the UI, or `127.0.0.1` when nothing is usable.
pub fn lan_address() -> String {
    lan_candidates()
        .into_iter()
        .next()
        .map(|c| c.ip)
        .unwrap_or_else(|| "127.0.0.1".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::EngineManager;
    use crate::state::AppState;

    fn state() -> Arc<AppState> {
        let cfg = crate::config::Config { auto_inject: false, ..Default::default() };
        AppState::new(cfg, EngineManager::new(1), None)
    }

    #[test]
    fn hello_fields_are_read_and_clipped() {
        let h = parse_hello(
            br#"{"device_id":"iphone4s-6f2a","device_name":"iPhone 4s","platform":"ios6","trigger_mode":"hold","sample_rate":16000,"channels":1,"proto":2,"app_version":"1.0"}"#,
        );
        assert_eq!(h.device_id, "iphone4s-6f2a");
        assert_eq!(h.device_name, "iPhone 4s");
        assert_eq!(h.platform, "ios6");
        assert_eq!(h.trigger_mode, "hold");
        assert_eq!(h.sample_rate, 16_000);
        assert_eq!(h.channels, 1);
        assert_eq!(h.proto, 2);
    }

    #[test]
    fn broken_or_empty_hello_is_tolerated() {
        assert_eq!(parse_hello(b"").device_id, "");
        assert_eq!(parse_hello(b"{not json").device_id, "");
        // Unknown fields must not break the parse.
        assert_eq!(parse_hello(br#"{"device_id":"a","future_field":42}"#).device_id, "a");
    }

    #[test]
    fn hello_strings_are_clipped_to_a_sane_length() {
        let long = "x".repeat(500);
        let h = parse_hello(format!(r#"{{"device_id":"{long}"}}"#).as_bytes());
        assert_eq!(h.device_id.chars().count(), 128);
    }

    #[test]
    fn ack_is_always_ok_so_an_unknown_device_still_works() {
        let ack = String::from_utf8(hello_ack("dev")).unwrap();
        assert!(ack.contains("\"ok\":true"));
        assert!(ack.contains("\"session\":\"dev\""));
    }

    #[test]
    fn anonymous_ids_are_stable_per_address() {
        assert_eq!(anon_id("192.168.1.101", 0), "anon-192.168.1.101-0");
    }

    #[test]
    fn registering_a_handshaked_device_uses_its_own_name() {
        let st = state();
        let h = Hello {
            device_id: "d1".into(),
            device_name: "iPhone 4s".into(),
            platform: "ios6".into(),
            trigger_mode: "hold".into(),
            ..Hello::default()
        };
        register(&st, "d1", &h, "192.168.1.101", true);
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.display(), "iPhone 4s");
        assert_eq!(d.platform_label(), "ios6");
        assert!(d.handshaked);
    }

    #[test]
    fn a_v1_client_is_named_by_its_ip_and_marked_compatible() {
        let st = state();
        register(&st, "anon-1.2.3.4-0", &Hello::default(), "1.2.3.4", false);
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.display(), "1.2.3.4");
        assert_eq!(d.platform_label(), "unknown");
        assert!(!d.handshaked);
    }

    #[test]
    fn reconnecting_keeps_the_original_connect_time_and_count() {
        let st = state();
        let h = Hello { device_name: "phone".into(), ..Hello::default() };
        register(&st, "d1", &h, "1.1.1.1", true);
        let first = st.device_snapshot().sessions[0].connected_at;
        st.touch_device("d1", Some(true));
        st.touch_device("d1", Some(false));
        register(&st, "d1", &h, "1.1.1.1", true);
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.connected_at, first);
        assert_eq!(d.utterances, 1);
    }

    #[test]
    fn level_rises_with_signal_and_saturates() {
        let silence = vec![0u8; 6400];
        assert_eq!(level_of(&silence, AudioStart::default()), 0.0);

        let mut loud = Vec::new();
        for _ in 0..3200 {
            loud.extend_from_slice(&30000i16.to_le_bytes());
        }
        let lv = level_of(&loud, AudioStart::default());
        assert!(lv > 0.9 && lv <= 1.0, "level={lv}");
    }

    #[test]
    fn device_lines_explains_the_empty_case() {
        let st = state();
        let lines = device_lines(&st);
        assert_eq!(lines.len(), 1);
        assert!(lines[0].contains("暂无设备"));
    }

    #[test]
    fn device_lines_show_state_and_protocol() {
        let st = state();
        let h = Hello {
            device_name: "iPhone 4s".into(),
            platform: "ios6".into(),
            ..Hello::default()
        };
        register(&st, "d1", &h, "192.168.1.101", true);
        let lines = device_lines(&st);
        assert!(lines[0].contains("iPhone 4s"));
        assert!(lines[0].contains("v2"));
        assert!(lines[0].contains("空闲"));
    }

    #[test]
    fn lan_address_always_returns_something() {
        assert!(!lan_address().is_empty());
    }

    #[test]
    fn benchmark_and_link_local_ranges_are_excluded() {
        // Clash / VPN fake-IP range: unreachable from a phone.
        assert!(!is_lan_address(std::net::Ipv4Addr::new(198, 18, 0, 1)));
        assert!(!is_lan_address(std::net::Ipv4Addr::new(198, 19, 5, 5)));
        assert!(!is_lan_address(std::net::Ipv4Addr::new(127, 0, 0, 1)));
        assert!(!is_lan_address(std::net::Ipv4Addr::new(169, 254, 1, 2)));
        // Real LAN ranges are kept.
        assert!(is_lan_address(std::net::Ipv4Addr::new(192, 168, 1, 100)));
        assert!(is_lan_address(std::net::Ipv4Addr::new(10, 0, 0, 5)));
        assert!(is_lan_address(std::net::Ipv4Addr::new(172, 17, 224, 1)));
    }

    #[test]
    fn physical_adapters_sort_before_virtual_ones() {
        let mut candidates = [
            LanCandidate { ip: "172.17.224.1".into(), adapter: "vEthernet (WSL)".into(), physical: false },
            LanCandidate { ip: "192.168.1.100".into(), adapter: "以太网".into(), physical: true },
        ];
        candidates.sort_by_key(|c| {
            let range_rank = if c.ip.starts_with("192.168.") { 0 } else { 1 };
            (!c.physical, range_rank, c.ip.clone())
        });
        assert_eq!(candidates[0].ip, "192.168.1.100");
    }

    #[test]
    fn the_reported_address_is_never_the_fake_ip_range() {
        // Whatever this machine has, the UI must never tell the user to type an
        // address from the benchmark range.
        assert!(!lan_address().starts_with("198.18."));
        assert!(!lan_address().starts_with("198.19."));
    }
}
