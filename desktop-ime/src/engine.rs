//! `whisper-server` process lifecycle: model discovery, start/stop/restart,
//! import, VRAM reporting.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::config::AsrSettings;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ModelInfo {
    pub name: String,
    pub path: PathBuf,
    pub size_bytes: u64,
    /// Free-form note the user can attach in the model tab.
    pub note: String,
}

impl ModelInfo {
    pub fn size_mb(&self) -> f64 {
        self.size_bytes as f64 / 1_048_576.0
    }

    pub fn size_label(&self) -> String {
        format!("{:.0} MB", self.size_mb())
    }
}

/// ASR model files worth offering. Instruct GGUFs are chat models, not ASR.
pub fn is_asr_model(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.contains("instruct") {
        return false;
    }
    lower.ends_with(".bin") || lower.ends_with(".gguf") || lower.ends_with(".onnx")
}

pub fn scan_models(dir: &Path) -> Result<Vec<ModelInfo>, String> {
    let entries = std::fs::read_dir(dir).map_err(|e| format!("读取模型目录失败: {e}"))?;
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !is_asr_model(name) {
            continue;
        }
        let size = entry.metadata().map(|m| m.len()).unwrap_or(0);
        out.push(ModelInfo { name: name.to_string(), path, size_bytes: size, note: String::new() });
    }
    out.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(out)
}

/// Picks the turbo model when present, else the largest file: quantization of
/// the same model is bigger when it is better.
pub fn pick_default(models: &[ModelInfo]) -> Option<String> {
    if models.is_empty() {
        return None;
    }
    if let Some(m) = models.iter().find(|m| m.name.contains("turbo")) {
        return Some(m.name.clone());
    }
    models
        .iter()
        .max_by_key(|m| m.size_bytes)
        .map(|m| m.name.clone())
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EngineStatus {
    pub running: bool,
    pub model: String,
    pub port: u16,
    pub started_label: String,
    pub last_error: String,
    pub pid: Option<u32>,
}

pub struct EngineManager {
    state: Mutex<EngineState>,
}

struct EngineState {
    child: Option<Child>,
    model: String,
    port: u16,
    started: Option<Instant>,
    last_error: String,
    log_tail: Vec<String>,
}

impl EngineManager {
    pub fn new(port: u16) -> Arc<Self> {
        Arc::new(EngineManager {
            state: Mutex::new(EngineState {
                child: None,
                model: String::new(),
                port,
                started: None,
                last_error: String::new(),
                log_tail: Vec::new(),
            }),
        })
    }

    pub fn set_port(&self, port: u16) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.port = port;
    }

    pub fn status(&self) -> EngineStatus {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        // Reap a dead child so the status light does not lie after a crash.
        if let Some(child) = st.child.as_mut() {
            if let Ok(Some(code)) = child.try_wait() {
                st.child = None;
                st.started = None;
                st.last_error = format!("whisper-server 已退出 (code {code:?})");
            }
        }
        EngineStatus {
            running: st.child.is_some(),
            model: st.model.clone(),
            port: st.port,
            started_label: st
                .started
                .map(|t| {
                    let s = t.elapsed().as_secs();
                    format!("{:02}:{:02}:{:02}", s / 3600, (s / 60) % 60, s % 60)
                })
                .unwrap_or_default(),
            last_error: st.last_error.clone(),
            pid: st.child.as_ref().map(Child::id),
        }
    }

    /// Builds the argument vector. Kept separate so the flag set is testable
    /// without spawning anything.
    pub fn args(settings: &AsrSettings, model_path: &Path, port: u16) -> Vec<String> {
        let mut args = vec![
            "-m".into(),
            model_path.display().to_string(),
            "--host".into(),
            "127.0.0.1".into(),
            "--port".into(),
            port.to_string(),
            "-l".into(),
            settings.language.clone(),
            "-t".into(),
            settings.threads.to_string(),
            "-bo".into(),
            settings.best_of.to_string(),
        ];
        if settings.no_fallback {
            args.push("-nf".into());
        }
        if settings.beam_size > 0 {
            args.push("-bs".into());
            args.push(settings.beam_size.to_string());
        }
        args
    }

    pub fn start(&self, exe: &Path, model: &ModelInfo, settings: &AsrSettings) -> Result<(), String> {
        if self.status().running {
            return Ok(());
        }
        if !exe.is_file() {
            return Err(format!("找不到 whisper-server: {}", exe.display()));
        }
        if !model.path.is_file() {
            return Err(format!("找不到模型文件: {}", model.path.display()));
        }

        let port = self.state.lock().unwrap_or_else(|e| e.into_inner()).port;
        // A previous run may have left a server holding this port (killed app,
        // crashed session). Starting another would produce two processes
        // fighting over the same socket and double the VRAM use.
        let strays = kill_strays_on_port(port);
        let args = Self::args(settings, &model.path, port);
        let mut cmd = Command::new(exe);
        cmd.args(&args)
            .current_dir(exe.parent().unwrap_or_else(|| Path::new(".")))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW);

        let child = cmd.spawn().map_err(|e| format!("启动 whisper-server 失败: {e}"))?;
        let pid = child.id();
        // Bind the child to this process so a hard kill cannot leave it running
        // and holding VRAM while the next launch starts a second copy.
        let adopted = crate::win::job::adopt(pid);

        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.child = Some(child);
        st.model = model.name.clone();
        st.started = Some(Instant::now());
        st.last_error.clear();
        st.log_tail.clear();
        st.log_tail.push(format!("started pid={pid} port={port}"));
        if strays > 0 {
            st.log_tail.push(format!("reaped {strays} stale server(s) on port {port}"));
        }
        if !adopted {
            st.log_tail.push("warning: job object adoption failed".into());
        }
        st.log_tail.push(format!("args: {}", args.join(" ")));
        Ok(())
    }

    pub fn stop(&self) -> Result<(), String> {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let Some(mut child) = st.child.take() else {
            return Ok(());
        };
        st.started = None;
        let _ = child.kill();
        let _ = child.wait();
        st.log_tail.push("stopped".into());
        Ok(())
    }

    pub fn restart(&self, exe: &Path, model: &ModelInfo, settings: &AsrSettings) -> Result<(), String> {
        self.stop()?;
        std::thread::sleep(Duration::from_millis(250));
        self.start(exe, model, settings)
    }

    /// Polls the inference port until the server accepts connections.
    pub fn wait_ready(&self, timeout: Duration) -> bool {
        let port = self.state.lock().unwrap_or_else(|e| e.into_inner()).port;
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if crate::asr::probe("127.0.0.1", port, Duration::from_millis(300)) {
                return true;
            }
            if !self.status().running {
                return false;
            }
            std::thread::sleep(Duration::from_millis(300));
        }
        false
    }
}

impl Drop for EngineManager {
    fn drop(&mut self) {
        if let Ok(mut st) = self.state.lock() {
            if let Some(mut child) = st.child.take() {
                let _ = child.kill();
                let _ = child.wait();
            }
        }
    }
}

/// Copies or registers a model into the managed directory. Same-volume moves
/// are instant; cross-volume copies show progress only in the log.
pub fn import_model(src: &Path, model_dir: &Path) -> Result<PathBuf, String> {
    let name = src
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| "源文件没有文件名".to_string())?;
    if !is_asr_model(name) {
        return Err(format!("不支持的模型扩展名: {name}"));
    }
    if !src.is_file() {
        return Err(format!("源文件不存在: {}", src.display()));
    }
    std::fs::create_dir_all(model_dir).map_err(|e| format!("创建模型目录失败: {e}"))?;
    let dest = model_dir.join(name);
    if dest == src {
        return Ok(dest);
    }
    std::fs::copy(src, &dest).map_err(|e| format!("复制模型失败: {e}"))?;
    Ok(dest)
}

/// Reads `nvidia-smi` for the total/used VRAM. Called on demand only: spawning a
/// process every second would defeat the memory and CPU budget.
pub fn gpu_memory() -> Option<(u64, u64, String)> {
    let out = Command::new("nvidia-smi")
        .args(["--query-gpu=name,memory.total,memory.used", "--format=csv,noheader,nounits"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let line = text.lines().next()?;
    let parts: Vec<&str> = line.split(',').map(str::trim).collect();
    if parts.len() < 3 {
        return None;
    }
    let total = parts[1].parse::<u64>().ok()?;
    let used = parts[2].parse::<u64>().ok()?;
    Some((used, total, parts[0].to_string()))
}

/// Terminates `whisper-server` processes that are already listening on `port`.
///
/// Returns how many were reaped. Only processes whose image name matches the
/// ASR server are touched, so a different program on that port is never killed.
fn kill_strays_on_port(port: u16) -> usize {
    let mut reaped = 0;
    // `netstat` is always present and needs no extra feature flags; the output
    // shape (`TCP 127.0.0.1:8181 ... 1234`) is stable across Windows versions.
    let out = Command::new("netstat")
        .args(["-ano", "-p", "TCP"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output();
    let Ok(out) = out else {
        return 0;
    };
    let text = String::from_utf8_lossy(&out.stdout);
    let needle = format!(":{port}");
    let mut pids: Vec<u32> = Vec::new();
    for line in text.lines() {
        if !line.contains("LISTENING") || !line.contains(&needle) {
            continue;
        }
        let fields: Vec<&str> = line.split_whitespace().collect();
        let Some(last) = fields.last() else {
            continue;
        };
        if let Ok(pid) = last.parse::<u32>() {
            if pid != std::process::id() && !pids.contains(&pid) {
                pids.push(pid);
            }
        }
    }

    for pid in pids {
        // Verify the image name before killing: the port could belong to
        // something else entirely.
        let query = format!("(Get-Process -Id {pid} -ErrorAction SilentlyContinue).ProcessName");
        let name = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &query])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_ascii_lowercase())
            .unwrap_or_default();
        if name != "whisper-server" {
            continue;
        }
        let kill = format!("Stop-Process -Id {pid} -Force -ErrorAction SilentlyContinue");
        let _ = Command::new("powershell")
            .args(["-NoProfile", "-NonInteractive", "-Command", &kill])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .status();
        reaped += 1;
    }
    if reaped > 0 {
        std::thread::sleep(Duration::from_millis(400));
    }
    reaped
}

#[cfg(windows)]
use std::os::windows::process::CommandExt;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[cfg(not(windows))]
const CREATE_NO_WINDOW: u32 = 0;

/// Formats a VRAM reading for the model tab.
pub fn format_vram(reading: Option<(u64, u64, String)>) -> String {
    match reading {
        Some((used, total, name)) => format!("{name}: {used} / {total} MiB"),
        None => "显存: 不可用".into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn model(name: &str, size: u64) -> ModelInfo {
        ModelInfo {
            name: name.into(),
            path: PathBuf::from(format!(r"E:\models\{name}")),
            size_bytes: size,
            note: String::new(),
        }
    }

    #[test]
    fn asr_filter_excludes_chat_models_and_non_models() {
        assert!(is_asr_model("ggml-large-v3-turbo-q5_0.bin"));
        assert!(is_asr_model("model.gguf"));
        assert!(is_asr_model("sensevoice.onnx"));
        assert!(!is_asr_model("qwen2.5-3b-instruct-q4_k_m.gguf"));
        assert!(!is_asr_model("notes.txt"));
        assert!(!is_asr_model("readme.md"));
    }

    #[test]
    fn default_model_prefers_turbo_over_size() {
        let models = vec![model("ggml-large-v3.bin", 3_000), model("ggml-large-v3-turbo-q5_0.bin", 500)];
        assert_eq!(pick_default(&models).as_deref(), Some("ggml-large-v3-turbo-q5_0.bin"));
    }

    #[test]
    fn default_model_falls_back_to_the_largest() {
        let models = vec![model("a.bin", 100), model("b.bin", 900)];
        assert_eq!(pick_default(&models).as_deref(), Some("b.bin"));
        assert_eq!(pick_default(&[]), None);
    }

    #[test]
    fn args_match_the_accepted_poc_flag_set() {
        let s = AsrSettings { language: "zh".into(), no_fallback: true, ..AsrSettings::default() };
        let args = EngineManager::args(&s, Path::new(r"E:\m\x.bin"), 8181);
        let joined = args.join(" ");
        assert!(joined.contains("-l zh"));
        assert!(joined.contains("-nf"));
        assert!(joined.contains("--port 8181"));
        assert!(joined.contains("--host 127.0.0.1"));
        assert!(joined.contains("-bo 2"));
        // Greedy decode: no beam flag.
        assert!(!joined.contains("-bs"));
    }

    #[test]
    fn positive_beam_size_adds_the_flag() {
        let s = AsrSettings { beam_size: 5, ..AsrSettings::default() };
        let joined = EngineManager::args(&s, Path::new("m.bin"), 1).join(" ");
        assert!(joined.contains("-bs 5"));
    }

    #[test]
    fn disabling_no_fallback_drops_the_flag() {
        let s = AsrSettings { no_fallback: false, ..AsrSettings::default() };
        let joined = EngineManager::args(&s, Path::new("m.bin"), 1).join(" ");
        assert!(!joined.contains("-nf"));
    }

    #[test]
    fn status_starts_stopped_with_no_pid() {
        let m = EngineManager::new(8181);
        let st = m.status();
        assert!(!st.running);
        assert_eq!(st.port, 8181);
        assert!(st.pid.is_none());
    }

    #[test]
    fn stopping_an_idle_engine_is_not_an_error() {
        let m = EngineManager::new(8181);
        assert!(m.stop().is_ok());
    }

    #[test]
    fn starting_with_a_missing_binary_reports_it() {
        let m = EngineManager::new(8181);
        let err = m
            .start(Path::new(r"E:\nope\whisper-server.exe"), &model("x.bin", 1), &AsrSettings::default())
            .unwrap_err();
        assert!(err.contains("whisper-server"));
    }

    #[test]
    fn import_rejects_unknown_extensions() {
        let dir = std::env::temp_dir().join("agentdeck-ime-import-test");
        let _ = std::fs::create_dir_all(&dir);
        let src = dir.join("notes.txt");
        std::fs::write(&src, b"x").unwrap();
        assert!(import_model(&src, &dir.join("models")).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn import_copies_the_file_into_the_model_dir() {
        let dir = std::env::temp_dir().join("agentdeck-ime-import-ok");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("src")).unwrap();
        let src = dir.join("src").join("ggml-test.bin");
        std::fs::write(&src, vec![0u8; 64]).unwrap();
        let dest = import_model(&src, &dir.join("models")).unwrap();
        assert!(dest.exists());
        assert_eq!(std::fs::metadata(&dest).unwrap().len(), 64);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn scan_models_lists_only_asr_files() {
        let dir = std::env::temp_dir().join("agentdeck-ime-scan-test");
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ggml-a.bin"), vec![0u8; 10]).unwrap();
        std::fs::write(dir.join("chat-instruct.gguf"), vec![0u8; 10]).unwrap();
        std::fs::write(dir.join("readme.md"), b"hi").unwrap();
        let found = scan_models(&dir).unwrap();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].name, "ggml-a.bin");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn vram_formatting_handles_the_missing_case() {
        assert_eq!(format_vram(None), "显存: 不可用");
        assert!(format_vram(Some((100, 8192, "RTX".into()))).contains("100 / 8192"));
    }

}
