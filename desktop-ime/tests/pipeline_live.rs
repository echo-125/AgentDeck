//! Full pipeline against the real model: WAV on disk → energy gate → whisper
//! over HTTP → term correction.
//!
//! Ignored by default because it needs the CUDA model on this machine. Run it
//! explicitly:
//!
//! ```text
//! cargo test --release --test pipeline_live -- --ignored --nocapture
//! ```

use std::path::PathBuf;
use std::time::Duration;

use agentdeck_ime::engine::{self, EngineManager};
use agentdeck_ime::pipeline::Pipeline;
use agentdeck_ime::state::AppState;

fn repo_root() -> PathBuf {
    // .../desktop-ime/tests/pipeline_live.rs → repo root
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_default()
}

fn fixture(name: &str) -> Option<PathBuf> {
    let path = repo_root().join("desktop-asr").join(name);
    path.is_file().then_some(path)
}

#[test]
#[ignore = "needs the CUDA whisper-server and the 547 MB model on this machine"]
fn real_wav_is_transcribed_and_corrected() {
    let Some(wav) = fixture("zh-test.wav") else {
        eprintln!("fixture missing; skipping");
        return;
    };

    let cfg = agentdeck_ime::config::Config {
        auto_inject: false, // never touch the clipboard from a test
        whisper_port: 18199,
        ..Default::default()
    };
    let engine = EngineManager::new(cfg.whisper_port);
    let state = AppState::new(cfg.clone(), engine.clone(), None);

    let dir = PathBuf::from(&cfg.model_dir);
    let models = engine::scan_models(&dir).expect("model dir");
    let name = engine::pick_default(&models).expect("at least one ASR model");
    let model = models.into_iter().find(|m| m.name == name).unwrap();

    let exe = PathBuf::from(&cfg.whisper_exe);
    engine.start(&exe, &model, &cfg.asr).expect("start whisper-server");
    assert!(
        engine.wait_ready(Duration::from_secs(120)),
        "whisper-server did not become ready"
    );

    let pipeline = Pipeline::new(state.clone());
    let outcome = pipeline.run_wav_file(&wav).expect("transcribe");

    let _ = engine.stop();

    assert!(!outcome.skipped, "the fixture has real speech in it");
    assert!(
        !outcome.text.is_empty(),
        "whisper produced no text for a real speech clip"
    );
    println!("transcript: {}", outcome.text);
    println!("elapsed: {} ms", outcome.elapsed_ms);

    // The record must be replayable: WAV retained, text present.
    let records = state.store.list();
    assert_eq!(records.len(), 1);
    assert!(!records[0].pcm.is_empty(), "audio must be kept for replay/export");
    assert_eq!(records[0].text, outcome.text);
    assert!(records[0].err.is_empty());
}

#[test]
#[ignore = "needs the CUDA whisper-server and the 547 MB model on this machine"]
fn term_correction_is_applied_to_the_live_transcript() {
    let Some(wav) = fixture("zh-test.wav") else {
        return;
    };

    let cfg = agentdeck_ime::config::Config {
        auto_inject: false,
        whisper_port: 18198,
        ..Default::default()
    };
    let engine = EngineManager::new(cfg.whisper_port);
    let state = AppState::new(cfg.clone(), engine.clone(), None);

    let dir = PathBuf::from(&cfg.model_dir);
    let models = engine::scan_models(&dir).expect("model dir");
    let name = engine::pick_default(&models).expect("at least one ASR model");
    let model = models.into_iter().find(|m| m.name == name).unwrap();
    engine
        .start(&PathBuf::from(&cfg.whisper_exe), &model, &cfg.asr)
        .expect("start whisper-server");
    assert!(engine.wait_ready(Duration::from_secs(120)));

    let pipeline = Pipeline::new(state.clone());
    let outcome = pipeline.run_wav_file(&wav).expect("transcribe");
    let _ = engine.stop();

    // Whatever whisper heard, the stored text must already be the corrected
    // form: re-applying the rules changes nothing.
    let cfg_after = state.config();
    let again = agentdeck_ime::correct::correct(&outcome.text, &cfg_after.corrections);
    assert_eq!(again, outcome.text, "correction must be idempotent end to end");
}
