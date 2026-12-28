//! Persisted settings. Everything the GUI can change lives in one `Config`
//! value that round-trips through `config.toml` next to the executable.

use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use crate::asr::DEFAULT_PROMPT;
use crate::audio::GateConfig;
use crate::correct::{default_rules, TermRule};

pub const DEFAULT_LISTEN_PORT: u16 = 7801;
pub const DEFAULT_GATEWAY_PORT: u16 = 7802;
pub const DEFAULT_WHISPER_PORT: u16 = 8181;
pub const CONFIG_FILE: &str = "config.toml";

/// Default model folder, relative to the executable so a portable copy of the
/// app does not depend on another machine's drive layout.
pub fn default_model_dir() -> String {
    Config::base_dir().join("models").display().to_string()
}

/// Default `whisper-server` location, relative to the executable.
pub fn default_whisper_exe() -> String {
    Config::base_dir()
        .join("runtime")
        .join("whisper-cuda")
        .join("Release")
        .join("whisper-server.exe")
        .display()
        .to_string()
}

/// Default `llama-server` location, relative to the executable.
pub fn default_llama_exe() -> String {
    Config::base_dir()
        .join("runtime")
        .join("llama-cuda")
        .join("llama-server.exe")
        .display()
        .to_string()
}

/// Managed local ASR server backend.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AsrBackend {
    #[default]
    Whisper,
    Llama,
}

impl AsrBackend {
    pub fn label(self) -> &'static str {
        match self {
            AsrBackend::Whisper => "whisper-server",
            AsrBackend::Llama => "llama-server",
        }
    }

    pub fn for_model_name(name: &str) -> Self {
        if name.to_ascii_lowercase().ends_with(".gguf") {
            AsrBackend::Llama
        } else {
            AsrBackend::Whisper
        }
    }
}

/// Display mode for the persistent floating mini status window.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum MiniWindowMode {
    #[default]
    Pill,
    Ball,
}

impl MiniWindowMode {
    pub fn toggled(self) -> Self {
        match self {
            MiniWindowMode::Pill => MiniWindowMode::Ball,
            MiniWindowMode::Ball => MiniWindowMode::Pill,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            MiniWindowMode::Pill => "胶囊",
            MiniWindowMode::Ball => "悬浮球",
        }
    }
}

/// `f32::clamp` lets NaN through and leaves infinities at the boundaries, so a
/// hand-edited `nan`/`inf` in TOML could poison audio math and model flags.
fn finite_or(value: f32, fallback: f32) -> f32 {
    if value.is_finite() {
        value
    } else {
        fallback
    }
}

/// Serializes config file saves inside this process: two snapshots can never
/// interleave their temp-write/rename pairs. This is a file gate only; callers
/// must release their own config state lock before calling [`Config::save`].
static SAVE_GATE: Mutex<()> = Mutex::new(());

/// Collision-free temporary path next to `dest`, hence on the same volume so
/// the final rename is an atomic replace.
pub(crate) fn unique_temp_path(dest: &Path, tag: &str) -> PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    let name = dest.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let n = NEXT.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(".{name}.{}.{}.{tag}.tmp", std::process::id(), n);
    match dest.parent() {
        Some(dir) if !dir.as_os_str().is_empty() => dir.join(tmp_name),
        _ => PathBuf::from(tmp_name),
    }
}

/// Renames a fully written temp file over `dest`, retrying briefly when Windows
/// reports a sharing violation from another writer or a scanner holding it.
pub(crate) fn replace_file(tmp: &Path, dest: &Path) -> std::io::Result<()> {
    let mut last_err = None;
    for attempt in 0..5u64 {
        match std::fs::rename(tmp, dest) {
            Ok(()) => return Ok(()),
            Err(e) if is_transient_replace_error(&e) && attempt < 4 => {
                last_err = Some(e);
                std::thread::sleep(std::time::Duration::from_millis(20 * (attempt + 1)));
            }
            Err(e) => return Err(e),
        }
    }
    Err(last_err.expect("the retry loop always records the last transient error"))
}

fn is_transient_replace_error(e: &std::io::Error) -> bool {
    e.kind() == std::io::ErrorKind::PermissionDenied
        || matches!(e.raw_os_error(), Some(32) | Some(33))
}

/// Named bundle of inference settings so a user can switch between, say,
/// "中文日常" and "英文命令行" without retyping every field.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Preset {
    pub name: String,
    pub language: String,
    pub temperature: f32,
    pub best_of: u32,
    pub beam_size: i32,
    pub no_fallback: bool,
    pub initial_prompt: String,
}

impl Default for Preset {
    fn default() -> Self {
        Preset {
            name: "默认".into(),
            language: "zh".into(),
            temperature: 0.0,
            best_of: 2,
            beam_size: -1,
            no_fallback: true,
            initial_prompt: DEFAULT_PROMPT.into(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct AsrSettings {
    pub model: String,
    pub language: String,
    pub temperature: f32,
    pub best_of: u32,
    pub beam_size: i32,
    /// `-nf`: stops the temperature-fallback repeat loop.
    pub no_fallback: bool,
    pub threads: u32,
    pub initial_prompt: String,
    pub silence_rms: f32,
    pub min_voice_seconds: f32,
    pub normalize: bool,
    pub max_gain: f32,
    pub apply_corrections: bool,
}

impl Default for AsrSettings {
    fn default() -> Self {
        let p = Preset::default();
        AsrSettings {
            model: String::new(),
            language: p.language,
            temperature: p.temperature,
            best_of: p.best_of,
            beam_size: p.beam_size,
            no_fallback: p.no_fallback,
            threads: 6,
            initial_prompt: p.initial_prompt,
            silence_rms: crate::audio::SILENCE_RMS,
            min_voice_seconds: crate::audio::MIN_VOICE_SECONDS,
            normalize: true,
            max_gain: crate::audio::MAX_GAIN,
            apply_corrections: true,
        }
    }
}

impl AsrSettings {
    pub fn gate(&self) -> GateConfig {
        GateConfig {
            silence_rms: finite_or(self.silence_rms, crate::audio::SILENCE_RMS).clamp(0.0001, 0.5),
            min_voice_seconds: finite_or(self.min_voice_seconds, crate::audio::MIN_VOICE_SECONDS)
                .clamp(0.0, 10.0),
            normalize: self.normalize,
            max_gain: finite_or(self.max_gain, crate::audio::MAX_GAIN).clamp(1.0, 32.0),
        }
    }

    pub fn decode(&self) -> crate::asr::DecodeOptions {
        crate::asr::DecodeOptions {
            language: self.language.clone(),
            temperature: finite_or(self.temperature, 0.0).clamp(0.0, 1.0),
            best_of: self.best_of.min(16),
            beam_size: self.beam_size.clamp(-1, 16),
            initial_prompt: self.initial_prompt.clone(),
        }
    }

    pub fn to_preset(&self, name: &str) -> Preset {
        Preset {
            name: name.to_string(),
            language: self.language.clone(),
            temperature: finite_or(self.temperature, Preset::default().temperature).clamp(0.0, 1.0),
            best_of: self.best_of,
            beam_size: self.beam_size,
            no_fallback: self.no_fallback,
            initial_prompt: self.initial_prompt.clone(),
        }
    }

    #[allow(dead_code)]
    pub fn apply_preset(&mut self, p: &Preset) {
        self.language = p.language.clone();
        self.temperature = finite_or(p.temperature, Preset::default().temperature).clamp(0.0, 1.0);
        self.best_of = p.best_of;
        self.beam_size = p.beam_size;
        self.no_fallback = p.no_fallback;
        self.initial_prompt = p.initial_prompt.clone();
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct Config {
    pub listen_port: u16,
    /// Start silently to the system tray on Windows login (default `false`).
    pub launch_at_startup: bool,
    /// Image receiving behavior: `"auto"`, `"clipboard_only"`, or `"always_paste"`.
    pub image_paste_mode: String,
    /// Enable the HTTP + WebSocket universal access gateway.
    pub gateway_enabled: bool,
    /// Port for the HTTP REST + WebSocket gateway.
    pub gateway_port: u16,
    /// Optional shared bearer/query/hello token. Empty disables auth on LAN.
    pub auth_token: String,
    pub asr_backend: AsrBackend,
    pub whisper_exe: String,
    pub llama_exe: String,
    pub whisper_port: u16,
    pub model_dir: String,
    pub autostart_engine: bool,
    /// Paste the transcript at the caret. Off means "transcribe only".
    pub auto_inject: bool,
    /// Press Enter after pasting.
    pub auto_enter: bool,
    /// Delay before the clipboard is restored, in milliseconds.
    pub restore_delay_ms: u64,
    /// Delay between writing the clipboard and sending the paste chord.
    pub paste_delay_ms: u64,
    /// Executables that need `Ctrl+Shift+V` instead of `Ctrl+V`.
    pub ctrl_shift_v_apps: Vec<String>,
    /// Executables that receive direct `KEYEVENTF_UNICODE` typing without touching
    /// the clipboard.
    pub direct_apps: Vec<String>,
    /// Executables that always force clipboard paste even if listed in `direct_apps`.
    pub paste_apps: Vec<String>,
    /// Executables that get an automatic Enter keypress after delivery.
    pub enter_apps: Vec<String>,
    /// Strip trailing sentence punctuation when the transcript has at most this
    /// many semantic units (CJK char = 1, ASCII word/number = 1). 0 disables.
    pub trash_punc_thresh: usize,
    /// Optional external rules file (relative to the exe dir) hot-reloaded on mtime change.
    pub rules_file: String,
    /// Overwrite `last.wav` next to the exe on every non-silent utterance for debugging.
    pub save_last_wav: bool,
    /// Show the minimal click-through floating status pill near the cursor.
    pub overlay_enabled: bool,
    /// Show the persistent always-on-top draggable mini status window.
    pub mini_window_enabled: bool,
    /// `"pill"` (compact bar) or `"ball"` (circular badge).
    pub mini_window_mode: MiniWindowMode,
    /// Saved top-left screen coordinates for the mini window.
    pub mini_window_x: Option<i32>,
    pub mini_window_y: Option<i32>,
    /// Global opacity (100..=255) for the mini window layered surface.
    pub mini_window_opacity: u8,
    pub asr: AsrSettings,
    pub corrections: Vec<TermRule>,
    pub presets: Vec<Preset>,
    /// Directory the "export fine-tune samples" button writes into.
    pub export_dir: String,
}

impl Default for Config {
    fn default() -> Self {
        Config {
            listen_port: DEFAULT_LISTEN_PORT,
            launch_at_startup: false,
            image_paste_mode: "auto".into(),
            gateway_enabled: true,
            gateway_port: DEFAULT_GATEWAY_PORT,
            auth_token: String::new(),
            asr_backend: AsrBackend::Whisper,
            whisper_exe: default_whisper_exe(),
            llama_exe: default_llama_exe(),
            whisper_port: DEFAULT_WHISPER_PORT,
            model_dir: default_model_dir(),
            autostart_engine: true,
            auto_inject: true,
            auto_enter: false,
            restore_delay_ms: 120,
            paste_delay_ms: 60,
            ctrl_shift_v_apps: default_ctrl_shift_v_apps(),
            direct_apps: Vec::new(),
            paste_apps: default_paste_apps(),
            enter_apps: Vec::new(),
            trash_punc_thresh: 8,
            rules_file: "rules.txt".into(),
            save_last_wav: true,
            overlay_enabled: true,
            mini_window_enabled: true,
            mini_window_mode: MiniWindowMode::Pill,
            mini_window_x: None,
            mini_window_y: None,
            mini_window_opacity: 235,
            asr: AsrSettings::default(),
            corrections: default_rules(),
            presets: vec![Preset::default()],
            export_dir: String::new(),
        }
    }
}

/// Chat apps where clipboard paste is far more reliable than synthetic typing.
pub fn default_paste_apps() -> Vec<String> {
    ["weixin.exe", "wechat.exe", "telegram.exe", "qq.exe"]
        .into_iter()
        .map(str::to_string)
        .collect()
}

/// Terminals and shells where `Ctrl+V` is not paste.
pub fn default_ctrl_shift_v_apps() -> Vec<String> {
    [
        "windowsterminal.exe",
        "wt.exe",
        "mintty.exe",
        "openconsole.exe",
        "conhost.exe",
        "alacritty.exe",
        "wezterm-gui.exe",
        "code.exe",
        "cursor.exe",
        "idea64.exe",
        "pycharm64.exe",
        "goland64.exe",
        "clion64.exe",
        "devenv.exe",
        "notepad++.exe",
        "sublime_text.exe",
        "emacs.exe",
        "gvim.exe",
    ]
    .into_iter()
    .map(str::to_string)
    .collect()
}

impl Config {
    /// Loads `config.toml`, falling back to defaults for anything missing or
    /// unparseable. A corrupt file must never stop the app from starting.
    pub fn load(path: &Path) -> (Config, Option<String>) {
        let text = match std::fs::read_to_string(path) {
            Ok(t) => t,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return (Config::default(), None),
            Err(e) => return (Config::default(), Some(format!("读取配置失败: {e}"))),
        };
        match toml::from_str::<Config>(&text) {
            Ok(cfg) => (cfg.sanitized(), None),
            Err(e) => (
                Config::default(),
                Some(format!("配置解析失败，已用默认值: {e}")),
            ),
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        // Write a normalized snapshot: non-finite values are repaired even if
        // a caller built the Config in memory instead of loading it from TOML.
        let clean = self.clone().sanitized();
        let text = toml::to_string_pretty(&clean).map_err(|e| format!("序列化配置失败: {e}"))?;
        if path.file_name().is_none() {
            return Err(format!("配置路径没有文件名: {}", path.display()));
        }
        // Snapshot/serialize happen before taking the save gate, and no state
        // lock is held here. The gate only orders temp-write + rename pairs.
        let _gate = SAVE_GATE.lock().unwrap_or_else(|e| e.into_inner());
        let dir = match path.parent() {
            Some(dir) if !dir.as_os_str().is_empty() => dir,
            _ => Path::new("."),
        };
        std::fs::create_dir_all(dir).map_err(|e| format!("创建配置目录失败: {e}"))?;
        let tmp = unique_temp_path(path, "save");
        let written = (|| -> std::io::Result<()> {
            let mut file = std::fs::File::create(&tmp)?;
            file.write_all(text.as_bytes())?;
            file.sync_all()?;
            drop(file);
            replace_file(&tmp, path)
        })();
        if let Err(e) = written {
            let _ = std::fs::remove_file(&tmp);
            return Err(format!("写入配置失败: {e}"));
        }
        Ok(())
    }

    /// Clamps everything a hand-edited file could have put out of range.
    pub fn sanitized(mut self) -> Config {
        if self.listen_port == 0 {
            self.listen_port = DEFAULT_LISTEN_PORT;
        }
        self.image_paste_mode = match self.image_paste_mode.trim().to_ascii_lowercase().as_str() {
            "clipboard_only" => "clipboard_only".into(),
            "always_paste" => "always_paste".into(),
            _ => "auto".into(),
        };
        if self.gateway_port == 0 {
            self.gateway_port = DEFAULT_GATEWAY_PORT;
        }
        self.auth_token = self.auth_token.trim().to_string();
        if self.whisper_port == 0 {
            self.whisper_port = DEFAULT_WHISPER_PORT;
        }
        if self.model_dir.trim().is_empty() {
            self.model_dir = default_model_dir();
        }
        if self.whisper_exe.trim().is_empty() {
            self.whisper_exe = default_whisper_exe();
        }
        if self.llama_exe.trim().is_empty() {
            self.llama_exe = default_llama_exe();
        }
        self.restore_delay_ms = self.restore_delay_ms.clamp(20, 2000);
        self.paste_delay_ms = self.paste_delay_ms.clamp(10, 2000);
        self.mini_window_opacity = self.mini_window_opacity.clamp(100, 255);
        self.asr.silence_rms =
            finite_or(self.asr.silence_rms, crate::audio::SILENCE_RMS).clamp(0.0001, 0.5);
        self.asr.min_voice_seconds =
            finite_or(self.asr.min_voice_seconds, crate::audio::MIN_VOICE_SECONDS).clamp(0.0, 10.0);
        self.asr.max_gain = finite_or(self.asr.max_gain, crate::audio::MAX_GAIN).clamp(1.0, 32.0);
        self.asr.temperature = finite_or(self.asr.temperature, 0.0).clamp(0.0, 1.0);
        self.asr.best_of = self.asr.best_of.min(16);
        self.asr.beam_size = self.asr.beam_size.clamp(-1, 16);
        self.asr.threads = self.asr.threads.clamp(1, 32);
        let default_temperature = Preset::default().temperature;
        for preset in &mut self.presets {
            preset.temperature = finite_or(preset.temperature, default_temperature).clamp(0.0, 1.0);
            preset.best_of = preset.best_of.min(16);
            preset.beam_size = preset.beam_size.clamp(-1, 16);
        }
        if self.presets.is_empty() {
            self.presets.push(Preset::default());
        }
        self
    }

    /// The executable's own directory: config and exports live beside the exe
    /// so the whole tool stays one portable folder.
    pub fn base_dir() -> PathBuf {
        std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf))
            .unwrap_or_else(|| PathBuf::from("."))
    }

    pub fn config_path() -> PathBuf {
        Self::base_dir().join(CONFIG_FILE)
    }

    pub fn export_dir(&self) -> PathBuf {
        if self.export_dir.trim().is_empty() {
            Self::base_dir().join("finetune")
        } else {
            PathBuf::from(self.export_dir.trim())
        }
    }

    pub fn active_server_exe(&self) -> PathBuf {
        match self.asr_backend {
            AsrBackend::Whisper => PathBuf::from(&self.whisper_exe),
            AsrBackend::Llama => PathBuf::from(&self.llama_exe),
        }
    }

    pub fn server_exe_for(&self, backend: AsrBackend) -> PathBuf {
        match backend {
            AsrBackend::Whisper => PathBuf::from(&self.whisper_exe),
            AsrBackend::Llama => PathBuf::from(&self.llama_exe),
        }
    }

    /// True when LAN clients must supply `auth_token` to access the server.
    pub fn auth_required(&self) -> bool {
        !self.auth_token.trim().is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Workspace-local scratch directory (git-ignored `target/`), unique per
    /// test so parallel runs and leftover fixed names in %TEMP% cannot clash.
    fn test_dir(name: &str) -> PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-tmp")
            .join(format!(
                "{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn tmp_files(dir: &Path) -> Vec<String> {
        std::fs::read_dir(dir)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| n.ends_with(".tmp"))
            .collect()
    }

    #[test]
    fn defaults_are_self_consistent() {
        let c = Config::default();
        assert_eq!(c.listen_port, DEFAULT_LISTEN_PORT);
        assert!(c.auto_inject);
        assert!(!c.auto_enter);
        assert_eq!(c.asr.gate().normalize, c.asr.normalize);
        assert_eq!(c.asr.decode().language, c.asr.language);
    }

    #[test]
    fn default_model_paths_are_rooted_at_the_executable_folder() {
        let base = Config::base_dir();
        assert_eq!(PathBuf::from(default_model_dir()), base.join("models"));
        assert_eq!(
            PathBuf::from(default_whisper_exe()),
            base.join("runtime")
                .join("whisper-cuda")
                .join("Release")
                .join("whisper-server.exe")
        );
        // An explicit config path is never overwritten by sanitizing.
        let c = Config {
            model_dir: r"D:\custom\models".into(),
            whisper_exe: r"D:\custom\whisper-server.exe".into(),
            ..Config::default()
        }
        .sanitized();
        assert_eq!(c.model_dir, r"D:\custom\models");
        assert_eq!(c.whisper_exe, r"D:\custom\whisper-server.exe");
    }

    #[test]
    fn config_round_trips_through_toml() {
        let c = Config {
            auto_inject: false,
            auto_enter: true,
            asr: AsrSettings {
                language: "en".into(),
                beam_size: 5,
                ..AsrSettings::default()
            },
            ..Config::default()
        };
        let text = toml::to_string_pretty(&c).unwrap();
        let back: Config = toml::from_str(&text).unwrap();
        assert_eq!(back, c);
    }

    #[test]
    fn a_partial_file_only_overrides_what_it_names() {
        let text = "auto_enter = true\nlisten_port = 9000\n";
        let c: Config = toml::from_str(text).unwrap();
        assert!(c.auto_enter);
        assert_eq!(c.listen_port, 9000);
        // Untouched fields keep their defaults.
        assert!(c.auto_inject);
        assert_eq!(c.asr.language, "zh");
        assert!(!c.corrections.is_empty());
    }

    #[test]
    fn hand_edited_out_of_range_values_are_clamped() {
        let c = Config {
            restore_delay_ms: 0,
            paste_delay_ms: 999_999,
            asr: AsrSettings {
                temperature: 9.0,
                threads: 0,
                silence_rms: -1.0,
                ..AsrSettings::default()
            },
            ..Config::default()
        }
        .sanitized();
        assert_eq!(c.restore_delay_ms, 20);
        assert_eq!(c.paste_delay_ms, 2000);
        assert_eq!(c.asr.temperature, 1.0);
        assert_eq!(c.asr.threads, 1);
        assert!(c.asr.silence_rms > 0.0);
    }

    #[test]
    fn an_empty_preset_list_is_repaired_but_explicitly_empty_rules_are_kept() {
        let mut c = Config::default();
        c.presets.clear();
        c.corrections.clear();
        let c = c.sanitized();
        assert_eq!(c.presets.len(), 1);
        // The UI must be able to save an empty rule list. A missing TOML field
        // still gets default_rules() through serde's field default.
        assert!(c.corrections.is_empty());
    }

    #[test]
    fn a_missing_file_loads_defaults_without_an_error() {
        let dir = test_dir("missing");
        let p = dir.join("does-not-exist.toml");
        let (cfg, err) = Config::load(&p);
        assert!(err.is_none());
        assert_eq!(cfg.listen_port, DEFAULT_LISTEN_PORT);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_corrupt_file_loads_defaults_and_reports_why() {
        let dir = test_dir("corrupt");
        let p = dir.join("corrupt.toml");
        std::fs::write(&p, "this is not toml {{{").unwrap();
        let (cfg, err) = Config::load(&p);
        assert!(err.is_some());
        assert_eq!(cfg.listen_port, DEFAULT_LISTEN_PORT);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn save_then_load_returns_the_same_config() {
        let dir = test_dir("roundtrip");
        let p = dir.join(CONFIG_FILE);
        let c = Config {
            auto_enter: true,
            asr: AsrSettings {
                beam_size: 3,
                ..AsrSettings::default()
            },
            corrections: vec![TermRule::new("x", "y")],
            ..Config::default()
        };
        c.save(&p).unwrap();
        let (back, err) = Config::load(&p);
        assert!(err.is_none());
        assert_eq!(back, c);
        // Atomic save must not leave its temp file next to config.toml.
        assert!(
            tmp_files(&dir).is_empty(),
            "temp files left behind: {:?}",
            tmp_files(&dir)
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn non_finite_values_are_normalized_on_load_and_in_gate_and_decode() {
        let dir = test_dir("non-finite");
        let p = dir.join(CONFIG_FILE);
        let text = "\
[asr]
temperature = nan
silence_rms = inf
min_voice_seconds = -inf
max_gain = nan

[[presets]]
name = \"bad\"
temperature = nan
";
        std::fs::write(&p, text).unwrap();
        let (cfg, err) = Config::load(&p);
        assert!(err.is_none(), "unexpected parse error: {err:?}");
        assert!(cfg.asr.temperature.is_finite());
        assert!(cfg.asr.silence_rms.is_finite());
        assert!(cfg.asr.min_voice_seconds.is_finite());
        assert!(cfg.asr.max_gain.is_finite());
        assert_eq!(cfg.asr.temperature, 0.0);
        assert_eq!(cfg.asr.silence_rms, crate::audio::SILENCE_RMS);
        assert_eq!(cfg.asr.min_voice_seconds, crate::audio::MIN_VOICE_SECONDS);
        assert_eq!(cfg.asr.max_gain, crate::audio::MAX_GAIN);
        assert!(cfg.presets.iter().all(|p| p.temperature.is_finite()));

        // Values injected programmatically (not via load) are also safe.
        let raw = AsrSettings {
            temperature: f32::NAN,
            silence_rms: f32::INFINITY,
            min_voice_seconds: f32::NEG_INFINITY,
            max_gain: f32::NAN,
            ..AsrSettings::default()
        };
        let gate = raw.gate();
        assert!(gate.silence_rms.is_finite() && gate.silence_rms > 0.0);
        assert!(gate.min_voice_seconds.is_finite());
        assert!(gate.max_gain.is_finite());
        let decode = raw.decode();
        assert!(decode.temperature.is_finite());
        let preset = Preset {
            temperature: f32::INFINITY,
            ..Preset::default()
        };
        let mut settings = AsrSettings::default();
        settings.apply_preset(&preset);
        assert!(settings.temperature.is_finite());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn saving_a_non_finite_config_writes_valid_toml_that_loads_back_finite() {
        let dir = test_dir("save-non-finite");
        let p = dir.join(CONFIG_FILE);
        let c = Config {
            asr: AsrSettings {
                temperature: f32::NAN,
                silence_rms: f32::NEG_INFINITY,
                ..AsrSettings::default()
            },
            ..Config::default()
        };
        c.save(&p).unwrap();
        let text = std::fs::read_to_string(&p).unwrap();
        assert!(
            !text.contains("= nan") && !text.contains("= inf") && !text.contains("= -inf"),
            "non-finite leaked: {text}"
        );
        let (back, err) = Config::load(&p);
        assert!(err.is_none());
        assert!(back.asr.temperature.is_finite());
        assert!(back.asr.silence_rms.is_finite());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn concurrent_saves_leave_one_complete_file_and_no_temp_files() {
        let dir = test_dir("concurrent-save");
        let p = dir.join(CONFIG_FILE);
        let handles: Vec<_> = (0..8u16)
            .map(|i| {
                let p = p.clone();
                std::thread::spawn(move || {
                    let c = Config {
                        listen_port: 9000 + i,
                        ..Config::default()
                    };
                    c.save(&p)
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap().unwrap();
        }
        let (back, err) = Config::load(&p);
        assert!(err.is_none(), "final file must parse: {err:?}");
        assert!((9000..9008).contains(&back.listen_port));
        assert!(
            tmp_files(&dir).is_empty(),
            "temp files left behind: {:?}",
            tmp_files(&dir)
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn presets_capture_and_restore_decode_settings() {
        let mut c = AsrSettings {
            language: "en".into(),
            beam_size: 4,
            ..AsrSettings::default()
        };
        let preset = c.to_preset("英文");
        c.language = "zh".into();
        c.beam_size = -1;
        c.apply_preset(&preset);
        assert_eq!(c.language, "en");
        assert_eq!(c.beam_size, 4);
    }

    #[test]
    fn terminals_are_in_the_ctrl_shift_v_list() {
        let apps = default_ctrl_shift_v_apps();
        assert!(apps.contains(&"windowsterminal.exe".to_string()));
        assert!(apps.contains(&"mintty.exe".to_string()));
        assert!(apps.contains(&"wt.exe".to_string()));
        // A browser must not be in it.
        assert!(!apps.contains(&"chrome.exe".to_string()));
    }

    #[test]
    fn mini_window_defaults_round_trip_and_clamp_opacity() {
        let c = Config::default();
        assert!(c.mini_window_enabled);
        assert_eq!(c.mini_window_mode, MiniWindowMode::Pill);
        assert_eq!(c.mini_window_x, None);
        assert_eq!(c.mini_window_y, None);
        assert_eq!(c.mini_window_opacity, 235);

        let custom = Config {
            mini_window_enabled: false,
            mini_window_mode: MiniWindowMode::Ball,
            mini_window_x: Some(-120),
            mini_window_y: Some(40),
            mini_window_opacity: 10,
            ..Config::default()
        }
        .sanitized();
        assert_eq!(custom.mini_window_opacity, 100);
        let toml_text = toml::to_string_pretty(&custom).unwrap();
        let back: Config = toml::from_str(&toml_text).unwrap();
        assert_eq!(back, custom);
    }
}
