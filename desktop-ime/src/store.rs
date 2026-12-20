//! In-memory transcript history plus the fine-tune export.
//!
//! Records keep their WAV so the GUI can replay a clip, re-run it against new
//! parameters, and export `WAV + corrected text` pairs for real LoRA work later.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

pub const MAX_RECORDS: usize = 60;

#[derive(Debug, Clone)]
pub struct Record {
    pub id: u64,
    pub at: SystemTime,
    /// `net`, `mic`, `import`, or `rerun`.
    pub source: String,
    /// Device name or file name the audio came from.
    pub origin: String,
    pub model: String,
    pub raw: String,
    pub text: String,
    pub err: String,
    pub elapsed_ms: i64,
    pub audio_ms: i64,
    pub rate: u32,
    pub channels: u16,
    /// 16-bit PCM, already preprocessed.
    pub pcm: Vec<u8>,
}

impl Record {
    pub fn wav(&self) -> Vec<u8> {
        crate::audio::pcm_to_wav(&self.pcm, self.rate, self.channels, 16)
    }

    pub fn time_label(&self) -> String {
        let secs = self
            .at
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let (h, m, s) = ((secs / 3600) % 24, (secs / 60) % 60, secs % 60);
        format!("{h:02}:{m:02}:{s:02}")
    }
}

pub struct Store {
    inner: Mutex<Vec<Record>>,
    next_id: Mutex<u64>,
}

impl Store {
    pub fn new() -> Self {
        Store { inner: Mutex::new(Vec::new()), next_id: Mutex::new(1) }
    }

    /// Newest first. Returns the assigned id.
    pub fn add(&self, mut rec: Record) -> u64 {
        let mut next = self.next_id.lock().unwrap_or_else(|e| e.into_inner());
        let id = *next;
        *next += 1;
        rec.id = id;
        let mut list = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        list.insert(0, rec);
        list.truncate(MAX_RECORDS);
        id
    }

    pub fn list(&self) -> Vec<Record> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    pub fn get(&self, id: u64) -> Option<Record> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|r| r.id == id)
            .cloned()
    }

    /// Edits the transcript a human corrected. This is what makes a record
    /// exportable as a training sample.
    pub fn set_text(&self, id: u64, text: &str) -> bool {
        let mut list = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(r) = list.iter_mut().find(|r| r.id == id) {
            r.text = text.to_string();
            true
        } else {
            false
        }
    }

    pub fn clear(&self) {
        self.inner.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
}

impl Default for Store {
    fn default() -> Self {
        Self::new()
    }
}

/// Result of exporting one or more samples.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExportReport {
    pub dir: PathBuf,
    pub samples: usize,
    pub jsonl: PathBuf,
    pub tsv: PathBuf,
}

/// Writes `wav/NNNN.wav` plus a `metadata.jsonl` and `metadata.tsv`, the two
/// shapes whisper and most Qwen3-ASR fine-tuning scripts accept.
///
/// Only records with a non-empty transcript are exported: a sample with no text
/// teaches the model nothing and usually means the clip was never reviewed.
pub fn export_samples(dir: &Path, records: &[Record]) -> Result<ExportReport, String> {
    let usable: Vec<&Record> = records
        .iter()
        .filter(|r| !r.text.trim().is_empty() && !r.pcm.is_empty())
        .collect();
    if usable.is_empty() {
        return Err("没有可导出的样本：需要非空文本和音频".into());
    }

    let wav_dir = dir.join("wav");
    std::fs::create_dir_all(&wav_dir).map_err(|e| format!("创建导出目录失败: {e}"))?;

    let mut jsonl = String::new();
    let mut tsv = String::from("path\tsentence\n");
    for (i, rec) in usable.iter().enumerate() {
        let name = format!("{:04}.wav", i + 1);
        let path = wav_dir.join(&name);
        std::fs::write(&path, rec.wav()).map_err(|e| format!("写入 {} 失败: {e}", path.display()))?;

        let rel = format!("wav/{name}");
        let json = serde_json::json!({
            "audio": { "path": rel },
            "sentence": rec.text,
            "duration_ms": rec.audio_ms,
            "sample_rate": rec.rate,
            "source": rec.source,
            "origin": rec.origin,
            "model": rec.model,
            "raw_asr": rec.raw,
        });
        jsonl.push_str(&serde_json::to_string(&json).map_err(|e| e.to_string())?);
        jsonl.push('\n');
        // Tabs and newlines would break the TSV; the JSONL keeps the original.
        let flat = rec.text.replace(['\t', '\n', '\r'], " ");
        tsv.push_str(&format!("{rel}\t{flat}\n"));
    }

    let jsonl_path = dir.join("metadata.jsonl");
    let tsv_path = dir.join("metadata.tsv");
    std::fs::write(&jsonl_path, jsonl).map_err(|e| format!("写入 JSONL 失败: {e}"))?;
    std::fs::write(&tsv_path, tsv).map_err(|e| format!("写入 TSV 失败: {e}"))?;

    Ok(ExportReport {
        dir: dir.to_path_buf(),
        samples: usable.len(),
        jsonl: jsonl_path,
        tsv: tsv_path,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rec(text: &str) -> Record {
        Record {
            id: 0,
            at: UNIX_EPOCH + std::time::Duration::from_secs(3661),
            source: "net".into(),
            origin: "iPhone 4s".into(),
            model: "whisper.cpp / turbo".into(),
            raw: text.to_string(),
            text: text.to_string(),
            err: String::new(),
            elapsed_ms: 412,
            audio_ms: 1200,
            rate: 16_000,
            channels: 1,
            pcm: vec![0u8; 32],
        }
    }

    #[test]
    fn store_returns_newest_first_and_assigns_ids() {
        let s = Store::new();
        s.add(rec("first"));
        s.add(rec("second"));
        let list = s.list();
        assert_eq!(list[0].text, "second");
        assert_eq!(list[1].text, "first");
        assert!(list[0].id > list[1].id);
    }

    #[test]
    fn store_is_bounded() {
        let s = Store::new();
        for i in 0..MAX_RECORDS + 10 {
            s.add(rec(&format!("r{i}")));
        }
        assert_eq!(s.list().len(), MAX_RECORDS);
    }

    #[test]
    fn text_edits_persist_against_the_right_record() {
        let s = Store::new();
        let a = s.add(rec("wrong a"));
        let b = s.add(rec("wrong b"));
        assert!(s.set_text(a, "fixed a"));
        assert_eq!(s.get(a).unwrap().text, "fixed a");
        assert_eq!(s.get(b).unwrap().text, "wrong b");
        assert!(!s.set_text(9999, "nope"));
    }

    #[test]
    fn wav_reconstruction_is_playable() {
        let r = rec("x");
        let wav = r.wav();
        let info = crate::audio::wav_info(&wav).unwrap();
        assert_eq!(info.rate, 16_000);
        assert_eq!(info.data(&wav).len(), 32);
    }

    #[test]
    fn time_label_is_wall_clock() {
        assert_eq!(rec("x").time_label(), "01:01:01");
    }

    #[test]
    fn export_writes_wavs_and_both_metadata_files() {
        let dir = std::env::temp_dir().join("agentdeck-ime-export-test");
        let _ = std::fs::remove_dir_all(&dir);
        let records = vec![rec("帮我编译这个项目"), rec("cargo build")];
        let report = export_samples(&dir, &records).unwrap();
        assert_eq!(report.samples, 2);
        assert!(report.jsonl.exists());
        assert!(report.tsv.exists());
        assert!(dir.join("wav/0001.wav").exists());
        assert!(dir.join("wav/0002.wav").exists());

        let jsonl = std::fs::read_to_string(&report.jsonl).unwrap();
        assert_eq!(jsonl.lines().count(), 2);
        let first: serde_json::Value = serde_json::from_str(jsonl.lines().next().unwrap()).unwrap();
        assert_eq!(first["sentence"], "帮我编译这个项目");
        assert_eq!(first["audio"]["path"], "wav/0001.wav");

        let tsv = std::fs::read_to_string(&report.tsv).unwrap();
        assert!(tsv.starts_with("path\tsentence\n"));
        assert!(tsv.contains("wav/0001.wav\t帮我编译这个项目"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn export_skips_empty_transcripts_and_refuses_when_nothing_is_left() {
        let dir = std::env::temp_dir().join("agentdeck-ime-export-empty");
        let _ = std::fs::remove_dir_all(&dir);
        let mut blank = rec("   ");
        blank.text = "   ".into();
        assert!(export_samples(&dir, &[blank]).is_err());
    }

    #[test]
    fn export_flattens_tabs_so_the_tsv_stays_parseable() {
        let dir = std::env::temp_dir().join("agentdeck-ime-export-tabs");
        let _ = std::fs::remove_dir_all(&dir);
        let report = export_samples(&dir, &[rec("a\tb\nc")]).unwrap();
        let tsv = std::fs::read_to_string(&report.tsv).unwrap();
        assert_eq!(tsv.lines().count(), 2);
        assert!(tsv.contains("a b c"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
