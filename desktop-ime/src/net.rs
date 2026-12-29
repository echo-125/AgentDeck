//! LAN audio ingest.
//!
//! One listener accepts up to [`MAX_CONNECTIONS`] devices. Each connection has
//! one reader thread, one writer thread fed by a bounded frame queue, and its
//! own PCM buffer. A frame is always handed to the writer as one complete
//! `[type][len][payload]` buffer, so `PONG` / `HELLO_ACK` / `RESULT` replies
//! produced by different threads can never interleave on the wire.
//!
//! Connections are tracked by [`ConnectionId`], which is independent from the
//! visible `device_id`. A reconnect with the same `device_id` takes over the
//! session slot and kicks the old socket; the old connection's cleanup is
//! ownership-checked, so it can never remove or mutate the new slot.

use std::collections::{HashMap, VecDeque};
use std::io::Write;
use std::net::{Shutdown, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender, TrySendError};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::audio;
use crate::protocol::{
    self, AudioCodec, AudioStart, ControlOp, Frame, ImageMeta, KeyAction, KeyActionRequest,
    TextActionRequest, FRAME_AUDIO_CANCEL, FRAME_AUDIO_PCM, FRAME_AUDIO_START, FRAME_AUDIO_STOP,
    FRAME_CONTROL, FRAME_HELLO, FRAME_IMAGE_ACTION, FRAME_KEY_ACTION, FRAME_PING, FRAME_PONG,
    FRAME_RESULT, FRAME_SERVER_STATE, FRAME_TEXT_ACTION, MAX_AUDIO_CANCEL_BYTES, PROTO_MAJOR,
    PROTO_MINOR, SERVER_CAPABILITIES, SERVER_NAME, SERVER_VERSION,
};
use crate::state::{AppState, ConnectionId, DeviceSession, Notify};

pub const FRAME_HELLO_ACK: u8 = protocol::FRAME_HELLO_ACK;

/// Maximum number of simultaneously accepted connections.
pub const MAX_CONNECTIONS: usize = 32;
/// Number of ASR worker threads: at most this many utterances run concurrently.
pub const ASR_WORKERS: usize = 2;
/// Bounded waiting room in front of the ASR workers. Each connection may have
/// at most one utterance in flight, so this also bounds queued PCM memory.
pub const ASR_QUEUE_JOBS: usize = 64;
/// A single utterance may not exceed 60 s of audio...
pub const MAX_PCM_SECONDS: u64 = 60;
/// ...nor 16 MiB of PCM, whichever limit is reached first.
pub const MAX_PCM_BYTES: usize = 16 * 1024 * 1024;
/// `HELLO` is tiny (a few JSON fields); the complete frame is capped at 4 KiB.
pub const MAX_HELLO_FRAME_BYTES: usize = 4 * 1024;
/// A device that never sends anything is not a device.
pub const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(3);
/// Once the first byte of a frame arrived, the whole frame must land in this
/// wall-clock budget; dribbling one byte at a time does not extend it.
pub const FRAME_TIMEOUT: Duration = Duration::from_secs(15);
/// Waiting for the next frame starts a fresh 120 s window.
pub const IDLE_TIMEOUT: Duration = Duration::from_secs(120);
/// Bounded outbound queue: frame count and total encoded bytes.
pub const WRITE_QUEUE_FRAMES: usize = 64;
pub const WRITE_QUEUE_BYTES: usize = protocol::MAX_PAYLOAD + 64 * 1024;
/// Minimum spacing between meter/overlay notifications during PCM streaming.
pub(crate) const LEVEL_NOTIFY_INTERVAL: Duration = Duration::from_millis(50);

/// Tunable server limits. The defaults are the production values; tests use
/// shorter deadlines where a 120 s wait would be impractical.
#[derive(Debug, Clone)]
pub struct ServerLimits {
    pub max_connections: usize,
    pub asr_workers: usize,
    pub asr_queue_jobs: usize,
    pub first_frame_timeout: Duration,
    pub frame_timeout: Duration,
    pub idle_timeout: Duration,
    pub max_pcm_bytes: usize,
    pub max_pcm_duration: Duration,
    pub max_hello_frame_bytes: usize,
    pub write_queue_frames: usize,
    pub write_queue_bytes: usize,
    /// Optional HTTP/WS gateway port. `None` disables the gateway listener
    /// (default for unit/TCP tests so parallel runs never collide on 7802).
    pub gateway_port: Option<u16>,
}

impl Default for ServerLimits {
    fn default() -> Self {
        ServerLimits {
            max_connections: MAX_CONNECTIONS,
            asr_workers: ASR_WORKERS,
            asr_queue_jobs: ASR_QUEUE_JOBS,
            first_frame_timeout: FIRST_FRAME_TIMEOUT,
            frame_timeout: FRAME_TIMEOUT,
            idle_timeout: IDLE_TIMEOUT,
            max_pcm_bytes: MAX_PCM_BYTES,
            max_pcm_duration: Duration::from_secs(MAX_PCM_SECONDS),
            max_hello_frame_bytes: MAX_HELLO_FRAME_BYTES,
            write_queue_frames: WRITE_QUEUE_FRAMES,
            write_queue_bytes: WRITE_QUEUE_BYTES,
            gateway_port: None,
        }
    }
}

impl ServerLimits {
    fn sanitized(mut self) -> Self {
        self.max_connections = self.max_connections.clamp(1, 4096);
        self.asr_workers = self.asr_workers.clamp(1, 32);
        self.asr_queue_jobs = self.asr_queue_jobs.max(1);
        self.first_frame_timeout = self.first_frame_timeout.max(Duration::from_millis(1));
        self.frame_timeout = self.frame_timeout.max(Duration::from_millis(1));
        self.idle_timeout = self.idle_timeout.max(Duration::from_millis(1));
        self.max_pcm_bytes = self.max_pcm_bytes.max(1);
        self.max_pcm_duration = self.max_pcm_duration.max(Duration::from_millis(1));
        self.max_hello_frame_bytes = self.max_hello_frame_bytes.max(5);
        self.write_queue_frames = self.write_queue_frames.max(1);
        self.write_queue_bytes = self.write_queue_bytes.max(16);
        self
    }
}

/// The subset of `HELLO` that survives into the device table. The rest of the
/// frame (`sample_rate`, `channels`, `proto`, `app_version`, `client_version`)
/// is parsed for diagnostics; per-utterance `AUDIO_START` remains authoritative.
#[derive(Debug, Default)]
pub(crate) struct Hello {
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub platform: String,
    pub trigger_mode: String,
    pub sample_rate: u32,
    pub channels: u16,
    pub proto: u32,
    pub app_version: String,
    pub client_version: String,
    pub capabilities: Vec<String>,
    pub token: String,
}

impl Hello {
    pub(crate) fn has_capability(&self, cap: &str) -> bool {
        self.capabilities.iter().any(|c| c == cap)
    }

    /// One line of `HELLO` diagnostics for the device list. Empty when the
    /// client never handshook.
    fn summary(&self) -> String {
        if self.proto == 0 && self.app_version.is_empty() && self.client_version.is_empty() {
            return String::new();
        }
        let mut parts = Vec::new();
        if self.proto > 0 {
            parts.push(format!("proto{}", self.proto));
        }
        if self.sample_rate > 0 {
            parts.push(format!("{}Hz/{}ch", self.sample_rate, self.channels.max(1)));
        }
        let ver = if !self.client_version.is_empty() {
            &self.client_version
        } else {
            &self.app_version
        };
        if !ver.is_empty() {
            parts.push(format!("v{ver}"));
        }
        parts.join(" ")
    }
}

/// Trims and truncates to `max_bytes` bytes on a UTF-8 character boundary.
pub(crate) fn clip(s: &str, max_bytes: usize) -> String {
    let trimmed = s.trim();
    if trimmed.len() <= max_bytes {
        return trimmed.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !trimmed.is_char_boundary(end) {
        end -= 1;
    }
    trimmed[..end].to_string()
}

pub(crate) fn check_auth_token(expected: &str, provided: &str) -> bool {
    let exp = expected.trim();
    if exp.is_empty() {
        return true;
    }
    protocol::constant_time_eq(exp, provided.trim())
}

pub(crate) fn parse_hello(payload: &[u8]) -> Hello {
    #[derive(serde::Deserialize, Default)]
    struct Raw {
        #[serde(default)]
        device_id: String,
        #[serde(default)]
        device_name: String,
        #[serde(default)]
        device_type: String,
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
        #[serde(default)]
        client_version: String,
        #[serde(default)]
        capabilities: Vec<String>,
        #[serde(default)]
        token: String,
    }
    if payload.is_empty() {
        return Hello::default();
    }
    let Ok(raw) = serde_json::from_slice::<Raw>(payload) else {
        return Hello::default();
    };
    let capabilities: Vec<String> = raw
        .capabilities
        .into_iter()
        .take(32)
        .map(|c| clip(&c, 64))
        .filter(|c| !c.is_empty())
        .collect();
    Hello {
        device_id: clip(&raw.device_id, 128),
        device_name: clip(&raw.device_name, 128),
        device_type: clip(&raw.device_type, 64),
        platform: clip(&raw.platform, 128),
        trigger_mode: clip(&raw.trigger_mode, 128),
        sample_rate: raw.sample_rate,
        channels: raw.channels,
        proto: raw.proto,
        app_version: clip(&raw.app_version, 128),
        client_version: clip(&raw.client_version, 64),
        capabilities,
        token: clip(&raw.token, 256),
    }
}

pub(crate) fn server_state_value(state: &AppState) -> serde_json::Value {
    let snap = state.server_state_snapshot();
    serde_json::json!({
        "engine_ready": snap.engine_ready,
        "model": snap.model,
        "phase": snap.phase,
        "auto_inject": snap.auto_inject,
        "auto_enter": snap.auto_enter,
        "active_devices": snap.active_devices,
    })
}

pub(crate) fn hello_ack_value(shared: &ServerShared, session: &str) -> serde_json::Value {
    let cfg = shared.state.config();
    serde_json::json!({
        "ok": true,
        "session": session,
        "proto": PROTO_MAJOR,
        "proto_minor": PROTO_MINOR,
        "server": SERVER_NAME,
        "server_version": SERVER_VERSION,
        "capabilities": SERVER_CAPABILITIES,
        "ws_port": shared.gateway_port(),
        "auth_required": cfg.auth_required(),
        "state": server_state_value(&shared.state),
    })
}

/// Builds the `HELLO_ACK` body for TCP clients.
fn hello_ack(shared: &ServerShared, session: &str) -> Vec<u8> {
    hello_ack_value(shared, session).to_string().into_bytes()
}

pub(crate) fn hello_ack_error(err: &str, auth_required: bool) -> serde_json::Value {
    serde_json::json!({
        "ok": false,
        "err": err,
        "proto": PROTO_MAJOR,
        "proto_minor": PROTO_MINOR,
        "server": SERVER_NAME,
        "server_version": SERVER_VERSION,
        "auth_required": auth_required,
    })
}

fn hello_ack_error_bytes(err: &str, auth_required: bool) -> Vec<u8> {
    hello_ack_error(err, auth_required).to_string().into_bytes()
}

fn hello_too_large(payload_len: usize, limits: &ServerLimits) -> bool {
    payload_len.saturating_add(5) > limits.max_hello_frame_bytes
}

/// Magic UDP probe answered by the optional LAN discovery responder.
pub const DISCOVERY_MAGIC: &[u8] = b"AGENTDECK_DISCOVER_V1";

pub struct AudioServer {
    port: u16,
    gateway_port: Option<u16>,
    shared: Option<Arc<ServerShared>>,
    accept: Mutex<Option<JoinHandle<()>>>,
    gateway: Mutex<Option<crate::gateway::GatewayHandle>>,
    discovery: Mutex<Option<JoinHandle<()>>>,
    workers: Mutex<Vec<JoinHandle<()>>>,
    stop_lock: Mutex<()>,
    stopped: AtomicBool,
    start_error: Option<String>,
}

impl AudioServer {
    /// Compatibility entry point: binds synchronously and returns a handle.
    ///
    /// A bind failure cannot be reported by changing the return type without
    /// breaking `main.rs`, so it is recorded in [`AudioServer::start_error`]
    /// and in `AppState::last_inject`. New callers that want a `Result` should
    /// use [`AudioServer::try_start`].
    pub fn start(state: Arc<AppState>, port: u16) -> AudioServer {
        match Self::try_start(state, port) {
            Ok(server) => server,
            Err(message) => AudioServer::failed(port, message),
        }
    }

    /// Binds the listener (plus the HTTP/WS gateway when enabled in `config`)
    /// and spawns the accept/ASR threads, returning a diagnosable error on failure.
    pub fn try_start(state: Arc<AppState>, port: u16) -> Result<AudioServer, String> {
        let cfg = state.config();
        let limits = ServerLimits {
            gateway_port: if cfg.gateway_enabled {
                Some(cfg.gateway_port)
            } else {
                None
            },
            ..ServerLimits::default()
        };
        Self::try_start_with(state, port, limits)
    }

    /// Like [`AudioServer::try_start`] with explicit limits. Passing port `0`
    /// asks the OS for an ephemeral port; read it back with
    /// [`AudioServer::port`] / [`AudioServer::gateway_port`].
    pub fn try_start_with(
        state: Arc<AppState>,
        port: u16,
        limits: ServerLimits,
    ) -> Result<AudioServer, String> {
        let listener = match TcpListener::bind(("0.0.0.0", port)) {
            Ok(l) => l,
            Err(e) => {
                let message = format!("监听端口 {port} 失败: {e}");
                state.set_last_inject(message.clone());
                state.notify(Notify::Status);
                return Err(message);
            }
        };
        let actual_port = listener.local_addr().map(|a| a.port()).unwrap_or(port);
        let limits = limits.sanitized();
        let gateway_req = limits.gateway_port;
        let shared = Arc::new(ServerShared {
            state: state.clone(),
            jobs: JobQueue::new(limits.asr_queue_jobs),
            limits,
            running: AtomicBool::new(true),
            next_conn: AtomicU64::new(1),
            connections: Mutex::new(HashMap::new()),
            conn_threads: Mutex::new(HashMap::new()),
            subscribers: Mutex::new(HashMap::new()),
            last_broadcast_state: Mutex::new(String::new()),
            gateway_port: Mutex::new(None),
            asr_active: AtomicUsize::new(0),
            asr_peak: AtomicUsize::new(0),
        });

        // Use a weak pointer so AppState does not create an Arc cycle.
        let weak_shared = Arc::downgrade(&shared);
        state.set_state_broadcaster(Some(Arc::new(move || {
            if let Some(s) = weak_shared.upgrade() {
                s.broadcast_state();
            }
        })));

        let mut workers = Vec::new();
        for index in 0..shared.limits.asr_workers {
            let worker_shared = shared.clone();
            match thread::Builder::new()
                .name(format!("agentdeck-asr-{index}"))
                .spawn(move || asr_worker(worker_shared))
            {
                Ok(handle) => workers.push(handle),
                Err(e) => {
                    shared.state.set_state_broadcaster(None);
                    shared.running.store(false, Ordering::Release);
                    shared.jobs.shutdown();
                    for handle in workers {
                        let _ = handle.join();
                    }
                    let message = format!("启动 ASR 工作线程失败: {e}");
                    shared.state.set_last_inject(message.clone());
                    shared.state.notify(Notify::Status);
                    return Err(message);
                }
            }
        }

        let accept_shared = shared.clone();
        let accept_handle = match thread::Builder::new()
            .name("agentdeck-net".into())
            .spawn(move || accept_loop(accept_shared, listener))
        {
            Ok(handle) => handle,
            Err(e) => {
                shared.state.set_state_broadcaster(None);
                shared.running.store(false, Ordering::Release);
                shared.jobs.shutdown();
                for handle in workers {
                    let _ = handle.join();
                }
                let message = format!("启动监听线程失败: {e}");
                shared.state.set_last_inject(message.clone());
                shared.state.notify(Notify::Status);
                return Err(message);
            }
        };

        let gateway_handle = if let Some(gw_port) = gateway_req {
            match crate::gateway::GatewayHandle::start(shared.clone(), gw_port) {
                Ok(gw) => {
                    crate::win::log::info(&format!("HTTP/WS 网关已监听 0.0.0.0:{}", gw.port));
                    Some(gw)
                }
                Err(e) => {
                    crate::win::log::warn(&format!("{e}（TCP 监听仍继续运行）"));
                    shared.state.set_last_inject(e);
                    shared.state.notify(Notify::Status);
                    None
                }
            }
        } else {
            None
        };
        let actual_gw_port = gateway_handle.as_ref().map(|g| g.port);

        let discovery_handle = match UdpSocket::bind(("0.0.0.0", actual_port)) {
            Ok(sock) => {
                let _ = sock.set_read_timeout(Some(Duration::from_millis(200)));
                let running = shared.clone();
                let tcp_port = actual_port;
                thread::Builder::new()
                    .name("agentdeck-discovery".into())
                    .spawn(move || discovery_loop(running, sock, tcp_port, actual_gw_port))
                    .ok()
            }
            Err(e) => {
                crate::win::log::warn(&format!("UDP 自动发现绑定端口 {actual_port} 失败（忽略）: {e}"));
                None
            }
        };

        shared.state.set_net_listening(true);
        shared.state.notify(Notify::Status);

        Ok(AudioServer {
            port: actual_port,
            gateway_port: actual_gw_port,
            shared: Some(shared),
            accept: Mutex::new(Some(accept_handle)),
            gateway: Mutex::new(gateway_handle),
            discovery: Mutex::new(discovery_handle),
            workers: Mutex::new(workers),
            stop_lock: Mutex::new(()),
            stopped: AtomicBool::new(false),
            start_error: None,
        })
    }

    fn failed(port: u16, message: String) -> AudioServer {
        AudioServer {
            port,
            gateway_port: None,
            shared: None,
            accept: Mutex::new(None),
            gateway: Mutex::new(None),
            discovery: Mutex::new(None),
            workers: Mutex::new(Vec::new()),
            stop_lock: Mutex::new(()),
            stopped: AtomicBool::new(true),
            start_error: Some(message),
        }
    }

    /// Stops accepting, kicks every live connection, and joins the accept
    /// thread, gateway listener, all connection/writer threads and all ASR
    /// workers. Idempotent and safe to call from `Drop` or several threads at once.
    pub fn stop(&self) {
        let _guard = self.stop_lock.lock().unwrap_or_else(|e| e.into_inner());
        if self.stopped.load(Ordering::Acquire) {
            return;
        }
        if let Some(shared) = &self.shared {
            shared.state.set_net_listening(false);
            shared.state.set_state_broadcaster(None);
            shared.running.store(false, Ordering::Release);
            shared.state.notify(Notify::Status);
            {
                let connections = shared.connections.lock().unwrap_or_else(|e| e.into_inner());
                for entry in connections.values() {
                    entry.cancel.store(true, Ordering::Release);
                    let _ = entry.stream.shutdown(Shutdown::Both);
                }
            }
            // Unblock `accept` on both TCP and gateway listeners.
            let _ = TcpStream::connect(("127.0.0.1", self.port));
            if let Some(gw) = self.gateway.lock().unwrap_or_else(|e| e.into_inner()).take() {
                gw.stop();
            }
            if let Some(handle) = self.accept.lock().unwrap_or_else(|e| e.into_inner()).take() {
                let _ = handle.join();
            }
            if let Some(handle) = self
                .discovery
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .take()
            {
                let _ = handle.join();
            }

            // Join every connection thread. Threads remove their own map entry
            // as their final action, so keep draining until both the handle map
            // and the live-connection map are empty.
            loop {
                let handles: Vec<JoinHandle<()>> = {
                    let mut map = shared
                        .conn_threads
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    map.drain().map(|(_, handle)| handle).collect()
                };
                for handle in handles {
                    let _ = handle.join();
                }
                let (connections_empty, threads_left) = {
                    let connections = shared.connections.lock().unwrap_or_else(|e| e.into_inner());
                    let threads_left = !shared
                        .conn_threads
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .is_empty();
                    (connections.is_empty(), threads_left)
                };
                if connections_empty && !threads_left {
                    break;
                }
                if !connections_empty {
                    let connections = shared.connections.lock().unwrap_or_else(|e| e.into_inner());
                    for entry in connections.values() {
                        entry.cancel.store(true, Ordering::Release);
                        let _ = entry.stream.shutdown(Shutdown::Both);
                    }
                }
                thread::sleep(Duration::from_millis(2));
            }

            // Drop queued jobs (their results can no longer be delivered) and
            // let workers finish the at-most-two running jobs, then join them.
            shared.jobs.shutdown();
            let workers: Vec<JoinHandle<()>> = self
                .workers
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .drain(..)
                .collect();
            for handle in workers {
                let _ = handle.join();
            }
        }
        self.stopped.store(true, Ordering::Release);
    }

    /// The port actually bound (useful when started with port `0`).
    pub fn port(&self) -> u16 {
        self.port
    }

    /// The HTTP/WS gateway port actually bound, if enabled and started.
    pub fn gateway_port(&self) -> Option<u16> {
        self.gateway_port
    }

    /// True between a successful start and `stop`.
    pub fn is_running(&self) -> bool {
        self.shared
            .as_ref()
            .is_some_and(|shared| shared.running.load(Ordering::Acquire))
            && !self.stopped.load(Ordering::Acquire)
    }

    /// Why [`AudioServer::start`] failed to bind/spawn, when it did.
    pub fn start_error(&self) -> Option<&str> {
        self.start_error.as_deref()
    }

    /// Number of currently accepted connections (including handshaking ones).
    pub fn active_connections(&self) -> usize {
        self.shared
            .as_ref()
            .map(|shared| {
                shared
                    .connections
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .len()
            })
            .unwrap_or(0)
    }

    /// Number of ASR jobs running right now (never above the worker count).
    pub fn active_asr(&self) -> usize {
        self.shared
            .as_ref()
            .map(|shared| shared.asr_active.load(Ordering::Acquire))
            .unwrap_or(0)
    }

    /// High-water mark of concurrent ASR jobs over this server's lifetime.
    pub fn peak_asr(&self) -> usize {
        self.shared
            .as_ref()
            .map(|shared| shared.asr_peak.load(Ordering::Acquire))
            .unwrap_or(0)
    }
}

impl Drop for AudioServer {
    fn drop(&mut self) {
        self.stop();
    }
}

pub(crate) struct ConnEntry {
    /// Shared with the reader/writer threads; `shutdown` from here wakes both.
    pub(crate) stream: Arc<TcpStream>,
    /// Polled by the reader while blocked so kick/stop is prompt even when
    /// `shutdown` does not wake a blocked Winsock `recv`.
    pub(crate) cancel: Arc<AtomicBool>,
}

#[derive(Clone)]
pub(crate) enum Subscriber {
    Tcp(Outbound),
    Ws(crate::gateway::WsOutbound),
}

pub(crate) struct ServerShared {
    pub(crate) state: Arc<AppState>,
    pub(crate) limits: ServerLimits,
    pub(crate) running: AtomicBool,
    pub(crate) next_conn: AtomicU64,
    pub(crate) connections: Mutex<HashMap<ConnectionId, ConnEntry>>,
    pub(crate) conn_threads: Mutex<HashMap<ConnectionId, JoinHandle<()>>>,
    pub(crate) subscribers: Mutex<HashMap<ConnectionId, Subscriber>>,
    last_broadcast_state: Mutex<String>,
    gateway_port: Mutex<Option<u16>>,
    pub(crate) jobs: JobQueue,
    asr_active: AtomicUsize,
    asr_peak: AtomicUsize,
}

impl ServerShared {
    pub(crate) fn set_gateway_port(&self, port: Option<u16>) {
        *self.gateway_port.lock().unwrap_or_else(|e| e.into_inner()) = port;
    }

    pub(crate) fn gateway_port(&self) -> Option<u16> {
        *self.gateway_port.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Broadcasts `SERVER_STATE` to every TCP/WS client that explicitly
    /// declared the `"state_sync"` capability. Deduplicates identical JSON so
    /// repeated `Notify::Status` repaints never spam clients.
    pub(crate) fn broadcast_state(&self) {
        if !self.running.load(Ordering::Acquire) {
            return;
        }
        let payload = server_state_value(&self.state);
        let serialized = payload.to_string();
        {
            let mut last = self
                .last_broadcast_state
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if *last == serialized {
                return;
            }
            *last = serialized.clone();
        }

        let subs: Vec<Subscriber> = self
            .subscribers
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        if subs.is_empty() {
            return;
        }
        let mut ws_msg = payload;
        ws_msg["type"] = serde_json::json!("server_state");
        for sub in subs {
            match sub {
                Subscriber::Tcp(out) => {
                    let _ = out.send(FRAME_SERVER_STATE, serialized.as_bytes());
                }
                Subscriber::Ws(out) => {
                    let _ = out.send_json(&ws_msg);
                }
            }
        }
    }
}

fn discovery_loop(
    shared: Arc<ServerShared>,
    sock: UdpSocket,
    tcp_port: u16,
    gateway_port: Option<u16>,
) {
    let mut buf = [0u8; 256];
    while shared.running.load(Ordering::Acquire) {
        match sock.recv_from(&mut buf) {
            Ok((n, src)) => {
                if n == DISCOVERY_MAGIC.len() && &buf[..n] == DISCOVERY_MAGIC {
                    let cfg = shared.state.config();
                    let mut reply = serde_json::json!({
                        "proto": PROTO_MAJOR,
                        "proto_minor": PROTO_MINOR,
                        "server": SERVER_NAME,
                        "server_version": SERVER_VERSION,
                        "port": tcp_port,
                        "auth_required": cfg.auth_required(),
                        "capabilities": SERVER_CAPABILITIES,
                    });
                    if let Some(gw) = gateway_port {
                        reply["gateway_port"] = serde_json::json!(gw);
                    }
                    let _ = sock.send_to(reply.to_string().as_bytes(), src);
                }
            }
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            Err(_) => {
                if !shared.running.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
    }
}

fn accept_loop(shared: Arc<ServerShared>, listener: TcpListener) {
    while shared.running.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((stream, _)) => {
                if !shared.running.load(Ordering::Acquire) {
                    let _ = stream.shutdown(Shutdown::Both);
                    break;
                }
                let _ = stream.set_nodelay(true);
                let stream = Arc::new(stream);
                let cancel = Arc::new(AtomicBool::new(false));
                let conn_id = ConnectionId(shared.next_conn.fetch_add(1, Ordering::Relaxed));
                let accepted = {
                    let mut connections =
                        shared.connections.lock().unwrap_or_else(|e| e.into_inner());
                    if connections.len() >= shared.limits.max_connections {
                        false
                    } else {
                        connections.insert(
                            conn_id,
                            ConnEntry {
                                stream: stream.clone(),
                                cancel: cancel.clone(),
                            },
                        );
                        true
                    }
                };
                if !accepted {
                    // Over the connection cap: close immediately instead of
                    // spawning an unbounded number of threads.
                    let _ = stream.shutdown(Shutdown::Both);
                    continue;
                }

                let thread_shared = shared.clone();
                let thread_stream = stream.clone();
                let thread_cancel = cancel.clone();
                let spawned = thread::Builder::new()
                    .name(format!("agentdeck-conn-{}", conn_id.0))
                    .spawn(move || {
                        serve_connection(
                            thread_shared.clone(),
                            conn_id,
                            thread_stream,
                            thread_cancel,
                        );
                        thread_shared
                            .connections
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                        thread_shared
                            .conn_threads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                    });
                match spawned {
                    Ok(handle) => {
                        let mut map = shared
                            .conn_threads
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        // Reap handles from earlier connections that already
                        // finished before they could remove themselves.
                        map.retain(|_, handle| !handle.is_finished());
                        map.insert(conn_id, handle);
                    }
                    Err(_) => {
                        shared
                            .connections
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&conn_id);
                        let _ = stream.shutdown(Shutdown::Both);
                    }
                }
            }
            Err(_) => {
                if !shared.running.load(Ordering::Acquire) {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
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

/// Auto-generated identity for a v1 client (or a HELLO without `device_id`).
/// Derived from the connection id, so several clients behind the same NAT/IP
/// never collide.
pub(crate) fn anon_id(ip: &str, conn: ConnectionId) -> String {
    format!("anon-{ip}-{}", conn.0)
}

/// A bounded, single-writer outbound frame queue for one connection.
#[derive(Clone)]
pub(crate) struct Outbound {
    tx: SyncSender<Vec<u8>>,
    closed: Arc<AtomicBool>,
    queued_bytes: Arc<AtomicUsize>,
    max_queued_bytes: usize,
    cancel: Arc<AtomicBool>,
    stream: Arc<TcpStream>,
}

impl Outbound {
    /// Marks the queue closed, wakes the reader via `cancel`, and shuts the
    /// socket down so a stalled, silent peer cannot linger until idle timeout.
    fn fail(&self) {
        self.closed.store(true, Ordering::Release);
        self.cancel.store(true, Ordering::Release);
        let _ = self.stream.shutdown(Shutdown::Both);
    }

    /// Encodes and enqueues one complete frame. Never blocks: a full frame
    /// queue or a full byte budget tears the connection down instead of
    /// buffering without bound for a peer that does not read.
    fn send(&self, kind: u8, payload: &[u8]) -> bool {
        if self.closed.load(Ordering::Acquire) {
            return false;
        }
        let frame = protocol::encode(kind, payload);
        let len = frame.len();
        let mut current = self.queued_bytes.load(Ordering::Acquire);
        loop {
            let next = current.saturating_add(len);
            if next > self.max_queued_bytes {
                self.fail();
                return false;
            }
            match self.queued_bytes.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(actual) => current = actual,
            }
        }
        match self.tx.try_send(frame) {
            Ok(()) => true,
            Err(TrySendError::Full(_)) | Err(TrySendError::Disconnected(_)) => {
                self.queued_bytes.fetch_sub(len, Ordering::AcqRel);
                self.fail();
                false
            }
        }
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
    }
}

fn writer_loop(
    stream: Arc<TcpStream>,
    rx: Receiver<Vec<u8>>,
    closed: Arc<AtomicBool>,
    queued_bytes: Arc<AtomicUsize>,
    cancel: Arc<AtomicBool>,
) {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut out: &TcpStream = stream.as_ref();
    loop {
        match rx.recv_timeout(Duration::from_millis(25)) {
            Ok(frame) => {
                let len = frame.len();
                let result = out.write_all(&frame);
                queued_bytes.fetch_sub(len, Ordering::AcqRel);
                if result.is_err() {
                    break;
                }
            }
            Err(RecvTimeoutError::Timeout) => {
                if closed.load(Ordering::Acquire) {
                    break;
                }
            }
            Err(RecvTimeoutError::Disconnected) => break,
        }
    }
    // If writing failed, wake the reader so the connection is torn down.
    cancel.store(true, Ordering::Release);
    let _ = stream.shutdown(Shutdown::Both);
}

fn finish_connection(outbound: &Outbound, stream: &Arc<TcpStream>, writer: JoinHandle<()>) {
    outbound.close();
    let _ = stream.shutdown(Shutdown::Both);
    let _ = writer.join();
}

/// Closes the outbound queue, waits for the writer thread to flush already
/// queued frames (such as a final `HELLO_ACK {ok:false}`), then shuts down.
fn flush_and_finish_connection(
    outbound: &Outbound,
    stream: &Arc<TcpStream>,
    writer: JoinHandle<()>,
) {
    outbound.close();
    let _ = writer.join();
    let _ = stream.shutdown(Shutdown::Both);
}

pub(crate) fn kick_connection(shared: &ServerShared, conn: ConnectionId) {
    let entry = {
        let connections = shared.connections.lock().unwrap_or_else(|e| e.into_inner());
        connections
            .get(&conn)
            .map(|entry| (entry.stream.clone(), entry.cancel.clone()))
    };
    if let Some((stream, cancel)) = entry {
        cancel.store(true, Ordering::Release);
        let _ = stream.shutdown(Shutdown::Both);
    }
}

fn result_error(outbound: &Outbound, err: &str) -> bool {
    let body = serde_json::json!({
        "ok": false,
        "text": "",
        "ms": 0,
        "err": err,
    })
    .to_string();
    outbound.send(FRAME_RESULT, body.as_bytes())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum PcmLimit {
    Bytes,
    Duration,
}

/// Checks the per-utterance PCM budget before appending. `total_bytes` is the
/// length including the frame about to be appended.
pub(crate) fn pcm_limit_violation(
    total_bytes: usize,
    audio: AudioStart,
    limits: &ServerLimits,
) -> Option<PcmLimit> {
    if total_bytes > limits.max_pcm_bytes {
        return Some(PcmLimit::Bytes);
    }
    let bytes_per_second = audio.rate as u128 * audio.channels as u128 * 2;
    if bytes_per_second == 0 {
        return None;
    }
    let max_ms = limits.max_pcm_duration.as_millis();
    if (total_bytes as u128) * 1000 > max_ms * bytes_per_second {
        return Some(PcmLimit::Duration);
    }
    None
}

pub(crate) fn pcm_limit_message(limit: PcmLimit, limits: &ServerLimits) -> String {
    match limit {
        PcmLimit::Bytes => format!("音频数据超过上限（{} 字节）", limits.max_pcm_bytes),
        PcmLimit::Duration => {
            let secs = limits.max_pcm_duration.as_secs();
            if secs >= 1 {
                format!("音频超过 {secs} 秒上限")
            } else {
                format!("音频超过 {} 毫秒上限", limits.max_pcm_duration.as_millis())
            }
        }
    }
}

/// Shared execution path for remote key actions (TCP, WS, HTTP).
pub(crate) fn execute_key_action(state: &AppState, key: KeyAction, repeat: u32) -> Result<String, String> {
    if !state.toggles.auto_inject() {
        let msg = format!("跳过远程按键 {}（自动上屏已关闭）", key.label());
        crate::win::log::info(&msg);
        state.set_last_inject(msg.clone());
        state.notify(Notify::Status);
        return Err(msg);
    }
    match crate::win::inject::send_key_action(key, repeat) {
        Ok(msg) => {
            crate::win::log::info(&msg);
            state.record_key_pulse();
            if let Some(ch) = key.unicode_text() {
                let preview = ch.repeat(repeat as usize);
                state.record_inject_event(true, false, msg.clone(), msg.clone(), preview);
            } else {
                state.set_last_inject(msg.clone());
            }
            state.notify(Notify::Status);
            Ok(msg)
        }
        Err(err) => {
            let full = format!("远程按键未执行: {err}");
            crate::win::log::warn(&full);
            state.record_inject_event(false, true, short_key_error(&err), full.clone(), "");
            state.notify(Notify::Status);
            Err(err)
        }
    }
}

/// Shared execution path for direct text injection (`0x0B TEXT_ACTION`, WS
/// `text_action`, HTTP `POST /api/v1/text`). Bypasses ASR while still
/// enforcing `auto_inject`, the mutex, and all 5 foreground safety guards.
pub(crate) fn execute_text_action(
    state: &AppState,
    text: &str,
    enter: bool,
    source: &str,
    origin: &str,
) -> (bool, String, String) {
    let cfg = state.config();
    let (ok, summary, err) = if state.toggles.auto_inject() {
        let policy = crate::win::inject::InjectPolicy {
            auto_enter: enter || state.toggles.auto_enter(),
            restore_delay_ms: cfg.restore_delay_ms,
            paste_delay_ms: cfg.paste_delay_ms,
            ctrl_shift_v_apps: &cfg.ctrl_shift_v_apps,
            direct_apps: &cfg.direct_apps,
            paste_apps: &cfg.paste_apps,
            enter_apps: &cfg.enter_apps,
        };
        let report = crate::win::inject::deliver_with_policy(
            windows::Win32::Foundation::HWND::default(),
            text,
            &policy,
        );
        let full = report.summary();
        let short = report.short_summary();
        crate::win::log::info(&full);
        let preview = if report.delivered {
            text.trim().to_string()
        } else {
            String::new()
        };
        state.record_inject_event(report.delivered, !report.delivered, short, full.clone(), preview);
        let err = if report.delivered {
            String::new()
        } else {
            report.note
        };
        (report.delivered, full, err)
    } else {
        let msg = format!("跳过直输文本（自动上屏已关闭）: {text}");
        crate::win::log::info(&msg);
        state.set_last_inject(msg.clone());
        (false, msg.clone(), "自动上屏已关闭".to_string())
    };

    state.store.add(crate::store::Record {
        id: 0,
        at: std::time::SystemTime::now(),
        source: source.to_string(),
        origin: origin.to_string(),
        model: "direct".to_string(),
        raw: text.to_string(),
        text: text.to_string(),
        err: err.clone(),
        elapsed_ms: 0,
        audio_ms: 0,
        rate: audio::TARGET_SAMPLE_RATE,
        channels: 1,
        pcm: Vec::new(),
    });
    state.notify(Notify::History);
    state.notify(Notify::Status);
    (ok, summary, err)
}

/// Shared execution path for `0x0E IMAGE_ACTION` and HTTP `POST /api/v1/image`.
pub(crate) fn execute_image_action(
    state: &AppState,
    image_bytes: &[u8],
    meta: &ImageMeta,
    source: &str,
    origin: &str,
) -> (crate::win::inject::ImageInjectReport, i64) {
    let started = Instant::now();
    let cfg = state.config();
    let mode = crate::win::inject::ImagePasteMode::parse(&cfg.image_paste_mode);
    let report = crate::win::inject::inject_image(
        image_bytes,
        mode,
        state.toggles.auto_inject(),
        cfg.paste_delay_ms,
    );
    let elapsed_ms = started.elapsed().as_millis() as i64;

    if report.ok {
        let preview = if report.pasted {
            "已贴图".to_string()
        } else {
            "图片已存入剪贴板".to_string()
        };
        let flash_ms = if report.pasted { 1500 } else { 3500 };
        let detail = if meta.filename.is_empty() {
            format!("{} ({}x{})", report.summary, report.width, report.height)
        } else {
            format!(
                "{} · {} ({}x{})",
                report.summary, meta.filename, report.width, report.height
            )
        };
        crate::win::log::info(&detail);
        state.record_inject_event_with_flash(
            true,
            false,
            report.summary.clone(),
            detail.clone(),
            preview,
            flash_ms,
        );
        if !report.pasted && report.clipboard && !cfg.mini_window_enabled {
            state.queue_balloon("AgentDeck", "图片已存入剪贴板，可随时 Ctrl+V 粘贴");
        }
        let label = if meta.filename.is_empty() {
            format!("[图片 {}x{}] {}", report.width, report.height, report.summary)
        } else {
            format!(
                "[图片 {} {}x{}] {}",
                meta.filename, report.width, report.height, report.summary
            )
        };
        state.store.add(crate::store::Record {
            id: 0,
            at: std::time::SystemTime::now(),
            source: source.to_string(),
            origin: origin.to_string(),
            model: "image".to_string(),
            raw: label.clone(),
            text: label,
            err: String::new(),
            elapsed_ms,
            audio_ms: 0,
            rate: audio::TARGET_SAMPLE_RATE,
            channels: 1,
            pcm: Vec::new(),
        });
        state.notify(Notify::History);
    } else {
        crate::win::log::warn(&report.summary);
        state.record_inject_event(false, true, "图片失败", report.summary.clone(), "");
    }
    state.notify(Notify::Status);
    (report, elapsed_ms)
}

/// Shared execution path for `0x0D CONTROL`, WS `control`, and HTTP
/// `POST /api/v1/control`. Persists toggle changes to `config.toml`, notifies
/// the GUI/tray/mini-window, and broadcasts `SERVER_STATE`.
pub(crate) fn execute_control(state: &AppState, op: ControlOp) -> Result<serde_json::Value, String> {
    match op {
        ControlOp::SetAutoInject(on) => {
            state.toggles.set_auto_inject(on);
            state.mutate_config(|c| c.auto_inject = on)?;
            state.notify(Notify::Status);
            state.notify_state_changed();
        }
        ControlOp::SetAutoEnter(on) => {
            state.toggles.set_auto_enter(on);
            state.mutate_config(|c| c.auto_enter = on)?;
            state.notify(Notify::Status);
            state.notify_state_changed();
        }
        ControlOp::GetState => {}
    }
    Ok(server_state_value(state))
}

/// Registers (or updates) the device slot for `conn`, returning the previous
/// connection that owned the slot when it was a different connection.
#[allow(clippy::too_many_arguments)]
pub(crate) fn register_session(
    state: &AppState,
    conn: ConnectionId,
    id: &str,
    hello: &Hello,
    ip: &str,
    transport: &str,
    handshaked: bool,
    recording: bool,
) -> Option<ConnectionId> {
    let now = Instant::now();
    let existing = state
        .device_snapshot()
        .sessions
        .into_iter()
        .find(|d| d.device_id == id);
    let session = DeviceSession {
        connection_id: conn,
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
        device_type: hello.device_type.clone(),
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
        capabilities: hello.capabilities.clone(),
        transport: transport.to_string(),
        remote: ip.to_string(),
        connected_at: existing.as_ref().map(|d| d.connected_at).unwrap_or(now),
        last_seen: now,
        handshaked,
        recording,
        detail: hello.summary(),
        utterances: existing.as_ref().map(|d| d.utterances).unwrap_or(0),
    };
    let previous_owner = state.replace_device(session);
    state.notify(Notify::Devices);
    previous_owner
}

#[cfg(test)]
fn register(
    state: &AppState,
    conn: ConnectionId,
    id: &str,
    hello: &Hello,
    ip: &str,
    handshaked: bool,
    recording: bool,
) -> Option<ConnectionId> {
    register_session(state, conn, id, hello, ip, "tcp", handshaked, recording)
}

fn serve_connection(
    shared: Arc<ServerShared>,
    conn: ConnectionId,
    stream: Arc<TcpStream>,
    cancel: Arc<AtomicBool>,
) {
    let limits = &shared.limits;

    // --- single writer thread, bounded queue ---------------------------------
    let (tx, rx) = mpsc::sync_channel::<Vec<u8>>(limits.write_queue_frames);
    let closed = Arc::new(AtomicBool::new(false));
    let queued_bytes = Arc::new(AtomicUsize::new(0));
    let writer_stream = stream.clone();
    let writer_closed = closed.clone();
    let writer_queued = queued_bytes.clone();
    let writer_cancel = cancel.clone();
    let writer = match thread::Builder::new()
        .name(format!("agentdeck-tx-{}", conn.0))
        .spawn(move || {
            writer_loop(
                writer_stream,
                rx,
                writer_closed,
                writer_queued,
                writer_cancel,
            )
        }) {
        Ok(handle) => handle,
        Err(_) => {
            let _ = stream.shutdown(Shutdown::Both);
            return;
        }
    };
    let outbound = Outbound {
        tx,
        closed: closed.clone(),
        queued_bytes: queued_bytes.clone(),
        max_queued_bytes: limits.write_queue_bytes,
        cancel: cancel.clone(),
        stream: stream.clone(),
    };

    let ip = peer_ip(&stream);
    let accepted_at = Instant::now();
    let mut reader: &TcpStream = stream.as_ref();

    // --- first frame decides handshake vs v1 compatibility mode --------------
    // The 3 s budget covers the whole first frame (not each byte), so a
    // dribbled HELLO cannot keep a half-open connection alive.
    let first = match protocol::read_frame_timed_cancellable(
        &mut reader,
        accepted_at + limits.first_frame_timeout,
        limits.first_frame_timeout,
        Some(accepted_at + limits.first_frame_timeout),
        Some(&cancel),
    ) {
        Ok(Some(frame)) => frame,
        _ => {
            finish_connection(&outbound, &stream, writer);
            return;
        }
    };

    let mut hello = Hello::default();
    let mut session_id: String;
    let mut pending: Option<Frame> = None;
    let authenticated = !shared.state.config().auth_required();

    if first.kind == FRAME_HELLO {
        if hello_too_large(first.payload.len(), limits) {
            if !authenticated {
                let _ = outbound.send(
                    FRAME_HELLO_ACK,
                    &hello_ack_error_bytes("unauthorized", true),
                );
                flush_and_finish_connection(&outbound, &stream, writer);
                return;
            }
            // HELLO too large: reject the handshake but stay connected in v1
            // compatibility mode (spec: ok=false means "degrade", not "drop").
            let _ = outbound.send(
                FRAME_HELLO_ACK,
                &hello_ack_error_bytes("HELLO frame exceeds the 4 KiB limit", false),
            );
            session_id = anon_id(&ip, conn);
            register_session(
                &shared.state,
                conn,
                &session_id,
                &hello,
                &ip,
                "tcp",
                false,
                false,
            );
        } else {
            hello = parse_hello(&first.payload);
            let cfg = shared.state.config();
            if cfg.auth_required() && !check_auth_token(&cfg.auth_token, &hello.token) {
                let _ = outbound.send(
                    FRAME_HELLO_ACK,
                    &hello_ack_error_bytes("unauthorized", true),
                );
                flush_and_finish_connection(&outbound, &stream, writer);
                return;
            }
            session_id = if hello.device_id.is_empty() {
                anon_id(&ip, conn)
            } else {
                hello.device_id.clone()
            };
            let wants_sync = hello.has_capability("state_sync");
            if let Some(old) = register_session(
                &shared.state,
                conn,
                &session_id,
                &hello,
                &ip,
                "tcp",
                true,
                false,
            ) {
                kick_connection(&shared, old);
            }
            if wants_sync {
                shared
                    .subscribers
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(conn, Subscriber::Tcp(outbound.clone()));
            }
            if !outbound.send(FRAME_HELLO_ACK, &hello_ack(&shared, &session_id)) {
                shared
                    .subscribers
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&conn);
                finish_connection(&outbound, &stream, writer);
                return;
            }
            if wants_sync {
                let st_bytes = server_state_value(&shared.state).to_string();
                let _ = outbound.send(FRAME_SERVER_STATE, st_bytes.as_bytes());
            }
        }
    } else if !authenticated {
        let _ = outbound.send(
            FRAME_HELLO_ACK,
            &hello_ack_error_bytes("unauthorized", true),
        );
        flush_and_finish_connection(&outbound, &stream, writer);
        return;
    } else {
        session_id = anon_id(&ip, conn);
        register_session(
            &shared.state,
            conn,
            &session_id,
            &hello,
            &ip,
            "tcp",
            false,
            false,
        );
        pending = Some(first);
    }

    // --- per-connection protocol state machine -------------------------------
    let in_flight = Arc::new(AtomicBool::new(false));
    let mut pcm: Vec<u8> = Vec::new();
    let mut audio = AudioStart::default();
    let mut adpcm = audio::ImaAdpcmDecoder::default();
    let mut recording = false;
    let mut pcm_overflow: Option<String> = None;
    let mut stray_pcm_reported = false;
    let mut compat_first_pcm = matches!(pending.as_ref().map(|f| f.kind), Some(FRAME_AUDIO_PCM));
    let mut last_level_update: Option<Instant> = None;

    let mut flush_before_close = false;
    loop {
        let frame = match pending.take() {
            Some(frame) => frame,
            None => {
                let wait_started = Instant::now();
                match protocol::read_frame_timed_cancellable(
                    &mut reader,
                    wait_started + limits.idle_timeout,
                    limits.frame_timeout,
                    None,
                    Some(&cancel),
                ) {
                    Ok(Some(frame)) => frame,
                    _ => break,
                }
            }
        };

        // If a reconnect took over this session slot, stop immediately rather
        // than mutating someone else's state.
        if !shared.state.touch_connection(conn, &session_id, None) {
            break;
        }

        let mut keep_going = true;
        match frame.kind {
            FRAME_PING => {
                keep_going = outbound.send(FRAME_PONG, &frame.payload);
            }
            FRAME_HELLO => {
                // Late handshake / upgrade or re-handshake. It only updates the
                // device metadata and session id; any recording in progress
                // keeps its buffer, audio parameters and `recording` flag.
                if hello_too_large(frame.payload.len(), limits) {
                    let cfg = shared.state.config();
                    keep_going = outbound.send(
                        FRAME_HELLO_ACK,
                        &hello_ack_error_bytes(
                            "HELLO frame exceeds the 4 KiB limit",
                            cfg.auth_required(),
                        ),
                    );
                } else {
                    let late = parse_hello(&frame.payload);
                    let cfg = shared.state.config();
                    if cfg.auth_required() && !check_auth_token(&cfg.auth_token, &late.token) {
                        let _ = outbound.send(
                            FRAME_HELLO_ACK,
                            &hello_ack_error_bytes("unauthorized", true),
                        );
                        flush_before_close = true;
                        keep_going = false;
                    } else {
                        let new_id = if late.device_id.is_empty() {
                            session_id.clone()
                        } else {
                            late.device_id.clone()
                        };
                        if new_id != session_id {
                            shared.state.remove_device_if_owned(conn, &session_id);
                            session_id = new_id;
                        }
                        hello = late;
                        let wants_sync = hello.has_capability("state_sync");
                        if let Some(old) = register_session(
                            &shared.state,
                            conn,
                            &session_id,
                            &hello,
                            &ip,
                            "tcp",
                            true,
                            recording,
                        ) {
                            kick_connection(&shared, old);
                        }
                        if wants_sync {
                            shared
                                .subscribers
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .insert(conn, Subscriber::Tcp(outbound.clone()));
                        } else {
                            shared
                                .subscribers
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .remove(&conn);
                        }
                        keep_going =
                            outbound.send(FRAME_HELLO_ACK, &hello_ack(&shared, &session_id));
                        if keep_going && wants_sync {
                            let st_bytes = server_state_value(&shared.state).to_string();
                            keep_going = outbound.send(FRAME_SERVER_STATE, st_bytes.as_bytes());
                        }
                    }
                }
            }
            FRAME_AUDIO_START => {
                // Spec §4: a repeated AUDIO_START drops the unsubmitted buffer
                // and restarts counting without sending an extra error RESULT.
                audio = AudioStart::from_json(&frame.payload);
                adpcm = audio::ImaAdpcmDecoder::default();
                pcm.clear();
                recording = true;
                pcm_overflow = None;
                stray_pcm_reported = false;
                compat_first_pcm = false;
                last_level_update = None;
                if !shared.state.touch_connection(conn, &session_id, Some(true)) {
                    keep_going = false;
                } else {
                    shared.state.set_level(0.0, "录音中");
                    shared.state.notify(Notify::Devices);
                }
            }
            FRAME_AUDIO_CANCEL => {
                if frame.payload.len() > MAX_AUDIO_CANCEL_BYTES {
                    crate::win::log::warn(&format!(
                        "忽略超大 AUDIO_CANCEL 帧（{} 字节）",
                        frame.payload.len()
                    ));
                } else {
                    pcm.clear();
                    recording = false;
                    pcm_overflow = None;
                    stray_pcm_reported = false;
                    compat_first_pcm = false;
                    last_level_update = None;
                    audio = AudioStart::default();
                    adpcm = audio::ImaAdpcmDecoder::default();
                    shared.state.clear_recording(conn, &session_id);
                    shared.state.reconcile_phase();
                    shared.state.notify(Notify::Devices);
                }
            }
            FRAME_AUDIO_PCM => {
                if !recording && compat_first_pcm {
                    // Spec §2: a v1 client whose very first frame is AUDIO_PCM
                    // enters compatibility mode and records with defaults.
                    compat_first_pcm = false;
                    audio = AudioStart::default();
                    adpcm = audio::ImaAdpcmDecoder::default();
                    pcm.clear();
                    recording = true;
                    pcm_overflow = None;
                    stray_pcm_reported = false;
                    last_level_update = None;
                    if !shared.state.touch_connection(conn, &session_id, Some(true)) {
                        keep_going = false;
                    } else {
                        shared.state.set_level(0.0, "录音中");
                        shared.state.notify(Notify::Devices);
                    }
                }
                if !keep_going {
                    // Connection was superseded while starting compat recording.
                } else if !recording {
                    // PCM outside START..STOP is dropped. Report it once per
                    // stray run so a broken client cannot fill the write queue
                    // with one RESULT per PCM frame.
                    if !stray_pcm_reported && !frame.payload.is_empty() {
                        stray_pcm_reported = true;
                        keep_going = result_error(&outbound, "AUDIO_PCM 之前缺少 AUDIO_START");
                    }
                } else if pcm_overflow.is_some() {
                    // Already exceeded the per-utterance limit; discard the
                    // remaining PCM frames and report once on AUDIO_STOP.
                } else if !frame.payload.is_empty() {
                    let decoded_chunk;
                    let to_append: &[u8] = if audio.codec == AudioCodec::ImaAdpcm {
                        let mut tmp = Vec::new();
                        let res = if audio.adpcm_frame_header {
                            adpcm.decode_framed_packet(&frame.payload, &mut tmp)
                        } else {
                            adpcm.decode_stream_into(&frame.payload, &mut tmp);
                            Ok(())
                        };
                        if let Err(err) = res {
                            pcm.clear();
                            pcm_overflow = Some(err.to_string());
                            continue;
                        }
                        decoded_chunk = tmp;
                        &decoded_chunk
                    } else {
                        &frame.payload
                    };
                    let decoded_audio = AudioStart {
                        rate: audio.rate,
                        channels: audio.channels,
                        codec: AudioCodec::PcmS16Le,
                        adpcm_frame_header: false,
                        inject: audio.inject,
                    };
                    let total = pcm.len().saturating_add(to_append.len());
                    if let Some(limit) = pcm_limit_violation(total, decoded_audio, limits) {
                        pcm.clear();
                        pcm_overflow = Some(pcm_limit_message(limit, limits));
                    } else {
                        pcm.extend_from_slice(to_append);
                        let now = Instant::now();
                        if last_level_update
                            .map_or(true, |t| now.duration_since(t) >= LEVEL_NOTIFY_INTERVAL)
                        {
                            last_level_update = Some(now);
                            shared
                                .state
                                .set_level(level_of(&pcm, decoded_audio), "录音中");
                            shared.state.notify(Notify::Level);
                        }
                    }
                }
            }
            FRAME_AUDIO_STOP => {
                if !recording {
                    shared.state.reconcile_phase();
                    shared.state.notify(Notify::Devices);
                    keep_going = result_error(&outbound, "收到 AUDIO_STOP，但当前没有进行中的录音");
                } else {
                    recording = false;
                    compat_first_pcm = false;
                    stray_pcm_reported = false;
                    last_level_update = None;
                    let overflow = pcm_overflow.take();
                    let data = std::mem::take(&mut pcm);
                    let utterance_audio = audio;
                    audio = AudioStart::default();
                    adpcm = audio::ImaAdpcmDecoder::default();

                    if let Some(err) = overflow {
                        // Spec §4: overflow invalidates the utterance and is
                        // reported once when AUDIO_STOP arrives.
                        shared.state.clear_recording(conn, &session_id);
                        shared.state.reconcile_phase();
                        shared.state.notify(Notify::Devices);
                        keep_going = result_error(&outbound, &err);
                    } else if data.is_empty() {
                        // Empty STOP (including client cancel): reset to idle,
                        // never count an utterance, and still answer RESULT.
                        shared.state.clear_recording(conn, &session_id);
                        shared.state.reconcile_phase();
                        shared.state.notify(Notify::Devices);
                        keep_going = result_error(&outbound, "音频为空，未提交识别");
                    } else if in_flight
                        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                        .is_err()
                    {
                        // Per-connection limit: one ASR job in flight.
                        shared.state.clear_recording(conn, &session_id);
                        shared.state.reconcile_phase();
                        shared.state.notify(Notify::Devices);
                        keep_going = result_error(&outbound, "上一段音频仍在识别中，请稍后重试");
                    } else {
                        let origin = if hello.device_name.is_empty() {
                            ip.clone()
                        } else {
                            hello.device_name.clone()
                        };
                        let pending_guard = AsrPendingGuard::new(shared.state.clone());
                        let job = AsrJob {
                            state: shared.state.clone(),
                            sink: JobSink::Tcp(outbound.clone()),
                            in_flight: in_flight.clone(),
                            pending_guard,
                            pcm: data,
                            rate: utterance_audio.rate,
                            channels: utterance_audio.channels,
                            source: "net".into(),
                            origin,
                            inject: utterance_audio.inject,
                        };
                        match shared.jobs.try_push(job) {
                            Ok(()) => {
                                // Count the utterance only after it was accepted.
                                shared
                                    .state
                                    .touch_connection(conn, &session_id, Some(false));
                                shared.state.reconcile_phase();
                                shared.state.notify(Notify::Devices);
                            }
                            Err(_) => {
                                in_flight.store(false, Ordering::Release);
                                shared.state.clear_recording(conn, &session_id);
                                shared.state.reconcile_phase();
                                shared.state.notify(Notify::Devices);
                                keep_going = result_error(&outbound, "识别队列已满，请稍后重试");
                            }
                        }
                    }
                }
            }
            FRAME_KEY_ACTION => {
                if let Some(req) = KeyActionRequest::from_json(&frame.payload) {
                    let _ = execute_key_action(&shared.state, req.key, req.repeat);
                } else {
                    crate::win::log::warn(&format!(
                        "忽略非法 KEY_ACTION 帧（{} 字节）",
                        frame.payload.len()
                    ));
                }
            }
            FRAME_TEXT_ACTION => {
                let origin = if hello.device_name.is_empty() {
                    ip.clone()
                } else {
                    hello.device_name.clone()
                };
                match TextActionRequest::from_json(&frame.payload) {
                    Ok(req) => {
                        let (ok, _summary, err) = execute_text_action(
                            &shared.state,
                            &req.text,
                            req.enter,
                            "net",
                            &origin,
                        );
                        let body = serde_json::json!({
                            "ok": ok,
                            "text": req.text,
                            "ms": 0,
                            "err": err,
                        })
                        .to_string();
                        keep_going = outbound.send(FRAME_RESULT, body.as_bytes());
                    }
                    Err(err) => {
                        keep_going = result_error(&outbound, err);
                    }
                }
            }
            FRAME_CONTROL => match ControlOp::parse_json(&frame.payload) {
                Ok(op) => match execute_control(&shared.state, op) {
                    Ok(state_val) => {
                        keep_going = outbound
                            .send(FRAME_SERVER_STATE, state_val.to_string().as_bytes());
                    }
                    Err(err) => {
                        keep_going = result_error(&outbound, &err);
                    }
                },
                Err(err) => {
                    keep_going = result_error(&outbound, err);
                }
            },
            FRAME_IMAGE_ACTION => {
                let origin = if hello.device_name.is_empty() {
                    ip.clone()
                } else {
                    hello.device_name.clone()
                };
                match protocol::parse_image_action(&frame.payload) {
                    Ok((meta, img_bytes)) => {
                        let (report, elapsed_ms) = execute_image_action(
                            &shared.state,
                            img_bytes,
                            &meta,
                            "net",
                            &origin,
                        );
                        let body = serde_json::json!({
                            "ok": report.ok,
                            "action": "image",
                            "pasted": report.pasted,
                            "clipboard": report.clipboard,
                            "width": report.width,
                            "height": report.height,
                            "text": report.summary,
                            "ms": elapsed_ms,
                            "err": report.err,
                        })
                        .to_string();
                        keep_going = outbound.send(FRAME_RESULT, body.as_bytes());
                    }
                    Err(err) => {
                        let body = serde_json::json!({
                            "ok": false,
                            "action": "image",
                            "pasted": false,
                            "clipboard": false,
                            "text": "",
                            "ms": 0,
                            "err": err,
                        })
                        .to_string();
                        keep_going = outbound.send(FRAME_RESULT, body.as_bytes());
                    }
                }
            }
            // RESULT / PONG / SERVER_STATE are server-to-device; unknown frame
            // types are ignored on purpose so a future client can add one safely.
            _ => {}
        }
        if !keep_going {
            break;
        }
    }

    // Ownership-checked cleanup: a kicked old connection never removes the
    // slot that a newer connection with the same device_id now owns.
    shared
        .subscribers
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(&conn);
    shared.state.remove_device_if_owned(conn, &session_id);
    shared.state.reconcile_phase();
    shared.state.notify(Notify::Devices);
    if flush_before_close {
        flush_and_finish_connection(&outbound, &stream, writer);
    } else {
        finish_connection(&outbound, &stream, writer);
    }
}

// --- bounded ASR queue and worker pool --------------------------------------

/// Tracks a queued/running ASR job in `AppState` and reconciles the UI phase
/// when the job finishes, panics, or is dropped on queue-full/shutdown.
pub(crate) struct AsrPendingGuard {
    state: Arc<AppState>,
}

impl AsrPendingGuard {
    pub(crate) fn new(state: Arc<AppState>) -> Self {
        state.begin_asr();
        AsrPendingGuard { state }
    }
}

impl Drop for AsrPendingGuard {
    fn drop(&mut self) {
        self.state.end_asr();
        self.state.reconcile_phase();
        self.state.notify(Notify::Status);
    }
}

pub(crate) struct AsrResult {
    pub ok: bool,
    pub text: String,
    pub raw: String,
    pub ms: i64,
    pub injected: bool,
    pub summary: String,
    pub err: String,
}

pub(crate) enum JobSink {
    Tcp(Outbound),
    Ws(crate::gateway::WsOutbound),
    Oneshot(SyncSender<AsrResult>),
}

pub(crate) struct AsrJob {
    pub state: Arc<AppState>,
    pub sink: JobSink,
    pub in_flight: Arc<AtomicBool>,
    pub pending_guard: AsrPendingGuard,
    pub pcm: Vec<u8>,
    pub rate: u32,
    pub channels: u16,
    pub source: String,
    pub origin: String,
    pub inject: Option<bool>,
}

struct JobQueueInner {
    jobs: VecDeque<AsrJob>,
    closed: bool,
}

pub(crate) struct JobQueue {
    inner: Mutex<JobQueueInner>,
    not_empty: Condvar,
    capacity: usize,
}

impl JobQueue {
    fn new(capacity: usize) -> Self {
        JobQueue {
            inner: Mutex::new(JobQueueInner {
                jobs: VecDeque::new(),
                closed: false,
            }),
            not_empty: Condvar::new(),
            capacity: capacity.max(1),
        }
    }

    pub(crate) fn try_push(&self, job: AsrJob) -> Result<(), ()> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if inner.closed || inner.jobs.len() >= self.capacity {
            return Err(());
        }
        inner.jobs.push_back(job);
        self.not_empty.notify_one();
        Ok(())
    }

    fn pop(&self) -> Option<AsrJob> {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            if let Some(job) = inner.jobs.pop_front() {
                return Some(job);
            }
            if inner.closed {
                return None;
            }
            inner = self
                .not_empty
                .wait(inner)
                .unwrap_or_else(|e| e.into_inner());
        }
    }

    fn shutdown(&self) {
        let mut inner = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        inner.closed = true;
        inner.jobs.clear();
        self.not_empty.notify_all();
    }
}

fn asr_worker(shared: Arc<ServerShared>) {
    while let Some(job) = shared.jobs.pop() {
        if !shared.running.load(Ordering::Acquire) {
            drop(job);
            break;
        }
        let active = shared.asr_active.fetch_add(1, Ordering::AcqRel) + 1;
        shared.asr_peak.fetch_max(active, Ordering::AcqRel);

        // A panic in one utterance must not permanently shrink the worker pool
        // or leave the connection's in-flight flag stuck forever.
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let pipeline = crate::pipeline::Pipeline::new(job.state.clone());
            pipeline.run_with_inject(
                &job.pcm,
                job.rate,
                job.channels,
                &job.source,
                &job.origin,
                job.inject,
            )
        }));

        let res = match outcome {
            Ok(out) => {
                let empty_text = out.text.trim().is_empty();
                let mut err = out.reason;
                if err.is_empty() && (out.skipped || empty_text) {
                    err = if out.skipped {
                        "未识别到有效语音".to_string()
                    } else {
                        "识别结果为空".to_string()
                    };
                }
                let ok = !out.skipped && err.is_empty() && !empty_text;
                AsrResult {
                    ok,
                    text: out.text,
                    raw: out.raw,
                    ms: out.elapsed_ms,
                    injected: out.injected,
                    summary: out.summary,
                    err,
                }
            }
            Err(_) => {
                job.state
                    .record_inject_event(false, true, "识别异常", "识别过程异常", "");
                job.state.set_level_if_not_recording(0.0, "出错");
                AsrResult {
                    ok: false,
                    text: String::new(),
                    raw: String::new(),
                    ms: 0,
                    injected: false,
                    summary: "识别过程异常".into(),
                    err: "识别过程异常".into(),
                }
            }
        };
        // Release the pending ASR slot and reconcile the UI phase before
        // sending RESULT so the overlay clears promptly.
        drop(job.pending_guard);
        // Clear in_flight BEFORE enqueueing RESULT so a client that starts the
        // next utterance immediately on receipt never hits a spurious busy error.
        job.in_flight.store(false, Ordering::Release);
        match job.sink {
            JobSink::Tcp(out) => {
                let body = serde_json::json!({
                    "ok": res.ok,
                    "text": res.text,
                    "ms": res.ms,
                    "err": res.err,
                });
                out.send(FRAME_RESULT, body.to_string().as_bytes());
            }
            JobSink::Ws(out) => {
                let body = serde_json::json!({
                    "type": "result",
                    "ok": res.ok,
                    "text": res.text,
                    "raw": res.raw,
                    "ms": res.ms,
                    "injected": res.injected,
                    "summary": res.summary,
                    "err": res.err,
                });
                out.send_json(&body);
            }
            JobSink::Oneshot(tx) => {
                let _ = tx.try_send(res);
            }
        }
        shared.asr_active.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Peak-ish level for the meter: cheap, no FFT, good enough to show "the phone
/// is hearing something".
pub(crate) fn level_of(pcm: &[u8], audio: AudioStart) -> f32 {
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

fn short_key_error(err: &str) -> String {
    if err.contains("本工具自己的窗口") || err.contains("桌面/任务栏") || err.contains("全屏应用") || err.contains("UIPI") || err.contains("管理员权限")
    {
        "前台已拦截".into()
    } else if err.contains("前台窗口已变化") {
        "前台已变化".into()
    } else {
        "按键被拒绝".into()
    }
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
                "{} [{}{}] {}  {}{}  {}",
                d.display(),
                d.platform_label(),
                if d.transport.is_empty() || d.transport == "tcp" {
                    String::new()
                } else {
                    format!("/{}", d.transport)
                },
                d.remote,
                if d.handshaked { "v2" } else { "v1兼容" },
                if d.detail.is_empty() {
                    String::new()
                } else {
                    format!(" {}", d.detail)
                },
                if d.recording {
                    "● 录音中"
                } else {
                    "○ 空闲"
                }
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

fn ipv4_of(
    addr: &windows::Win32::Networking::WinSock::SOCKET_ADDRESS,
) -> Option<std::net::Ipv4Addr> {
    use windows::Win32::Networking::WinSock::{AF_INET, SOCKADDR_IN};
    let expected = std::mem::size_of::<SOCKADDR_IN>() as i32;
    let sa = addr.lpSockaddr;
    // Validate the length before dereferencing: a short or null sockaddr must
    // never be read as a full SOCKADDR_IN.
    if sa.is_null() || addr.iSockaddrLength < expected {
        return None;
    }
    if unsafe { (*sa).sa_family } != AF_INET {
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
    // `Vec<u64>` keeps the buffer aligned for `IP_ADAPTER_ADDRESSES_LH`
    // (a `Vec<u8>` only guarantees alignment 1, which made the pointer cast UB).
    let mut buf: Vec<u64> = Vec::new();
    let mut ok = false;

    // GetAdaptersAddresses reports the needed size on overflow; retry with the
    // updated size. If all attempts overflow, bail out rather than walking a
    // truncated table.
    for _ in 0..3 {
        let words = (size as usize).div_ceil(8).max(1);
        buf.clear();
        buf.resize(words, 0);
        let rc = unsafe {
            GetAdaptersAddresses(
                AF_INET.0 as u32,
                flags,
                None,
                Some(buf.as_mut_ptr() as *mut IP_ADAPTER_ADDRESSES_LH),
                &mut size,
            )
        };
        // 0 == NO_ERROR, 111 == ERROR_BUFFER_OVERFLOW.
        if rc == 0 {
            ok = true;
            break;
        }
        if rc != 111 {
            return Vec::new();
        }
    }
    if !ok || buf.is_empty() {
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
        let cfg = crate::config::Config {
            auto_inject: false,
            ..Default::default()
        };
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
        assert_eq!(
            parse_hello(br#"{"device_id":"a","future_field":42}"#).device_id,
            "a"
        );
    }

    #[test]
    fn hello_strings_are_clipped_to_a_sane_length() {
        let long = "x".repeat(500);
        let h = parse_hello(format!(r#"{{"device_id":"{long}"}}"#).as_bytes());
        assert_eq!(h.device_id.len(), 128);
        // Multi-byte characters are clipped on a char boundary, never mid-UTF-8.
        let wide = "汉".repeat(100);
        let h = parse_hello(format!(r#"{{"device_name":"{wide}"}}"#).as_bytes());
        assert!(h.device_name.len() <= 128);
        assert!(h.device_name.chars().all(|c| c == '汉'));
    }

    #[test]
    fn ack_is_always_ok_so_an_unknown_device_still_works() {
        let st = state();
        let shared = ServerShared {
            state: st,
            limits: ServerLimits::default(),
            running: AtomicBool::new(true),
            next_conn: AtomicU64::new(1),
            connections: Mutex::new(HashMap::new()),
            conn_threads: Mutex::new(HashMap::new()),
            subscribers: Mutex::new(HashMap::new()),
            last_broadcast_state: Mutex::new(String::new()),
            gateway_port: Mutex::new(Some(7802)),
            jobs: JobQueue::new(4),
            asr_active: AtomicUsize::new(0),
            asr_peak: AtomicUsize::new(0),
        };
        let ack = String::from_utf8(hello_ack(&shared, "dev")).unwrap();
        assert!(ack.contains("\"ok\":true"));
        assert!(ack.contains("\"session\":\"dev\""));
        assert!(ack.contains("\"proto_minor\":1"));
        assert!(ack.contains("\"ws_port\":7802"));
        let err = String::from_utf8(hello_ack_error_bytes("too big", false)).unwrap();
        assert!(err.contains("\"ok\":false"));
        assert!(err.contains("\"err\":\"too big\""));
    }

    #[test]
    fn anonymous_ids_are_unique_per_connection_even_on_the_same_ip() {
        assert_eq!(
            anon_id("192.168.1.101", ConnectionId(1)),
            "anon-192.168.1.101-1"
        );
        assert_ne!(
            anon_id("192.168.1.101", ConnectionId(1)),
            anon_id("192.168.1.101", ConnectionId(2))
        );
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
        register(&st, ConnectionId(1), "d1", &h, "192.168.1.101", true, false);
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.display(), "iPhone 4s");
        assert_eq!(d.platform_label(), "ios6");
        assert!(d.handshaked);
        assert_eq!(d.connection_id, ConnectionId(1));
    }

    #[test]
    fn a_v1_client_is_named_by_its_ip_and_marked_compatible() {
        let st = state();
        register(
            &st,
            ConnectionId(1),
            "anon-1.2.3.4-1",
            &Hello::default(),
            "1.2.3.4",
            false,
            false,
        );
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.display(), "1.2.3.4");
        assert_eq!(d.platform_label(), "unknown");
        assert!(!d.handshaked);
    }

    #[test]
    fn reconnecting_keeps_the_original_connect_time_and_count() {
        let st = state();
        let h = Hello {
            device_name: "phone".into(),
            ..Hello::default()
        };
        register(&st, ConnectionId(1), "d1", &h, "1.1.1.1", true, false);
        let first = st.device_snapshot().sessions[0].connected_at;
        st.touch_device("d1", Some(true));
        st.touch_device("d1", Some(false));
        let previous = register(&st, ConnectionId(2), "d1", &h, "1.1.1.1", true, false);
        assert_eq!(previous, Some(ConnectionId(1)));
        let d = &st.device_snapshot().sessions[0];
        assert_eq!(d.connected_at, first);
        assert_eq!(d.utterances, 1);
        assert_eq!(d.connection_id, ConnectionId(2));
    }

    #[test]
    fn hello_frame_limit_includes_the_five_byte_header() {
        let limits = ServerLimits::default();
        assert!(!hello_too_large(4096 - 5, &limits));
        assert!(hello_too_large(4096 - 4, &limits));
        assert!(hello_too_large(4096, &limits));
    }

    #[test]
    fn pcm_limit_enforces_both_60_seconds_and_16_mib() {
        let limits = ServerLimits::default();
        let audio = AudioStart::default(); // 16 kHz mono 16-bit = 32 000 B/s
        assert_eq!(pcm_limit_violation(1_920_000, audio, &limits), None);
        assert_eq!(
            pcm_limit_violation(1_920_002, audio, &limits),
            Some(PcmLimit::Duration)
        );
        // 48 kHz stereo is the largest allowed format: 60 s is 11.52 MB, so the
        // 16 MiB backstop is checked with a deliberately long duration limit.
        let wide = AudioStart {
            rate: 48_000,
            channels: 2,
            codec: AudioCodec::PcmS16Le,
            adpcm_frame_header: false,
            inject: None,
        };
        let long_only = ServerLimits {
            max_pcm_duration: Duration::from_secs(3600),
            ..ServerLimits::default()
        };
        assert_eq!(pcm_limit_violation(MAX_PCM_BYTES, wide, &long_only), None);
        assert_eq!(
            pcm_limit_violation(MAX_PCM_BYTES + 1, wide, &long_only),
            Some(PcmLimit::Bytes)
        );
    }

    #[test]
    fn pcm_limit_rejects_before_appending() {
        let limits = ServerLimits::default();
        let audio = AudioStart::default();
        assert!(pcm_limit_violation(42, audio, &limits).is_none());
        assert_eq!(
            pcm_limit_violation(MAX_PCM_BYTES + 1, audio, &limits),
            Some(PcmLimit::Bytes)
        );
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
        register(&st, ConnectionId(1), "d1", &h, "192.168.1.101", true, false);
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
            LanCandidate {
                ip: "172.17.224.1".into(),
                adapter: "vEthernet (WSL)".into(),
                physical: false,
            },
            LanCandidate {
                ip: "192.168.1.100".into(),
                adapter: "以太网".into(),
                physical: true,
            },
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

    #[test]
    fn ipv4_of_rejects_short_or_null_sockaddrs_before_dereferencing() {
        use windows::Win32::Networking::WinSock::{SOCKADDR_IN, SOCKET_ADDRESS};
        let null = SOCKET_ADDRESS {
            lpSockaddr: std::ptr::null_mut(),
            iSockaddrLength: std::mem::size_of::<SOCKADDR_IN>() as i32,
        };
        assert!(ipv4_of(&null).is_none());
        let mut storage = [0u64; 4];
        let short = SOCKET_ADDRESS {
            lpSockaddr: storage.as_mut_ptr() as *mut _,
            iSockaddrLength: 4,
        };
        assert!(ipv4_of(&short).is_none());
        let negative = SOCKET_ADDRESS {
            lpSockaddr: storage.as_mut_ptr() as *mut _,
            iSockaddrLength: -1,
        };
        assert!(ipv4_of(&negative).is_none());
    }
}
