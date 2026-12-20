//! Persisted settings. Everything the GUI can change lives in one `Config`
//! value that round-trips through `config.toml` next to the executable.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

use crate::asr::DEFAULT_PROMPT;
use crate::audio::GateConfig;
use crate::correct::{default_rules, TermRule};

pub const DEFAULT_MODEL_DIR: &str = r"E:\LlamaModels\models";
pub const DEFAULT_WHISPER_EXE: &str = r"E:\LlamaModels\runtime\whisper-cuda\Release\whisper-server.exe";
pub const DEFAULT_LISTEN_PORT: u16 = 7801;
pub const DEFAULT_WHISPER_PORT: u16 = 8181;
pub const CONFIG_FILE: &str = "config.toml";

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
            silence_rms: self.silence_rms.clamp(0.0001, 0.5),
            min_voice_seconds: self.min_voice_seconds.clamp(0.0, 10.0),
            normalize: self.normalize,
            max_gain: self.max_gain.clamp(1.0, 32.0),
        }
    }

    pub fn decode(&self) -> crate::asr::DecodeOptions {
        crate::asr::DecodeOptions {
            language: self.language.clone(),
            temperature: self.temperature.clamp(0.0, 1.0),
            best_of: self.best_of.min(16),
            beam_size: self.beam_size.clamp(-1, 16),
            initial_prompt: self.initial_prompt.clone(),
        }
    }

    pub fn to_preset(&self, name: &str) -> Preset {
        Preset {
            name: name.to_string(),
            language: self.language.clone(),
            temperature: self.temperature,
            best_of: self.best_of,
            beam_size: self.beam_size,
            no_fallback: self.no_fallback,
            initial_prompt: self.initial_prompt.clone(),
        }
    }

    #[allow(dead_code)]
    pub fn apply_preset(&mut self, p: &Preset) {
        self.language = p.language.clone();
        self.temperature = p.temperature;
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
    pub whisper_exe: String,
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
            whisper_exe: DEFAULT_WHISPER_EXE.into(),
            whisper_port: DEFAULT_WHISPER_PORT,
            model_dir: DEFAULT_MODEL_DIR.into(),
            autostart_engine: true,
            auto_inject: true,
            auto_enter: false,
            restore_delay_ms: 120,
            paste_delay_ms: 60,
            ctrl_shift_v_apps: default_ctrl_shift_v_apps(),
            asr: AsrSettings::default(),
            corrections: default_rules(),
            presets: vec![Preset::default()],
            export_dir: String::new(),
        }
    }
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
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return (Config::default(), None)
            }
            Err(e) => return (Config::default(), Some(format!("读取配置失败: {e}"))),
        };
        match toml::from_str::<Config>(&text) {
            Ok(cfg) => (cfg.sanitized(), None),
            Err(e) => (Config::default(), Some(format!("配置解析失败，已用默认值: {e}"))),
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        let text = toml::to_string_pretty(self).map_err(|e| format!("序列化配置失败: {e}"))?;
        if let Some(dir) = path.parent() {
            if !dir.as_os_str().is_empty() {
                std::fs::create_dir_all(dir).map_err(|e| format!("创建配置目录失败: {e}"))?;
            }
        }
        std::fs::write(path, text).map_err(|e| format!("写入配置失败: {e}"))
    }

    /// Clamps everything a hand-edited file could have put out of range.
    fn sanitized(mut self) -> Config {
        if self.listen_port == 0 {
            self.listen_port = DEFAULT_LISTEN_PORT;
        }
        if self.whisper_port == 0 {
            self.whisper_port = DEFAULT_WHISPER_PORT;
        }
        if self.model_dir.trim().is_empty() {
            self.model_dir = DEFAULT_MODEL_DIR.into();
        }
        if self.whisper_exe.trim().is_empty() {
            self.whisper_exe = DEFAULT_WHISPER_EXE.into();
        }
        self.restore_delay_ms = self.restore_delay_ms.clamp(20, 2000);
        self.paste_delay_ms = self.paste_delay_ms.clamp(10, 2000);
        self.asr.silence_rms = self.asr.silence_rms.clamp(0.0001, 0.5);
        self.asr.min_voice_seconds = self.asr.min_voice_seconds.clamp(0.0, 10.0);
        self.asr.max_gain = self.asr.max_gain.clamp(1.0, 32.0);
        self.asr.temperature = self.asr.temperature.clamp(0.0, 1.0);
        self.asr.best_of = self.asr.best_of.min(16);
        self.asr.beam_size = self.asr.beam_size.clamp(-1, 16);
        self.asr.threads = self.asr.threads.clamp(1, 32);
        if self.presets.is_empty() {
            self.presets.push(Preset::default());
        }
        if self.corrections.is_empty() {
            self.corrections = default_rules();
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
}

#[cfg(test)]
mod tests {
    use super::*;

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
    fn config_round_trips_through_toml() {
        let c = Config {
            auto_inject: false,
            auto_enter: true,
            asr: AsrSettings { language: "en".into(), beam_size: 5, ..AsrSettings::default() },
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
            asr: AsrSettings { temperature: 9.0, threads: 0, silence_rms: -1.0, ..AsrSettings::default() },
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
    fn empty_presets_and_corrections_are_repaired() {
        let mut c = Config::default();
        c.presets.clear();
        c.corrections.clear();
        let c = c.sanitized();
        assert_eq!(c.presets.len(), 1);
        assert!(!c.corrections.is_empty());
    }

    #[test]
    fn a_missing_file_loads_defaults_without_an_error() {
        let p = std::env::temp_dir().join("agentdeck-ime-does-not-exist.toml");
        let (cfg, err) = Config::load(&p);
        assert!(err.is_none());
        assert_eq!(cfg.listen_port, DEFAULT_LISTEN_PORT);
    }

    #[test]
    fn a_corrupt_file_loads_defaults_and_reports_why() {
        let p = std::env::temp_dir().join("agentdeck-ime-corrupt-test.toml");
        std::fs::write(&p, "this is not toml {{{").unwrap();
        let (cfg, err) = Config::load(&p);
        assert!(err.is_some());
        assert_eq!(cfg.listen_port, DEFAULT_LISTEN_PORT);
        let _ = std::fs::remove_file(&p);
    }

    #[test]
    fn save_then_load_returns_the_same_config() {
        let dir = std::env::temp_dir().join("agentdeck-ime-config-test");
        let _ = std::fs::create_dir_all(&dir);
        let p = dir.join(CONFIG_FILE);
        let c = Config {
            auto_enter: true,
            asr: AsrSettings { beam_size: 3, ..AsrSettings::default() },
            corrections: vec![TermRule::new("x", "y")],
            ..Config::default()
        };
        c.save(&p).unwrap();
        let (back, err) = Config::load(&p);
        assert!(err.is_none());
        assert_eq!(back, c);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn presets_capture_and_restore_decode_settings() {
        let mut c = AsrSettings { language: "en".into(), beam_size: 4, ..AsrSettings::default() };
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
}
