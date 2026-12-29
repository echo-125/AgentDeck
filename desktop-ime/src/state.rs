//! Shared application state.
//!
//! The GUI runs on the main thread's message loop; every background worker
//! (network listener, mic capture, transcription) mutates this state and then
//! nudges the window with a `WM_APP` message. Nothing here touches Win32.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::config::Config;
use crate::engine::EngineManager;
use crate::store::Store;

/// Absolute window messages (WM_APP + offset). Match patterns need `const`
/// items, not expressions, so these are spelled out.
pub const MSG_NOTIFY: u32 = 0x8000 + 1;
/// Asks the window to re-apply its layout after a resize or DPI change.
pub const MSG_RELAYOUT: u32 = 0x8000 + 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(usize)]
pub enum Notify {
    Devices = 1,
    History = 2,
    Status = 3,
    Level = 4,
    Balloon = 5,
}

/// Identifies one accepted TCP connection. This is deliberately separate from
/// [`DeviceSession::device_id`]: a reconnecting device keeps its `device_id`
/// and session slot, but the old connection must never be able to mutate or
/// delete the slot that the new connection now owns.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct ConnectionId(pub u64);

impl std::fmt::Display for ConnectionId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "#{}", self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeviceSession {
    /// The connection that currently owns this session slot.
    pub connection_id: ConnectionId,
    pub device_id: String,
    pub device_name: String,
    /// Coarse device category reported in `HELLO.device_type` (e.g. `ios`/`android`/`web`/`mcu`/`bridge`).
    pub device_type: String,
    pub platform: String,
    pub trigger_mode: String,
    /// Capabilities advertised by the client during `HELLO`.
    pub capabilities: Vec<String>,
    /// Wire transport: `"tcp"`, `"ws"`, or `"http"`.
    pub transport: String,
    pub remote: String,
    pub connected_at: Instant,
    pub last_seen: Instant,
    /// False when the client never sent `HELLO` (v1-compatible mode).
    pub handshaked: bool,
    pub recording: bool,
    /// HELLO diagnostics (proto version, sample rate, app version).
    pub detail: String,
    /// Utterances completed on this connection.
    pub utterances: u64,
}

impl DeviceSession {
    pub fn has_capability(&self, cap: &str) -> bool {
        self.capabilities.iter().any(|c| c == cap)
    }

    pub fn platform_label(&self) -> &str {
        if self.platform.is_empty() {
            "unknown"
        } else {
            &self.platform
        }
    }

    pub fn display(&self) -> String {
        if self.device_name.is_empty() {
            self.remote.clone()
        } else {
            self.device_name.clone()
        }
    }

    pub fn is_active(&self, now: Instant) -> bool {
        self.recording || now.duration_since(self.last_seen) < Duration::from_secs(3)
    }
}

/// What the status bar and the device list need, snapshotted in one lock so the
/// two never disagree.
#[derive(Debug, Clone, Default)]
pub struct DeviceSnapshot {
    pub sessions: Vec<DeviceSession>,
    pub active: usize,
    pub recording: usize,
}

#[derive(Debug, Clone, Default)]
pub struct LevelState {
    /// 0.0–1.0, smoothed RMS of the utterance being captured.
    pub rms: f32,
    /// Short human label for the monitor tab, e.g. "录音中 / 推理中 / 空闲".
    pub phase: String,
}

/// Snapshot broadcast via `SERVER_STATE` (`0x0C`), WebSocket `server_state`,
/// `HELLO_ACK`, `CONTROL`, and `GET /api/v1/status`.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize)]
pub struct ServerStateSnapshot {
    pub engine_ready: bool,
    pub model: String,
    pub phase: String,
    pub auto_inject: bool,
    pub auto_enter: bool,
    pub active_devices: usize,
}

type StateBroadcaster = Arc<dyn Fn() + Send + Sync>;

/// Runtime knobs the tray and the toolbar both toggle.
#[derive(Debug)]
pub struct Toggles {
    pub auto_inject: AtomicBool,
    pub auto_enter: AtomicBool,
    /// Incremented every time a transcript lands, so the UI can flash the row.
    pub last_record: AtomicU64,
}

impl Toggles {
    fn new(cfg: &Config) -> Self {
        Toggles {
            auto_inject: AtomicBool::new(cfg.auto_inject),
            auto_enter: AtomicBool::new(cfg.auto_enter),
            last_record: AtomicU64::new(0),
        }
    }

    pub fn auto_inject(&self) -> bool {
        self.auto_inject.load(Ordering::Relaxed)
    }

    pub fn set_auto_inject(&self, on: bool) {
        self.auto_inject.store(on, Ordering::Relaxed);
    }

    pub fn auto_enter(&self) -> bool {
        self.auto_enter.load(Ordering::Relaxed)
    }

    pub fn set_auto_enter(&self, on: bool) {
        self.auto_enter.store(on, Ordering::Relaxed);
    }
}

/// Structured outcome of the most recent delivery/error event so the mini
/// window only triggers transient flashes on new events (not on timer ticks),
/// and the main window can display a short line with a full diagnostic tooltip.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InjectEvent {
    pub seq: u64,
    pub ok: bool,
    pub is_error: bool,
    pub short: String,
    pub detail: String,
    pub preview: String,
    /// Optional custom mini-window flash duration in ms (0 = default).
    pub flash_ms: u64,
}

pub struct AppState {
    pub config: Mutex<Config>,
    /// Serializes whole read-modify-save cycles without holding the in-memory
    /// config lock during disk I/O. Readers can keep taking snapshots while a
    /// settings save is in progress.
    config_mutation: Mutex<()>,
    pub store: Store,
    pub engine: Arc<EngineManager>,
    pub devices: Mutex<HashMap<String, DeviceSession>>,
    pub toggles: Toggles,
    pub level: Mutex<LevelState>,
    /// Last injection outcome, shown in the monitor tab.
    pub last_inject: Mutex<String>,
    /// Full diagnostic text for the last injection/status message (tooltip).
    last_inject_detail: Mutex<String>,
    /// Monotonic event snapshot for transient flashes on the mini window.
    last_inject_event: Mutex<InjectEvent>,
    /// Optional pending system tray balloon `(title, text)`.
    pending_balloon: Mutex<Option<(String, String)>>,
    /// A config.toml that failed to parse; shown once in the monitor tab so a
    /// hand-edit mistake is visible instead of silently reverting to defaults.
    pub config_error: Mutex<Option<String>>,
    /// Number of queued + running network ASR jobs tracked so phase transitions
    /// never revert to idle early or get stuck on "录音中".
    pending_asr: AtomicUsize,
    /// Coalesces `Notify::Level` so bursty PCM packets cannot flood the UI
    /// message queue and delay `AUDIO_STOP` / overlay teardown.
    level_notify_pending: AtomicBool,
    /// Optional hook installed by `AudioServer` to broadcast `SERVER_STATE`
    /// changes to `state_sync`-capable TCP/WS clients.
    state_broadcaster: Mutex<Option<StateBroadcaster>>,
    /// True while `AudioServer` is bound and accepting TCP/WS/HTTP clients.
    net_listening: AtomicBool,
    /// Monotonic counter incremented on every successful remote `KEY_ACTION`.
    key_pulse_seq: AtomicU64,
    /// Timestamp of the most recent successful remote `KEY_ACTION`.
    last_key_pulse_at: Mutex<Option<Instant>>,
    /// Set once the window exists so workers can post to it.
    pub hwnd: AtomicU64,
    pub started_at: Instant,
}

impl AppState {
    pub fn new(cfg: Config, engine: Arc<EngineManager>, config_error: Option<String>) -> Arc<Self> {
        let toggles = Toggles::new(&cfg);
        Arc::new(AppState {
            config: Mutex::new(cfg),
            config_mutation: Mutex::new(()),
            store: Store::new(),
            engine,
            devices: Mutex::new(HashMap::new()),
            toggles,
            level: Mutex::new(LevelState::default()),
            last_inject: Mutex::new(String::new()),
            last_inject_detail: Mutex::new(String::new()),
            last_inject_event: Mutex::new(InjectEvent::default()),
            pending_balloon: Mutex::new(None),
            config_error: Mutex::new(config_error),
            pending_asr: AtomicUsize::new(0),
            level_notify_pending: AtomicBool::new(false),
            state_broadcaster: Mutex::new(None),
            net_listening: AtomicBool::new(false),
            key_pulse_seq: AtomicU64::new(0),
            last_key_pulse_at: Mutex::new(None),
            hwnd: AtomicU64::new(0),
            started_at: Instant::now(),
        })
    }

    pub fn set_state_broadcaster(&self, cb: Option<StateBroadcaster>) {
        *self
            .state_broadcaster
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = cb;
    }

    pub fn set_net_listening(&self, listening: bool) {
        self.net_listening.store(listening, Ordering::Release);
    }

    pub fn is_net_listening(&self) -> bool {
        self.net_listening.load(Ordering::Acquire)
    }

    /// Records a lightweight remote-key pulse event for the mini window
    /// without bumping `last_inject_event.seq` or changing the main label.
    pub fn record_key_pulse(&self) {
        *self
            .last_key_pulse_at
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
        self.key_pulse_seq.fetch_add(1, Ordering::AcqRel);
    }

    pub fn last_key_pulse(&self) -> (u64, Option<Instant>) {
        let seq = self.key_pulse_seq.load(Ordering::Acquire);
        let at = *self
            .last_key_pulse_at
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        (seq, at)
    }

    /// Invokes the registered `SERVER_STATE` broadcaster without holding any
    /// internal lock so subscribers can freely snapshot state.
    pub fn notify_state_changed(&self) {
        let cb = self
            .state_broadcaster
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if let Some(cb) = cb {
            cb();
        }
    }

    pub fn server_state_snapshot(&self) -> ServerStateSnapshot {
        let eng = self.engine.status();
        let dev = self.device_snapshot();
        let phase = self.level().phase;
        ServerStateSnapshot {
            engine_ready: eng.running,
            model: eng.model,
            phase: if phase.is_empty() {
                "空闲".to_string()
            } else {
                phase
            },
            auto_inject: self.toggles.auto_inject(),
            auto_enter: self.toggles.auto_enter(),
            active_devices: dev.active,
        }
    }

    pub fn config(&self) -> Config {
        self.config
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn set_config(&self, cfg: Config) -> Result<(), String> {
        let _mutation = self
            .config_mutation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let sanitized = cfg.sanitized();
        let path = Config::config_path();
        sanitized.save(&path)?;
        *self.config.lock().unwrap_or_else(|e| e.into_inner()) = sanitized;
        Ok(())
    }

    pub fn mutate_config(&self, f: impl FnOnce(&mut Config)) -> Result<(), String> {
        let _mutation = self
            .config_mutation
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let mut next = self.config();
        f(&mut next);
        let sanitized = next.sanitized();
        sanitized.save(&Config::config_path())?;
        *self.config.lock().unwrap_or_else(|e| e.into_inner()) = sanitized;
        Ok(())
    }

    pub fn device_snapshot(&self) -> DeviceSnapshot {
        let now = Instant::now();
        let map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        let mut sessions: Vec<DeviceSession> = map.values().cloned().collect();
        sessions.sort_by_key(|d| d.connected_at);
        DeviceSnapshot {
            active: sessions.iter().filter(|d| d.is_active(now)).count(),
            recording: sessions.iter().filter(|d| d.recording).count(),
            sessions,
        }
    }

    /// Inserts or replaces a session slot keyed by `device_id`.
    ///
    /// Returns the previous owner's [`ConnectionId`] when the slot was held by
    /// a *different* connection, so the caller can kick that old connection.
    /// Re-registering from the same connection returns `None`.
    pub fn replace_device(&self, session: DeviceSession) -> Option<ConnectionId> {
        let new_conn = session.connection_id;
        let mut map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        let previous = map.insert(session.device_id.clone(), session);
        previous
            .map(|old| old.connection_id)
            .filter(|old_conn| *old_conn != new_conn)
    }

    /// Compatibility wrapper for callers that only need to insert a session.
    pub fn upsert_device(&self, session: DeviceSession) {
        let _ = self.replace_device(session);
    }

    /// Updates `last_seen` / `recording` for the slot identified by `id`,
    /// without checking connection ownership. Kept for UI and older callers.
    ///
    /// The utterance counter only advances on a real `recording: true -> false`
    /// transition; an idle `Some(false)` (for example a stray empty `STOP`) is
    /// not an utterance.
    pub fn touch_device(&self, id: &str, recording: Option<bool>) {
        let mut map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(d) = map.get_mut(id) {
            d.last_seen = Instant::now();
            if let Some(rec) = recording {
                let was_recording = d.recording;
                d.recording = rec;
                if was_recording && !rec {
                    d.utterances += 1;
                }
            }
        }
    }

    /// Connection-aware variant of [`AppState::touch_device`]. Returns `false`
    /// when the slot no longer belongs to `conn`, in which case nothing is
    /// modified.
    pub fn touch_connection(&self, conn: ConnectionId, id: &str, recording: Option<bool>) -> bool {
        let mut map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        let Some(d) = map.get_mut(id) else {
            return false;
        };
        if d.connection_id != conn {
            return false;
        }
        d.last_seen = Instant::now();
        if let Some(rec) = recording {
            let was_recording = d.recording;
            d.recording = rec;
            if was_recording && !rec {
                d.utterances += 1;
            }
        }
        true
    }

    /// Marks the slot owned by `conn` as not recording without counting an
    /// utterance. Used when an utterance is rejected before ASR (empty audio,
    /// size limit, or a second stop while one is already in flight).
    pub fn clear_recording(&self, conn: ConnectionId, id: &str) -> bool {
        let mut map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        let Some(d) = map.get_mut(id) else {
            return false;
        };
        if d.connection_id != conn {
            return false;
        }
        d.recording = false;
        d.last_seen = Instant::now();
        true
    }

    pub fn remove_device(&self, id: &str) {
        self.devices
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(id);
    }

    /// Removes the slot only when `conn` is still its owner. A kicked old
    /// connection calling this after its replacement registered is a no-op,
    /// so cleanup can never delete the new connection's slot.
    pub fn remove_device_if_owned(&self, conn: ConnectionId, id: &str) -> bool {
        let mut map = self.devices.lock().unwrap_or_else(|e| e.into_inner());
        if map.get(id).is_some_and(|d| d.connection_id == conn) {
            map.remove(id);
            true
        } else {
            false
        }
    }

    pub fn active_recording_count(&self) -> usize {
        self.devices
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .filter(|d| d.recording)
            .count()
    }

    pub fn begin_asr(&self) {
        self.pending_asr.fetch_add(1, Ordering::AcqRel);
    }

    pub fn end_asr(&self) {
        let mut cur = self.pending_asr.load(Ordering::Acquire);
        while cur > 0 {
            match self.pending_asr.compare_exchange_weak(
                cur,
                cur - 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(actual) => cur = actual,
            }
        }
    }

    pub fn pending_asr_count(&self) -> usize {
        self.pending_asr.load(Ordering::Acquire)
    }

    pub fn set_level(&self, rms: f32, phase: &str) {
        let phase_changed = {
            let mut lv = self.level.lock().unwrap_or_else(|e| e.into_inner());
            lv.rms = rms;
            if !phase.is_empty() && lv.phase != phase {
                lv.phase = phase.to_string();
                true
            } else {
                false
            }
        };
        if phase_changed {
            self.notify_state_changed();
        }
    }

    /// Sets the level/phase only when no connected device is currently
    /// recording, so one finished/processing utterance never clobbers another
    /// device's active `"录音中"` indicator.
    pub fn set_level_if_not_recording(&self, rms: f32, phase: &str) {
        if self.active_recording_count() > 0 {
            return;
        }
        self.set_level(rms, phase);
    }

    /// Sets the phase to idle only when no device is recording and no network
    /// ASR job is queued or running.
    pub fn set_idle_if_quiet(&self) {
        if self.active_recording_count() > 0 || self.pending_asr_count() > 0 {
            return;
        }
        self.set_level(0.0, "空闲");
    }

    /// Repairs stale `"录音中"` / `"推理中"` phases against the actual live
    /// device recording flags and pending ASR job count. Leaves `"出错"` alone
    /// so the overlay error toast can finish displaying.
    pub fn reconcile_phase(&self) {
        let recording = self.active_recording_count();
        let pending_asr = self.pending_asr_count();
        if recording > 0 {
            return;
        }
        let changed = {
            let mut lv = self.level.lock().unwrap_or_else(|e| e.into_inner());
            if pending_asr > 0 {
                if lv.phase == "录音中" {
                    lv.rms = 0.0;
                    lv.phase = "推理中".to_string();
                    true
                } else {
                    false
                }
            } else if lv.phase == "录音中" || lv.phase == "推理中" {
                lv.rms = 0.0;
                lv.phase = "空闲".to_string();
                true
            } else {
                false
            }
        };
        if changed {
            self.notify_state_changed();
        }
    }

    pub fn level(&self) -> LevelState {
        self.level.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn clear_level_notify(&self) {
        self.level_notify_pending.store(false, Ordering::Release);
    }

    pub fn set_last_inject(&self, msg: impl Into<String>) {
        let text = msg.into();
        *self.last_inject.lock().unwrap_or_else(|e| e.into_inner()) = text.clone();
        *self
            .last_inject_detail
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = text;
    }

    /// Updates both the concise status line and full tooltip detail, and bumps
    /// the monotonic event sequence so the mini window flashes exactly once.
    pub fn record_inject_event(
        &self,
        ok: bool,
        is_error: bool,
        short: impl Into<String>,
        detail: impl Into<String>,
        preview: impl Into<String>,
    ) {
        self.record_inject_event_with_flash(ok, is_error, short, detail, preview, 0);
    }

    pub fn record_inject_event_with_flash(
        &self,
        ok: bool,
        is_error: bool,
        short: impl Into<String>,
        detail: impl Into<String>,
        preview: impl Into<String>,
        flash_ms: u64,
    ) {
        let short = short.into();
        let detail = detail.into();
        let preview = preview.into();
        *self.last_inject.lock().unwrap_or_else(|e| e.into_inner()) = short.clone();
        *self
            .last_inject_detail
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = detail.clone();
        let mut ev = self
            .last_inject_event
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        ev.seq = ev.seq.wrapping_add(1);
        ev.ok = ok;
        ev.is_error = is_error;
        ev.short = short;
        ev.detail = detail;
        ev.preview = preview;
        ev.flash_ms = flash_ms;
    }

    pub fn queue_balloon(&self, title: impl Into<String>, text: impl Into<String>) {
        *self
            .pending_balloon
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = Some((title.into(), text.into()));
        self.notify(Notify::Balloon);
    }

    pub fn take_balloon(&self) -> Option<(String, String)> {
        self.pending_balloon
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
    }

    pub fn last_inject(&self) -> String {
        self.last_inject
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn last_inject_detail(&self) -> String {
        let detail = self
            .last_inject_detail
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if detail.is_empty() {
            self.last_inject()
        } else {
            detail
        }
    }

    pub fn last_inject_event(&self) -> InjectEvent {
        self.last_inject_event
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn config_error(&self) -> Option<String> {
        self.config_error
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    /// Posts a repaint request. Safe to call before the window exists.
    /// High-frequency `Notify::Level` updates are coalesced so at most one is
    /// pending in the UI queue at a time.
    pub fn notify(&self, tag: Notify) {
        if tag == Notify::Status || tag == Notify::Devices {
            self.notify_state_changed();
        }
        let raw = self.hwnd.load(Ordering::Acquire);
        if raw == 0 {
            return;
        }
        if tag == Notify::Level && self.level_notify_pending.swap(true, Ordering::AcqRel) {
            return;
        }
        let posted = crate::win::post_notify(raw as *mut std::ffi::c_void, tag);
        if !posted && tag == Notify::Level {
            self.level_notify_pending.store(false, Ordering::Release);
        }
    }
}

/// Human-readable uptime for the status bar.
pub fn uptime_label(started: Instant) -> String {
    let s = started.elapsed().as_secs();
    if s < 60 {
        format!("{s}s")
    } else if s < 3600 {
        format!("{}m", s / 60)
    } else {
        format!("{}h{}m", s / 3600, (s / 60) % 60)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(id: &str, recording: bool) -> DeviceSession {
        let now = Instant::now();
        DeviceSession {
            connection_id: ConnectionId(1),
            device_id: id.into(),
            device_name: format!("dev-{id}"),
            device_type: "ios".into(),
            platform: "ios6".into(),
            trigger_mode: "hold".into(),
            capabilities: Vec::new(),
            transport: "tcp".into(),
            remote: "192.168.1.101".into(),
            connected_at: now,
            last_seen: now,
            handshaked: true,
            recording,
            detail: String::new(),
            utterances: 0,
        }
    }

    fn state() -> Arc<AppState> {
        let cfg = Config::default();
        AppState::new(cfg, EngineManager::new(8181), None)
    }

    #[test]
    fn toggles_start_from_the_config() {
        let cfg = Config {
            auto_inject: false,
            auto_enter: true,
            ..Config::default()
        };
        let t = Toggles::new(&cfg);
        assert!(!t.auto_inject());
        assert!(t.auto_enter());
    }

    #[test]
    fn devices_are_counted_by_activity() {
        let st = state();
        st.upsert_device(session("a", false));
        st.upsert_device(session("b", true));
        let snap = st.device_snapshot();
        assert_eq!(snap.sessions.len(), 2);
        assert_eq!(snap.recording, 1);
        assert_eq!(snap.active, 2);
    }

    #[test]
    fn an_idle_device_ages_out_of_the_active_count() {
        let st = state();
        let mut old = session("a", false);
        old.last_seen = Instant::now() - Duration::from_secs(30);
        st.upsert_device(old);
        assert_eq!(st.device_snapshot().active, 0);
    }

    #[test]
    fn touching_a_device_marks_recording_and_counts_utterances() {
        let st = state();
        st.upsert_device(session("a", false));
        st.touch_device("a", Some(true));
        assert!(st.device_snapshot().sessions[0].recording);
        st.touch_device("a", Some(false));
        let d = &st.device_snapshot().sessions[0];
        assert!(!d.recording);
        assert_eq!(d.utterances, 1);
    }

    #[test]
    fn touching_an_unknown_device_is_a_no_op() {
        let st = state();
        st.touch_device("ghost", Some(true));
        assert!(st.device_snapshot().sessions.is_empty());
    }

    #[test]
    fn same_device_id_replaces_rather_than_duplicates() {
        let st = state();
        st.upsert_device(session("a", false));
        let mut again = session("a", true);
        again.device_name = "renamed".into();
        st.upsert_device(again);
        let snap = st.device_snapshot();
        assert_eq!(snap.sessions.len(), 1);
        assert_eq!(snap.sessions[0].device_name, "renamed");
    }

    #[test]
    fn removing_a_device_drops_it() {
        let st = state();
        st.upsert_device(session("a", false));
        st.remove_device("a");
        assert!(st.device_snapshot().sessions.is_empty());
    }

    #[test]
    fn display_falls_back_to_the_remote_address() {
        let mut d = session("a", false);
        d.device_name.clear();
        assert_eq!(d.display(), "192.168.1.101");
        d.device_name = "iPhone".into();
        assert_eq!(d.display(), "iPhone");
    }

    #[test]
    fn platform_label_never_returns_an_empty_string() {
        let mut d = session("a", false);
        d.platform.clear();
        assert_eq!(d.platform_label(), "unknown");
    }

    #[test]
    fn notify_before_the_window_exists_is_safe() {
        let st = state();
        st.notify(Notify::History);
    }

    #[test]
    fn uptime_label_is_compact() {
        assert!(uptime_label(Instant::now()).ends_with('s'));
    }

    #[test]
    fn level_updates_are_visible() {
        let st = state();
        st.set_level(0.42, "录音中");
        let lv = st.level();
        assert!((lv.rms - 0.42).abs() < 1e-6);
        assert_eq!(lv.phase, "录音中");
        // An empty phase keeps the previous label.
        st.set_level(0.1, "");
        assert_eq!(st.level().phase, "录音中");
    }

    #[test]
    fn idle_touch_without_recording_does_not_count_an_utterance() {
        let st = state();
        st.upsert_device(session("a", false));
        st.touch_device("a", Some(false));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 0);
        st.touch_device("a", Some(true));
        st.touch_device("a", Some(false));
        st.touch_device("a", Some(false));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 1);
    }

    #[test]
    fn replacing_a_slot_reports_the_previous_connection() {
        let st = state();
        let mut first = session("a", false);
        first.connection_id = ConnectionId(1);
        assert_eq!(st.replace_device(first), None);
        let mut second = session("a", false);
        second.connection_id = ConnectionId(2);
        assert_eq!(st.replace_device(second), Some(ConnectionId(1)));
        let mut again = session("a", true);
        again.connection_id = ConnectionId(2);
        // Same connection re-registering (e.g. a late HELLO) is not a takeover.
        assert_eq!(st.replace_device(again), None);
        assert!(st.device_snapshot().sessions[0].recording);
    }

    #[test]
    fn old_connection_cleanup_cannot_delete_the_new_slot() {
        let st = state();
        let mut first = session("a", false);
        first.connection_id = ConnectionId(1);
        st.upsert_device(first);
        let mut second = session("a", false);
        second.connection_id = ConnectionId(2);
        second.device_name = "new".into();
        st.upsert_device(second);

        // The kicked connection tries to mutate and then remove "a".
        assert!(!st.touch_connection(ConnectionId(1), "a", Some(true)));
        assert!(!st.clear_recording(ConnectionId(1), "a"));
        assert!(!st.remove_device_if_owned(ConnectionId(1), "a"));
        let snap = st.device_snapshot();
        assert_eq!(snap.sessions.len(), 1);
        assert_eq!(snap.sessions[0].connection_id, ConnectionId(2));
        assert_eq!(snap.sessions[0].device_name, "new");

        // The owner can still update and remove it.
        assert!(st.touch_connection(ConnectionId(2), "a", Some(true)));
        assert!(st.clear_recording(ConnectionId(2), "a"));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 0);
        assert!(st.remove_device_if_owned(ConnectionId(2), "a"));
        assert!(st.device_snapshot().sessions.is_empty());
    }

    #[test]
    fn connection_aware_touch_counts_only_real_transitions() {
        let st = state();
        let mut s = session("a", false);
        s.connection_id = ConnectionId(9);
        st.upsert_device(s);
        assert!(st.touch_connection(ConnectionId(9), "a", Some(false)));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 0);
        assert!(st.touch_connection(ConnectionId(9), "a", Some(true)));
        assert!(st.touch_connection(ConnectionId(9), "a", Some(false)));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 1);
        assert!(st.touch_connection(ConnectionId(9), "a", None));
        assert_eq!(st.device_snapshot().sessions[0].utterances, 1);
    }

    #[test]
    fn reconcile_phase_clears_stale_recording_and_processing() {
        let st = state();
        st.set_level(0.7, "录音中");
        st.reconcile_phase();
        let lv = st.level();
        assert_eq!(lv.phase, "空闲");
        assert_eq!(lv.rms, 0.0);

        st.set_level(0.4, "推理中");
        st.reconcile_phase();
        let lv = st.level();
        assert_eq!(lv.phase, "空闲");
        assert_eq!(lv.rms, 0.0);
    }

    #[test]
    fn reconcile_phase_moves_recording_to_processing_when_asr_pending() {
        let st = state();
        st.set_level(0.5, "录音中");
        st.begin_asr();
        st.reconcile_phase();
        let lv = st.level();
        assert_eq!(lv.phase, "推理中");
        assert_eq!(lv.rms, 0.0);

        st.end_asr();
        st.reconcile_phase();
        assert_eq!(st.level().phase, "空闲");
    }

    #[test]
    fn reconcile_phase_preserves_recording_and_error() {
        let st = state();
        st.upsert_device(session("a", true));
        st.set_level(0.6, "录音中");
        st.reconcile_phase();
        assert_eq!(st.level().phase, "录音中");
        assert!((st.level().rms - 0.6).abs() < 1e-6);

        st.remove_device("a");
        st.set_level(0.0, "出错");
        st.reconcile_phase();
        assert_eq!(st.level().phase, "出错");
    }

    #[test]
    fn pipeline_helpers_do_not_clobber_active_recording_or_pending_asr() {
        let st = state();
        st.upsert_device(session("a", true));
        st.set_level(0.8, "录音中");
        st.set_level_if_not_recording(0.1, "推理中");
        st.set_level_if_not_recording(0.0, "出错");
        st.set_idle_if_quiet();
        assert_eq!(st.level().phase, "录音中");

        st.remove_device("a");
        st.begin_asr();
        st.set_level_if_not_recording(0.2, "推理中");
        st.set_idle_if_quiet();
        assert_eq!(st.level().phase, "推理中");

        st.end_asr();
        st.set_idle_if_quiet();
        assert_eq!(st.level().phase, "空闲");
    }

    #[test]
    fn end_asr_saturates_at_zero() {
        let st = state();
        st.end_asr();
        assert_eq!(st.pending_asr_count(), 0);
        st.begin_asr();
        st.end_asr();
        st.end_asr();
        assert_eq!(st.pending_asr_count(), 0);
    }

    #[test]
    fn record_inject_event_bumps_seq_while_set_last_inject_does_not() {
        let st = state();
        assert_eq!(st.last_inject_event().seq, 0);
        st.set_last_inject("正在启动");
        assert_eq!(st.last_inject_event().seq, 0);
        assert_eq!(st.last_inject(), "正在启动");
        assert_eq!(st.last_inject_detail(), "正在启动");

        st.record_inject_event(true, false, "已上屏 → Code.exe", "完整诊断信息", "你好");
        let ev = st.last_inject_event();
        assert_eq!(ev.seq, 1);
        assert!(ev.ok);
        assert!(!ev.is_error);
        assert_eq!(ev.preview, "你好");
        assert_eq!(st.last_inject(), "已上屏 → Code.exe");
        assert_eq!(st.last_inject_detail(), "完整诊断信息");
    }

    #[test]
    fn net_listening_and_key_pulse_track_independently() {
        let st = state();
        assert!(!st.is_net_listening());
        st.set_net_listening(true);
        assert!(st.is_net_listening());
        st.set_net_listening(false);
        assert!(!st.is_net_listening());

        assert_eq!(st.last_key_pulse(), (0, None));
        st.record_key_pulse();
        let (seq, at) = st.last_key_pulse();
        assert_eq!(seq, 1);
        assert!(at.is_some());
        // Does not disturb last_inject_event seq.
        assert_eq!(st.last_inject_event().seq, 0);
    }
}
