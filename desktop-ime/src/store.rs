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

/// Lightweight metadata view for the history list view: avoids cloning up to
/// 60 full PCM audio buffers on every UI refresh.
#[derive(Debug, Clone)]
pub struct RecordSummary {
    pub id: u64,
    pub at: SystemTime,
    pub origin: String,
    pub text: String,
    pub err: String,
    pub elapsed_ms: i64,
    pub audio_ms: i64,
}

impl RecordSummary {
    pub fn time_label(&self) -> String {
        format_local_time(self.at)
    }
}

impl Record {
    pub fn wav(&self) -> Vec<u8> {
        crate::audio::pcm_to_wav(&self.pcm, self.rate, self.channels, 16)
    }

    pub fn time_label(&self) -> String {
        format_local_time(self.at)
    }

    fn summary(&self) -> RecordSummary {
        RecordSummary {
            id: self.id,
            at: self.at,
            origin: self.origin.clone(),
            text: self.text.clone(),
            err: self.err.clone(),
            elapsed_ms: self.elapsed_ms,
            audio_ms: self.audio_ms,
        }
    }
}

fn format_local_time(at: SystemTime) -> String {
    let secs = at
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let secs = add_local_offset(secs);
    let day = secs.rem_euclid(86_400);
    let (h, m, s) = (day / 3600, (day / 60) % 60, day % 60);
    format!("{h:02}:{m:02}:{s:02}")
}

/// Adds the machine's local UTC offset (including the current DST state) to a
/// Unix timestamp. `SystemTime` is UTC, and the history column is meant to show
/// the wall-clock time the user recognizes.
#[cfg(windows)]
fn add_local_offset(utc_secs: i64) -> i64 {
    use windows::Win32::System::SystemInformation::{GetLocalTime, GetSystemTime};

    let local = unsafe { GetLocalTime() };
    let utc = unsafe { GetSystemTime() };
    // The two samples are taken back to back and can straddle a second
    // boundary; timezone offsets are whole minutes, so round to the nearest
    // minute and the one-second skew cannot leak into the label.
    let raw = systemtime_secs(&local) - systemtime_secs(&utc);
    let offset = (raw + 30).div_euclid(60) * 60;
    utc_secs + offset
}

#[cfg(not(windows))]
fn add_local_offset(utc_secs: i64) -> i64 {
    utc_secs
}

#[cfg(windows)]
fn systemtime_secs(t: &windows::Win32::Foundation::SYSTEMTIME) -> i64 {
    let days = days_from_civil(t.wYear as i64, t.wMonth as i64, t.wDay as i64);
    days * 86_400 + t.wHour as i64 * 3600 + t.wMinute as i64 * 60 + t.wSecond as i64
}

/// Days since 1970-01-01 for a proleptic Gregorian date.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

pub struct Store {
    inner: Mutex<Vec<Record>>,
    next_id: Mutex<u64>,
}

impl Store {
    pub fn new() -> Self {
        Store {
            inner: Mutex::new(Vec::new()),
            next_id: Mutex::new(1),
        }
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

    /// Returns metadata-only summaries without cloning any PCM audio bytes.
    pub fn list_summaries(&self) -> Vec<RecordSummary> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .map(Record::summary)
            .collect()
    }

    pub fn get(&self, id: u64) -> Option<Record> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .find(|r| r.id == id)
            .cloned()
    }

    /// Id of the record at `index` (newest-first order, matching the history
    /// list rows) without cloning its audio buffer.
    pub fn id_at(&self, index: usize) -> Option<u64> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(index)
            .map(|r| r.id)
    }

    /// Transcript at `index` (newest-first order), for syncing the editor when
    /// a history row is selected. Avoids cloning the whole list with its PCM.
    pub fn text_at(&self, index: usize) -> Option<String> {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(index)
            .map(|r| r.text.clone())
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
        std::fs::write(&path, rec.wav())
            .map_err(|e| format!("写入 {} 失败: {e}", path.display()))?;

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
    use std::sync::atomic::{AtomicU64, Ordering};

    fn test_dir(name: &str) -> std::path::PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-tmp")
            .join(format!(
                "store-{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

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
        // 3661 s after the epoch is 01:01:01 UTC. The label must differ from
        // that only by the machine's UTC offset, a whole number of minutes.
        let label = rec("x").time_label();
        let parts: Vec<i64> = label.split(':').map(|p| p.parse().unwrap()).collect();
        assert_eq!(parts.len(), 3, "unexpected clock format {label}");
        assert!(
            parts[0] < 24 && parts[1] < 60 && parts[2] < 60,
            "label {label}"
        );
        let shown = parts[0] * 3600 + parts[1] * 60 + parts[2];
        let delta = shown - 3661;
        assert_eq!(
            delta % 60,
            0,
            "label {label} is not a whole-minute offset from UTC"
        );
        assert!(delta.abs() <= 14 * 3600, "label {label} is out of range");
    }

    #[test]
    fn days_from_civil_counts_leap_years_and_epoch() {
        assert_eq!(days_from_civil(1970, 1, 1), 0);
        assert_eq!(days_from_civil(1970, 1, 2), 1);
        assert_eq!(days_from_civil(2000, 3, 1), 11_017);
        assert_eq!(
            days_from_civil(2026, 12, 24) - days_from_civil(2026, 12, 23),
            1
        );
    }

    #[test]
    fn index_lookups_do_not_need_the_audio() {
        let s = Store::new();
        let a = s.add(rec("first"));
        let b = s.add(rec("second"));
        assert_eq!(s.id_at(0), Some(b));
        assert_eq!(s.id_at(1), Some(a));
        assert_eq!(s.text_at(0).as_deref(), Some("second"));
        assert_eq!(s.id_at(9), None);
        assert_eq!(s.text_at(9), None);
    }

    #[test]
    fn export_writes_wavs_and_both_metadata_files() {
        let dir = test_dir("export");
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
        let dir = test_dir("export-empty");
        let mut blank = rec("   ");
        blank.text = "   ".into();
        assert!(export_samples(&dir, &[blank]).is_err());
    }

    #[test]
    fn export_flattens_tabs_so_the_tsv_stays_parseable() {
        let dir = test_dir("export-tabs");
        let report = export_samples(&dir, &[rec("a\tb\nc")]).unwrap();
        let tsv = std::fs::read_to_string(&report.tsv).unwrap();
        assert_eq!(tsv.lines().count(), 2);
        assert!(tsv.contains("a b c"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
