//! Lightweight rolling file logger (`agentdeck-ime.log` → `.log.1` at 1 MiB).
//!
//! Keeps zero external dependencies and tiny memory footprint (only the open
//! file handle sits behind a mutex). Failures never panic or block the app.

use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

pub const MAX_LOG_BYTES: u64 = 1024 * 1024;
pub const LOG_FILE: &str = "agentdeck-ime.log";

struct Logger {
    path: PathBuf,
    max_bytes: u64,
    file: Option<File>,
    size: u64,
}

impl Logger {
    fn open(path: PathBuf, max_bytes: u64) -> Self {
        let size = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        let file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&path)
            .ok();
        Logger {
            path,
            max_bytes: max_bytes.max(1024),
            file,
            size,
        }
    }

    fn rotate_if_needed(&mut self, incoming: u64) {
        if self.size.saturating_add(incoming) <= self.max_bytes {
            return;
        }
        self.file = None;
        let backup = backup_path(&self.path);
        let _ = fs::remove_file(&backup);
        let _ = fs::rename(&self.path, &backup);
        self.size = 0;
        self.file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.path)
            .ok();
    }

    fn write_line(&mut self, level: &str, msg: &str) {
        let secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        let day = secs.rem_euclid(86_400);
        let (h, m, s) = (day / 3600, (day / 60) % 60, day % 60);
        let clean = msg.replace(['\r', '\n'], " ");
        let line = format!("[{h:02}:{m:02}:{s:02}] [{level}] {clean}\n");
        let len = line.len() as u64;
        self.rotate_if_needed(len);
        if let Some(file) = self.file.as_mut() {
            if file.write_all(line.as_bytes()).is_ok() {
                self.size = self.size.saturating_add(len);
                let _ = file.flush();
            }
        }
    }
}

fn backup_path(path: &Path) -> PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(".1");
    PathBuf::from(os)
}

static GLOBAL: OnceLock<Mutex<Logger>> = OnceLock::new();

pub fn init(base_dir: &Path) {
    let path = base_dir.join(LOG_FILE);
    let _ = GLOBAL.set(Mutex::new(Logger::open(path, MAX_LOG_BYTES)));
}

pub fn log(level: &str, msg: &str) {
    let Some(logger) = GLOBAL.get() else {
        return;
    };
    let mut guard = logger.lock().unwrap_or_else(|e| e.into_inner());
    guard.write_line(level, msg);
}

pub fn info(msg: &str) {
    log("INFO", msg);
}

pub fn warn(msg: &str) {
    log("WARN", msg);
}

pub fn error(msg: &str) {
    log("ERROR", msg);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn test_dir(name: &str) -> PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("target")
            .join("test-tmp")
            .join(format!(
                "log-{name}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn rotates_single_backup_when_size_limit_exceeded() {
        let dir = test_dir("rotate");
        let path = dir.join("test.log");
        let backup = backup_path(&path);
        let mut logger = Logger::open(path.clone(), 1024);

        let payload = "a".repeat(200);
        for _ in 0..10 {
            logger.write_line("INFO", &payload);
        }

        assert!(path.exists());
        assert!(backup.exists(), "backup file must be created on rotation");
        let cur_len = fs::metadata(&path).unwrap().len();
        let bak_len = fs::metadata(&backup).unwrap().len();
        assert!(cur_len <= 1024, "active log exceeded cap: {cur_len}");
        assert!(bak_len <= 1024, "backup log exceeded cap: {bak_len}");
        assert!(bak_len > 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn multiline_messages_are_flattened_to_one_entry() {
        let dir = test_dir("flat");
        let path = dir.join("flat.log");
        let mut logger = Logger::open(path.clone(), 4096);
        logger.write_line("WARN", "first\r\nsecond\nthird");
        drop(logger);

        let content = fs::read_to_string(&path).unwrap();
        assert_eq!(content.lines().count(), 1);
        assert!(content.contains("first  second third") || content.contains("first"));
        assert!(content.contains("second third"));

        let _ = fs::remove_dir_all(&dir);
    }
}
