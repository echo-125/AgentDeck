//! The one path every utterance takes: preprocess → ASR → term correction →
//! clipboard injection.
//!
//! All three audio sources (LAN device, local mic, imported WAV) funnel through
//! `Pipeline::run`, so a fix here fixes every source at once.

use std::sync::Arc;
use std::time::Instant;

use crate::asr::{AsrEngine, AsrError, LlamaHttp, WhisperHttp};
use crate::audio;
use crate::config::AsrBackend;
use crate::correct;
use crate::engine::EngineStatus;
use crate::state::{AppState, Notify};
use crate::store::Record;

fn make_asr_engine(status: &EngineStatus) -> Box<dyn AsrEngine> {
    match status.backend {
        AsrBackend::Whisper => Box::new(WhisperHttp::new(
            "127.0.0.1",
            status.port,
            status.model.clone(),
        )),
        AsrBackend::Llama => Box::new(LlamaHttp::new(
            "127.0.0.1",
            status.port,
            status.model.clone(),
        )),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub record_id: u64,
    pub raw: String,
    pub text: String,
    pub elapsed_ms: i64,
    pub skipped: bool,
    pub injected: bool,
    pub summary: String,
    pub reason: String,
}

pub struct Pipeline {
    state: Arc<AppState>,
}

impl Pipeline {
    pub fn new(state: Arc<AppState>) -> Self {
        Pipeline { state }
    }

    /// Preprocesses and transcribes one utterance, records it, and (when the
    /// toggles say so) pastes it at the caret.
    ///
    /// Returns `skipped: true` for silence rather than an error: a device that
    /// pressed the button in a quiet room is normal, not a fault.
    pub fn run(&self, pcm: &[u8], rate: u32, channels: u16, source: &str, origin: &str) -> Outcome {
        let cfg = self.state.config();
        let gate = cfg.asr.gate();
        // Normalize any heterogeneous hardware stream (8..48 kHz, 1..2 ch) into
        // 16 kHz mono 16-bit LE before VAD and ASR.
        let normalized_owned;
        let (norm_pcm, norm_rate, norm_ch) = if rate != audio::TARGET_SAMPLE_RATE || channels != 1 {
            normalized_owned = audio::to_mono_16k(pcm, rate, channels);
            (normalized_owned.as_slice(), audio::TARGET_SAMPLE_RATE, 1u16)
        } else {
            (pcm, rate, channels)
        };
        let pre = audio::preprocess(norm_pcm, norm_rate, norm_ch, 16, gate);
        let audio_ms = if pre.skipped {
            audio::pcm_duration_ms(norm_pcm.len(), norm_rate, norm_ch, 16)
        } else {
            pre.stats.trimmed_ms
        };

        if pre.skipped {
            self.state.set_idle_if_quiet();
            self.state.set_last_inject(pre.reason.to_string());
            self.state.notify(Notify::Status);
            return Outcome {
                record_id: 0,
                raw: String::new(),
                text: String::new(),
                elapsed_ms: 0,
                skipped: true,
                injected: false,
                summary: pre.reason.to_string(),
                reason: pre.reason.to_string(),
            };
        }

        self.state.set_level_if_not_recording(pre.stats.rms, "推理中");
        self.state.notify(Notify::Status);

        let wav_bytes = audio::pcm_to_wav(&pre.pcm, norm_rate, norm_ch, 16);
        if cfg.save_last_wav {
            let last_wav = crate::config::Config::base_dir().join("last.wav");
            if let Err(e) = std::fs::write(&last_wav, &wav_bytes) {
                crate::win::log::warn(&format!("写入 last.wav 失败: {e}"));
            }
        }

        let engine_status = self.state.engine.status();
        let engine = make_asr_engine(&engine_status);
        let started = Instant::now();
        let result = engine.transcribe(&wav_bytes, &cfg.asr.decode());
        let elapsed_ms = started.elapsed().as_millis() as i64;

        let (raw, text, err) = match result {
            Ok(text) => {
                let mut corrected = if cfg.asr.apply_corrections {
                    let base = crate::config::Config::base_dir();
                    let rules_path = if cfg.rules_file.trim().is_empty() {
                        base.join("rules.txt")
                    } else {
                        let p = std::path::PathBuf::from(cfg.rules_file.trim());
                        if p.is_absolute() {
                            p
                        } else {
                            base.join(p)
                        }
                    };
                    let pinyin_path = base.join("pinyin.txt");
                    correct::correct_with_external_files(
                        &text,
                        &cfg.corrections,
                        &rules_path,
                        &pinyin_path,
                    )
                } else {
                    text.trim().to_string()
                };
                if cfg.trash_punc_thresh > 0 {
                    corrected = correct::strip_trailing_punc(&corrected, cfg.trash_punc_thresh);
                }
                (text, corrected, String::new())
            }
            Err(e) => (String::new(), String::new(), describe(&e)),
        };

        let id = self.state.store.add(Record {
            id: 0,
            at: std::time::SystemTime::now(),
            source: source.to_string(),
            origin: origin.to_string(),
            model: engine.name(),
            raw: raw.clone(),
            text: text.clone(),
            err: err.clone(),
            elapsed_ms,
            audio_ms,
            rate: norm_rate,
            channels: norm_ch,
            pcm: pre.pcm.clone(),
        });

        let mut injected = false;
        let summary;
        if !err.is_empty() {
            crate::win::log::warn(&format!("识别失败: {err}"));
            self.state.set_level_if_not_recording(0.0, "出错");
            summary = short_asr_error(&err);
            self.state
                .record_inject_event(false, true, summary.clone(), err.clone(), "");
        } else if text.trim().is_empty() {
            self.state.set_idle_if_quiet();
            summary = "识别结果为空".to_string();
            self.state.set_last_inject(summary.clone());
        } else if self.state.toggles.auto_inject() {
            let policy = crate::win::inject::InjectPolicy {
                auto_enter: self.state.toggles.auto_enter(),
                restore_delay_ms: cfg.restore_delay_ms,
                paste_delay_ms: cfg.paste_delay_ms,
                ctrl_shift_v_apps: &cfg.ctrl_shift_v_apps,
                direct_apps: &cfg.direct_apps,
                paste_apps: &cfg.paste_apps,
                enter_apps: &cfg.enter_apps,
            };
            let report = crate::win::inject::deliver_with_policy(
                windows::Win32::Foundation::HWND::default(),
                &text,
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
            injected = report.delivered;
            summary = full.clone();
            self.state
                .record_inject_event(report.delivered, !report.delivered, short, full, preview);
            self.state.set_idle_if_quiet();
        } else {
            let full = format!("仅调试转写（未上屏）: {text}");
            summary = full.clone();
            self.state.set_last_inject(full);
            self.state.set_idle_if_quiet();
        }

        self.state.notify(Notify::History);
        self.state.notify(Notify::Status);
        self.state
            .toggles
            .last_record
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);

        Outcome {
            record_id: id,
            raw,
            text,
            elapsed_ms,
            skipped: false,
            injected,
            summary,
            reason: err,
        }
    }

    /// Re-runs a stored record against the *current* model and parameters
    /// without touching the original. Used for A/B comparison in the GUI.
    pub fn rerun(&self, record_id: u64) -> Result<Record, String> {
        let cfg = self.state.config();
        let rec = self
            .state
            .store
            .get(record_id)
            .ok_or_else(|| "记录不存在".to_string())?;
        let engine_status = self.state.engine.status();
        if !engine_status.running {
            return Err("ASR 服务未启动".into());
        }
        let engine = make_asr_engine(&engine_status);
        let started = Instant::now();
        let raw = engine
            .transcribe(&rec.wav(), &cfg.asr.decode())
            .map_err(|e| describe(&e))?;
        let elapsed_ms = started.elapsed().as_millis() as i64;
        let text = if cfg.asr.apply_corrections {
            correct::correct(&raw, &cfg.corrections)
        } else {
            raw.trim().to_string()
        };

        let new_id = self.state.store.add(Record {
            id: 0,
            at: std::time::SystemTime::now(),
            source: "rerun".into(),
            origin: rec.origin.clone(),
            model: engine.name(),
            raw,
            text,
            err: String::new(),
            elapsed_ms,
            audio_ms: rec.audio_ms,
            rate: rec.rate,
            channels: rec.channels,
            pcm: rec.pcm.clone(),
        });
        self.state.notify(Notify::History);
        self.state
            .store
            .get(new_id)
            .ok_or_else(|| "重跑记录写入失败".to_string())
    }

    /// Transcribes an imported WAV file. This is the "no phone on the desk"
    /// debug path: pick a file, see what the model hears, watch it land in the
    /// focused window.
    pub fn run_wav_file(&self, path: &std::path::Path) -> Result<Outcome, String> {
        use std::io::Read as _;

        let file = std::fs::File::open(path).map_err(|e| format!("读取 WAV 失败: {e}"))?;
        let mut bytes = Vec::new();
        // Limit while reading instead of trusting metadata or loading first: a
        // WAV can grow between stat and read, and a FIFO has no useful size.
        file.take(crate::asr::MAX_WAV_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
            .map_err(|e| format!("读取 WAV 失败: {e}"))?;
        if bytes.len() > crate::asr::MAX_WAV_BYTES {
            return Err(format!(
                "WAV 文件超过 {} MiB 上限",
                crate::asr::MAX_WAV_BYTES / (1024 * 1024)
            ));
        }
        let info = audio::wav_info(&bytes).map_err(|e| e.to_string())?;
        if info.bits != 16 {
            return Err(format!("只支持 16-bit PCM，该文件是 {}-bit", info.bits));
        }
        let name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("import.wav")
            .to_string();
        Ok(self.run(info.data(&bytes), info.rate, info.channels, "import", &name))
    }
}

fn describe(e: &AsrError) -> String {
    e.to_string()
}

fn short_asr_error(err: &str) -> String {
    if err.contains("超时") {
        "识别超时".into()
    } else if err.contains("不可达") {
        "ASR 未连接".into()
    } else {
        "识别失败".into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::engine::EngineManager;
    use crate::state::AppState;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn test_dir(name: &str) -> std::path::PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-tmp")
            .join(format!(
                "pipeline-{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    /// A state with the engine deliberately pointed at a dead port, so the
    /// "ASR not running" path is what every test exercises. Auto-inject is off
    /// so a test can never touch the real clipboard.
    fn state_with() -> Arc<AppState> {
        let cfg = crate::config::Config {
            auto_inject: false,
            whisper_port: 1,
            ..Default::default()
        };
        AppState::new(cfg, EngineManager::new(1), None)
    }

    #[test]
    fn silence_is_skipped_without_touching_the_engine() {
        let st = state_with();
        let pipe = Pipeline::new(st.clone());
        let pcm = vec![0u8; 32_000];
        let out = pipe.run(&pcm, 16_000, 1, "net", "test");
        assert!(out.skipped);
        assert_eq!(out.reason, audio::REASON_SILENT);
        assert!(st.store.list().is_empty());
    }

    #[test]
    fn a_dead_engine_produces_a_recorded_error_not_a_panic() {
        let st = state_with();
        let pipe = Pipeline::new(st.clone());
        // 800 ms of a loud tone so the gate lets it through.
        let mut pcm = Vec::new();
        for i in 0..12_800 {
            let phase = i as f32 * 2.0 * std::f32::consts::PI * 220.0 / 16_000.0;
            let v = (phase.sin() * 0.5 * 32767.0) as i16;
            pcm.extend_from_slice(&v.to_le_bytes());
        }
        let out = pipe.run(&pcm, 16_000, 1, "net", "test");
        assert!(!out.skipped);
        assert!(!out.reason.is_empty());
        let list = st.store.list();
        assert_eq!(list.len(), 1);
        assert!(!list[0].err.is_empty());
        assert!(list[0].text.is_empty());
    }

    #[test]
    fn rerun_refuses_when_the_engine_is_down() {
        let st = state_with();
        let pipe = Pipeline::new(st.clone());
        let id = st.store.add(Record {
            id: 0,
            at: std::time::SystemTime::now(),
            source: "net".into(),
            origin: "x".into(),
            model: "m".into(),
            raw: "raw".into(),
            text: "text".into(),
            err: String::new(),
            elapsed_ms: 10,
            audio_ms: 500,
            rate: 16_000,
            channels: 1,
            pcm: vec![0u8; 64],
        });
        assert!(pipe.rerun(id).unwrap_err().contains("未启动"));
    }

    #[test]
    fn rerun_of_a_missing_record_reports_it() {
        let st = state_with();
        assert!(Pipeline::new(st).rerun(4242).is_err());
    }

    #[test]
    fn importing_a_bad_wav_reports_the_problem() {
        let st = state_with();
        let pipe = Pipeline::new(st);
        let dir = test_dir("bad-wav");
        let p = dir.join("bad.wav");
        std::fs::write(&p, b"definitely not a wav").unwrap();
        assert!(pipe.run_wav_file(&p).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn importing_an_oversized_wav_is_refused_before_reading_it_all() {
        let st = state_with();
        let pipe = Pipeline::new(st);
        let dir = test_dir("oversized-wav");
        let p = dir.join("too-big.wav");
        let file = std::fs::File::create(&p).unwrap();
        file.set_len(crate::asr::MAX_WAV_BYTES as u64 + 1).unwrap();
        let err = pipe.run_wav_file(&p).unwrap_err();
        assert!(err.contains("上限"), "unexpected error: {err}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn importing_a_missing_file_reports_it() {
        let st = state_with();
        let pipe = Pipeline::new(st);
        assert!(pipe
            .run_wav_file(std::path::Path::new(r"E:\nope\none.wav"))
            .is_err());
    }
}
