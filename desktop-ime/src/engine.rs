//! `whisper-server` process lifecycle: model discovery, start/stop/restart,
//! import, VRAM reporting.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::config::{AsrBackend, AsrSettings};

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

/// ASR model files worth offering. Instruct GGUFs are chat models, and
/// `mmproj*.gguf` files are projector sidecars paired automatically.
pub fn is_asr_model(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.contains("instruct") || lower.contains("mmproj") {
        return false;
    }
    lower.ends_with(".bin") || lower.ends_with(".gguf") || lower.ends_with(".onnx")
}

/// Finds the best matching multimodal projector sidecar (`mmproj*.gguf`) next
/// to a GGUF audio model such as `Qwen3-ASR-0.6B-Q8_0.gguf`.
pub fn find_mmproj(model_path: &Path) -> Option<PathBuf> {
    let dir = model_path.parent()?;
    let stem = model_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    let entries = std::fs::read_dir(dir).ok()?;
    let mut best: Option<(i32, PathBuf)> = None;
    for entry in entries.flatten() {
        let p = entry.path();
        if !p.is_file() {
            continue;
        }
        let Some(name) = p.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        let lower = name.to_ascii_lowercase();
        if !lower.ends_with(".gguf") || !lower.contains("mmproj") {
            continue;
        }
        let mut score = 0i32;
        let base_stem = stem
            .trim_end_matches("-q8_0")
            .trim_end_matches(".q8_0")
            .trim_end_matches("-q4_k_m")
            .trim_end_matches(".q4_k_m")
            .trim_end_matches("-bf16")
            .trim_end_matches("-f16");
        if !base_stem.is_empty() && lower.contains(base_stem) {
            score += 100;
        }
        for q in ["q8_0", "bf16", "f16", "q4_k_m"] {
            if stem.contains(q) && lower.contains(q) {
                score += 10;
            }
        }
        if best.as_ref().is_none() || best.as_ref().is_some_and(|(s, _)| score > *s) {
            best = Some((score, p));
        }
    }
    best.map(|(_, p)| p)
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
        out.push(ModelInfo {
            name: name.to_string(),
            path,
            size_bytes: size,
            note: String::new(),
        });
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

/// Resolves which model autostart should load. An explicitly configured
/// `asr.model` always wins (matched against the model file name); it is an
/// error when that file is gone, so a stale setting cannot silently load a
/// different model. An empty setting falls back to [`pick_default`].
pub fn select_model(models: &[ModelInfo], configured: &str) -> Result<Option<ModelInfo>, String> {
    let wanted = configured.trim();
    if wanted.is_empty() {
        let Some(name) = pick_default(models) else {
            return Ok(None);
        };
        return Ok(models.iter().find(|m| m.name == name).cloned());
    }
    models
        .iter()
        .find(|m| m.name == wanted)
        .cloned()
        .map(Some)
        .ok_or_else(|| format!("配置的 ASR 模型不存在: {wanted}"))
}

/// Like [`select_model`], filtering default auto-pick to files matching the
/// requested backend (`.gguf` for `llama-server`, `.bin` for `whisper-server`).
pub fn select_model_for_backend(
    models: &[ModelInfo],
    configured: &str,
    backend: AsrBackend,
) -> Result<Option<ModelInfo>, String> {
    let wanted = configured.trim();
    if !wanted.is_empty() {
        return select_model(models, wanted);
    }
    let filtered: Vec<ModelInfo> = models
        .iter()
        .filter(|m| {
            let lower = m.name.to_ascii_lowercase();
            match backend {
                AsrBackend::Llama => lower.ends_with(".gguf"),
                AsrBackend::Whisper => lower.ends_with(".bin"),
            }
        })
        .cloned()
        .collect();
    let pool = if filtered.is_empty() { models } else { &filtered };
    let Some(name) = pick_default(pool) else {
        return Ok(None);
    };
    Ok(pool.iter().find(|m| m.name == name).cloned())
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct EngineStatus {
    pub running: bool,
    pub backend: AsrBackend,
    pub model: String,
    pub port: u16,
    pub started_label: String,
    pub last_error: String,
    pub pid: Option<u32>,
}

pub struct EngineManager {
    /// Serializes whole start/stop/restart operations. The state lock is never
    /// held across spawning, killing or waiting, so status polling stays cheap
    /// while two callers can no longer both see "stopped" and spawn two
    /// servers (the old TOCTOU).
    lifecycle: Mutex<()>,
    state: Mutex<EngineState>,
    #[cfg(test)]
    test_spawner: Option<Box<TestSpawner>>,
}

#[cfg(test)]
type TestSpawner = dyn Fn(&Path, &[String]) -> std::io::Result<Child> + Send + Sync;

struct EngineState {
    child: Option<Child>,
    backend: AsrBackend,
    model: String,
    port: u16,
    started: Option<Instant>,
    last_error: String,
    log_tail: Vec<String>,
}

impl EngineManager {
    pub fn new(port: u16) -> Arc<Self> {
        Arc::new(EngineManager {
            lifecycle: Mutex::new(()),
            state: Mutex::new(EngineState {
                child: None,
                backend: AsrBackend::Whisper,
                model: String::new(),
                port,
                started: None,
                last_error: String::new(),
                log_tail: Vec::new(),
            }),
            #[cfg(test)]
            test_spawner: None,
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
                st.last_error = format!("{} 已退出 (code {code:?})", st.backend.label());
            }
        }
        EngineStatus {
            running: st.child.is_some(),
            backend: st.backend,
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

    /// Records a failure for the status light when nothing is running. Used
    /// for autostart problems (missing model directory, configured model gone)
    /// that never reach `start`.
    pub fn note_error(&self, msg: impl Into<String>) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if st.child.is_none() {
            st.last_error = msg.into();
        }
    }

    /// Snapshot of the lifecycle log (arguments, stop events, job warnings).
    pub fn log_tail(&self) -> Vec<String> {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .log_tail
            .clone()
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

    /// Builds the argument vector for `llama-server` multimodal ASR.
    pub fn llama_args(
        settings: &AsrSettings,
        model_path: &Path,
        mmproj_path: &Path,
        port: u16,
    ) -> Vec<String> {
        vec![
            "-m".into(),
            model_path.display().to_string(),
            "--mmproj".into(),
            mmproj_path.display().to_string(),
            "--host".into(),
            "127.0.0.1".into(),
            "--port".into(),
            port.to_string(),
            "-ngl".into(),
            "99".into(),
            "-c".into(),
            "4096".into(),
            "-t".into(),
            settings.threads.to_string(),
        ]
    }

    /// Records an error and returns it, so the caller can both surface it in
    /// the status light and return `Err` in one step.
    fn fail(&self, msg: String) -> String {
        self.note_error(msg.clone());
        msg
    }

    pub fn start(
        &self,
        exe: &Path,
        model: &ModelInfo,
        settings: &AsrSettings,
    ) -> Result<(), String> {
        self.start_with_backend(AsrBackend::Whisper, exe, model, settings)
    }

    pub fn start_with_backend(
        &self,
        backend: AsrBackend,
        exe: &Path,
        model: &ModelInfo,
        settings: &AsrSettings,
    ) -> Result<(), String> {
        let _op = self.lifecycle.lock().unwrap_or_else(|e| e.into_inner());
        self.start_locked(backend, exe, model, settings)
    }

    /// Caller holds `lifecycle`.
    fn start_locked(
        &self,
        backend: AsrBackend,
        exe: &Path,
        model: &ModelInfo,
        settings: &AsrSettings,
    ) -> Result<(), String> {
        let label = backend.label();
        // Short state-lock section: reap a dead child or bail out when one is
        // already alive. No process or filesystem work happens under it.
        let check_error = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let mut error = None;
            if let Some(child) = st.child.as_mut() {
                match child.try_wait() {
                    Ok(Some(code)) => {
                        st.child = None;
                        st.started = None;
                        st.last_error = format!("{} 已退出 (code {code:?})", st.backend.label());
                    }
                    Ok(None) => return Ok(()),
                    Err(e) => error = Some(format!("检查 {} 状态失败: {e}", st.backend.label())),
                }
            }
            error
        };
        if let Some(msg) = check_error {
            // Recorded after the state lock above has been released: `fail`
            // takes that same lock.
            return Err(self.fail(msg));
        }
        if !exe.is_file() {
            return Err(self.fail(format!("找不到 {label}: {}", exe.display())));
        }
        if !model.path.is_file() {
            return Err(self.fail(format!("找不到模型文件: {}", model.path.display())));
        }

        let port = self.state.lock().unwrap_or_else(|e| e.into_inner()).port;
        // A leftover server holding the port would make the new one exit or,
        // worse, double the VRAM use. Instead of hunting processes by command
        // line (which could hit an unrelated program), report exactly who
        // owns the port and let the user decide.
        if let Some(owner) = describe_port_owner(port) {
            return Err(self.fail(format!(
                "无法启动 {label}: 端口 {port} 已被 {owner} 占用，请关闭该程序或修改 whisper_port 配置"
            )));
        }

        let args = match backend {
            AsrBackend::Whisper => Self::args(settings, &model.path, port),
            AsrBackend::Llama => {
                let Some(mmproj) = find_mmproj(&model.path) else {
                    return Err(self.fail(format!(
                        "在 {} 同目录找不到匹配的 mmproj*.gguf 音频投影文件",
                        model.name
                    )));
                };
                Self::llama_args(settings, &model.path, &mmproj, port)
            }
        };
        let mut cmd = Command::new(exe);
        cmd.args(&args)
            .current_dir(exe.parent().unwrap_or_else(|| Path::new(".")))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW);

        #[cfg(test)]
        let spawned = match &self.test_spawner {
            Some(spawner) => spawner(exe, &args),
            None => cmd.spawn(),
        };
        #[cfg(not(test))]
        let spawned = cmd.spawn();
        let child = spawned.map_err(|e| self.fail(format!("启动 {label} 失败: {e}")))?;
        let pid = child.id();
        // Bind the child to this process so a hard kill cannot leave it running
        // and holding VRAM while the next launch starts a second copy.
        let adopted = crate::win::job::adopt(pid);

        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.child = Some(child);
        st.backend = backend;
        st.model = model.name.clone();
        st.started = Some(Instant::now());
        st.last_error.clear();
        st.log_tail.clear();
        st.log_tail
            .push(format!("started {label} pid={pid} port={port}"));
        if !adopted {
            st.log_tail
                .push("warning: job object adoption failed".into());
        }
        st.log_tail.push(format!("args: {}", args.join(" ")));
        Ok(())
    }

    pub fn stop(&self) -> Result<(), String> {
        let _op = self.lifecycle.lock().unwrap_or_else(|e| e.into_inner());
        self.stop_locked()
    }

    /// Caller holds `lifecycle`. The state lock is released before kill/wait:
    /// waiting for a process to die must never stall `status()`.
    fn stop_locked(&self) -> Result<(), String> {
        let child = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let child = st.child.take();
            if child.is_some() {
                st.started = None;
            }
            child
        };
        let Some(mut child) = child else {
            return Ok(());
        };
        let kill = child.kill();
        let waited = child.wait();
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.log_tail.push("stopped".into());
        if let Err(e) = kill {
            // Killing an already-exited child fails; only the wait result
            // decides whether stop succeeded.
            st.log_tail.push(format!("kill: {e}"));
        }
        match waited {
            Ok(status) => {
                if !status.success() {
                    st.log_tail.push(format!("exit: {status}"));
                }
                Ok(())
            }
            Err(e) => {
                let msg = format!("等待 whisper-server 退出失败: {e}");
                st.last_error = msg.clone();
                Err(msg)
            }
        }
    }

    pub fn restart(
        &self,
        exe: &Path,
        model: &ModelInfo,
        settings: &AsrSettings,
    ) -> Result<(), String> {
        self.restart_with_backend(AsrBackend::Whisper, exe, model, settings)
    }

    pub fn restart_with_backend(
        &self,
        backend: AsrBackend,
        exe: &Path,
        model: &ModelInfo,
        settings: &AsrSettings,
    ) -> Result<(), String> {
        // One critical section for stop + start, so another caller cannot
        // sneak a start in between them.
        let _op = self.lifecycle.lock().unwrap_or_else(|e| e.into_inner());
        self.stop_locked()?;
        // Give the OS a moment to release the listening socket before the new
        // process binds it. No state lock is held here.
        std::thread::sleep(Duration::from_millis(250));
        self.start_locked(backend, exe, model, settings)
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
        // `&mut self` guarantees exclusive access, so there is no reason to
        // hold the state lock while waiting for the child to exit.
        if let Some(mut child) = self
            .state
            .get_mut()
            .unwrap_or_else(|e| e.into_inner())
            .child
            .take()
        {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// Copies or registers a model into the managed directory. Same-volume moves
/// are instant; cross-volume copies show progress only in the log.
pub fn import_model(src: &Path, model_dir: &Path) -> Result<PathBuf, String> {
    let src = src
        .canonicalize()
        .map_err(|e| format!("源文件不存在或无法访问: {}: {e}", src.display()))?;
    let name = src
        .file_name()
        .and_then(|n| n.to_str())
        .ok_or_else(|| "源文件没有文件名".to_string())?
        .to_string();
    if !is_asr_model(&name) {
        return Err(format!("不支持的模型扩展名: {name}"));
    }
    if !src.is_file() {
        return Err(format!("源文件不存在: {}", src.display()));
    }
    std::fs::create_dir_all(model_dir).map_err(|e| format!("创建模型目录失败: {e}"))?;
    let canon_dir = model_dir
        .canonicalize()
        .map_err(|e| format!("无法解析模型目录 {}: {e}", model_dir.display()))?;
    let dest = canon_dir.join(&name);
    let displayed = model_dir.join(&name);
    if dest == src {
        return Ok(displayed);
    }
    // Copy into a sibling temp file first, fsync it, then rename over the
    // destination. A crash or a failed copy can no longer leave a truncated
    // `.bin`/`.gguf` that the model list would happily offer.
    let tmp = crate::config::unique_temp_path(&dest, "import");
    let copied = (|| -> std::io::Result<()> {
        std::fs::copy(&src, &tmp)?;
        std::fs::OpenOptions::new()
            .write(true)
            .open(&tmp)?
            .sync_all()?;
        crate::config::replace_file(&tmp, &dest)
    })();
    if let Err(e) = copied {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("复制模型失败: {e}"));
    }
    Ok(displayed)
}

/// Reads `nvidia-smi` for the total/used VRAM. Called on demand only: spawning a
/// process every second would defeat the memory and CPU budget.
pub fn gpu_memory() -> Option<(u64, u64, String)> {
    let out = Command::new("nvidia-smi")
        .args([
            "--query-gpu=name,memory.total,memory.used",
            "--format=csv,noheader,nounits",
        ])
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

/// Exact local-port match over `netstat -ano` rows: `:8181` must match
/// `127.0.0.1:8181` / `[::]:8181` but not `127.0.0.1:81810` or `:18181`.
fn listening_pids(netstat_output: &str, port: u16) -> Vec<u32> {
    let mut pids = Vec::new();
    for line in netstat_output.lines() {
        let fields: Vec<&str> = line.split_whitespace().collect();
        // Proto, Local Address, Foreign Address, State, PID
        if fields.len() < 5 || !fields[0].eq_ignore_ascii_case("TCP") {
            continue;
        }
        if !fields[3].eq_ignore_ascii_case("LISTENING") {
            continue;
        }
        let Some((_, port_text)) = fields[1].rsplit_once(':') else {
            continue;
        };
        let Ok(local_port) = port_text.parse::<u16>() else {
            continue;
        };
        if local_port != port {
            continue;
        }
        if let Ok(pid) = fields[4].parse::<u32>() {
            if !pids.contains(&pid) {
                pids.push(pid);
            }
        }
    }
    pids
}

fn process_name(pid: u32) -> Option<String> {
    let out = Command::new("tasklist")
        .args(["/FI", &format!("PID eq {pid}"), "/FO", "CSV", "/NH"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let line = text.lines().find(|l| !l.trim().is_empty())?.trim();
    // CSV rows are `"image.exe","1234",...`; localized "no tasks" notices are
    // not quoted and must not be mistaken for an image name.
    if !line.starts_with('"') {
        return None;
    }
    let name = line.split(',').next()?.trim().trim_matches('"');
    (!name.is_empty()).then(|| name.to_string())
}

/// Describes who currently listens on `port`, or `None` when it looks free.
fn describe_port_owner(port: u16) -> Option<String> {
    let out = Command::new("netstat")
        .args(["-ano", "-p", "TCP"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .ok();
    if let Some(out) = out {
        let text = String::from_utf8_lossy(&out.stdout);
        if let Some(pid) = listening_pids(&text, port).into_iter().next() {
            return Some(match process_name(pid) {
                Some(name) => format!("进程 {name} (PID {pid})"),
                None => format!("进程 PID {pid}"),
            });
        }
    }
    // netstat may be unavailable or its state column localized; a loopback
    // connect is the fallback proof that something already owns the port.
    let addr = std::net::SocketAddr::from(([127, 0, 0, 1], port));
    std::net::TcpStream::connect_timeout(&addr, Duration::from_millis(200))
        .ok()
        .map(|_| "其他进程".to_string())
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

    /// Test scratch space inside the workspace (git-ignored `target/`), unique
    /// per test and per process so parallel runs cannot collide.
    fn test_dir(name: &str) -> PathBuf {
        use std::sync::atomic::{AtomicU64, Ordering};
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
        assert!(!is_asr_model("mmproj-Qwen3-ASR-0.6B-Q8_0.gguf"));
        assert!(!is_asr_model("notes.txt"));
        assert!(!is_asr_model("readme.md"));
    }

    #[test]
    fn find_mmproj_prefers_matching_stem_and_quant() {
        let dir = test_dir("mmproj");
        let main = dir.join("Qwen3-ASR-0.6B-Q8_0.gguf");
        let other = dir.join("mmproj-other-f16.gguf");
        let exact = dir.join("mmproj-Qwen3-ASR-0.6B-Q8_0.gguf");
        std::fs::write(&main, b"").unwrap();
        std::fs::write(&other, b"").unwrap();
        std::fs::write(&exact, b"").unwrap();
        assert_eq!(find_mmproj(&main), Some(exact));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn llama_args_include_mmproj_and_gpu_offload() {
        let args = EngineManager::llama_args(
            &AsrSettings::default(),
            Path::new("Qwen3-ASR-0.6B-Q8_0.gguf"),
            Path::new("mmproj-Qwen3-ASR-0.6B-Q8_0.gguf"),
            8181,
        );
        assert!(args
            .windows(2)
            .any(|w| w == ["--mmproj", "mmproj-Qwen3-ASR-0.6B-Q8_0.gguf"]));
        assert!(args.windows(2).any(|w| w == ["-ngl", "99"]));
        assert!(args.windows(2).any(|w| w == ["--port", "8181"]));
    }

    #[test]
    fn default_model_prefers_turbo_over_size() {
        let models = vec![
            model("ggml-large-v3.bin", 3_000),
            model("ggml-large-v3-turbo-q5_0.bin", 500),
        ];
        assert_eq!(
            pick_default(&models).as_deref(),
            Some("ggml-large-v3-turbo-q5_0.bin")
        );
    }

    #[test]
    fn default_model_falls_back_to_the_largest() {
        let models = vec![model("a.bin", 100), model("b.bin", 900)];
        assert_eq!(pick_default(&models).as_deref(), Some("b.bin"));
        assert_eq!(pick_default(&[]), None);
    }

    #[test]
    fn configured_model_wins_over_the_default_and_is_never_silently_swapped() {
        let models = vec![model("ggml-turbo.bin", 500), model("ggml-other.bin", 900)];
        assert_eq!(
            select_model(&models, "").unwrap().unwrap().name,
            "ggml-turbo.bin"
        );
        assert_eq!(
            select_model(&models, "  ").unwrap().unwrap().name,
            "ggml-turbo.bin"
        );
        assert_eq!(
            select_model(&models, " ggml-other.bin ")
                .unwrap()
                .unwrap()
                .name,
            "ggml-other.bin"
        );
        let err = select_model(&models, "missing.bin").unwrap_err();
        assert!(err.contains("missing.bin"), "unexpected error: {err}");
        assert!(select_model(&[], "").unwrap().is_none());
    }

    #[test]
    fn listening_pids_matches_the_exact_port_only() {
        let netstat = "\
  TCP    127.0.0.1:8181         0.0.0.0:0              LISTENING       4242\r\n\
  TCP    127.0.0.1:81810        0.0.0.0:0              LISTENING       9999\r\n\
  TCP    127.0.0.1:18181        0.0.0.0:0              LISTENING       8888\r\n\
  TCP    192.168.1.2:8181       10.0.0.2:50000         ESTABLISHED     7777\r\n\
  TCP    [::]:8181              [::]:0                 LISTENING       4242\r\n\
  UDP    127.0.0.1:8181         *:*                                    5555\r\n";
        assert_eq!(listening_pids(netstat, 8181), vec![4242]);
        assert!(listening_pids(netstat, 8182).is_empty());
    }

    #[test]
    fn args_match_the_accepted_poc_flag_set() {
        let s = AsrSettings {
            language: "zh".into(),
            no_fallback: true,
            ..AsrSettings::default()
        };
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
        let s = AsrSettings {
            beam_size: 5,
            ..AsrSettings::default()
        };
        let joined = EngineManager::args(&s, Path::new("m.bin"), 1).join(" ");
        assert!(joined.contains("-bs 5"));
    }

    #[test]
    fn disabling_no_fallback_drops_the_flag() {
        let s = AsrSettings {
            no_fallback: false,
            ..AsrSettings::default()
        };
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
            .start(
                Path::new(r"E:\nope\whisper-server.exe"),
                &model("x.bin", 1),
                &AsrSettings::default(),
            )
            .unwrap_err();
        assert!(err.contains("whisper-server"));
    }

    #[test]
    fn import_rejects_unknown_extensions() {
        let dir = test_dir("import-reject");
        let src = dir.join("notes.txt");
        std::fs::write(&src, b"x").unwrap();
        assert!(import_model(&src, &dir.join("models")).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn import_copies_the_file_into_the_model_dir() {
        let dir = test_dir("import-ok");
        std::fs::create_dir_all(dir.join("src")).unwrap();
        let src = dir.join("src").join("ggml-test.bin");
        std::fs::write(&src, vec![0u8; 64]).unwrap();
        let model_dir = dir.join("models");
        let dest = import_model(&src, &model_dir).unwrap();
        assert!(dest.exists());
        assert_eq!(std::fs::metadata(&dest).unwrap().len(), 64);
        // No half-written temp file may survive a successful import.
        let leftovers: Vec<_> = std::fs::read_dir(&model_dir)
            .unwrap()
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
            .collect();
        assert!(
            leftovers.is_empty(),
            "temp files left behind: {leftovers:?}"
        );
        // Importing a file that already lives in the model dir is a no-op.
        let again = import_model(&dest, &model_dir).unwrap();
        assert_eq!(std::fs::metadata(&again).unwrap().len(), 64);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn scan_models_lists_only_asr_files() {
        let dir = test_dir("scan");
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

    #[test]
    fn start_reports_an_occupied_port_instead_of_killing_its_owner() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let dir = test_dir("port-conflict");
        let exe = dir.join("fake-server.exe");
        std::fs::write(&exe, b"x").unwrap();
        let model_path = dir.join("ggml-test.bin");
        std::fs::write(&model_path, b"x").unwrap();
        let model = ModelInfo {
            name: "ggml-test.bin".into(),
            path: model_path,
            size_bytes: 1,
            note: String::new(),
        };
        let manager = EngineManager::new(port);
        let err = manager
            .start(&exe, &model, &AsrSettings::default())
            .unwrap_err();
        assert!(err.contains("占用"), "unexpected error: {err}");
        assert!(err.contains(&port.to_string()), "unexpected error: {err}");
        assert!(!manager.status().running);
        assert!(manager.status().last_error.contains("占用"));
        drop(listener);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(windows)]
    #[test]
    fn concurrent_starts_spawn_once_and_stop_reaps_the_child() {
        use std::os::windows::process::CommandExt as _;
        use std::sync::atomic::{AtomicUsize, Ordering};
        use std::sync::{Arc as StdArc, Barrier};

        let port = {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap().port()
        };
        let dir = test_dir("start-once");
        let exe = dir.join("fake-server.exe");
        std::fs::write(&exe, b"x").unwrap();
        let model_path = dir.join("ggml-test.bin");
        std::fs::write(&model_path, b"x").unwrap();
        let model = ModelInfo {
            name: "ggml-test.bin".into(),
            path: model_path,
            size_bytes: 1,
            note: String::new(),
        };

        let mut manager = EngineManager::new(port);
        let spawned = StdArc::new(AtomicUsize::new(0));
        let counter = spawned.clone();
        // The real exe is not a whisper server; replace only the spawn step
        // with a long-running real child (so kill/wait still run for real).
        let spawner = move |_: &Path, _: &[String]| -> std::io::Result<Child> {
            counter.fetch_add(1, Ordering::SeqCst);
            Command::new("powershell.exe")
                .args([
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    "Start-Sleep -Seconds 30",
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .creation_flags(CREATE_NO_WINDOW)
                .spawn()
        };
        Arc::get_mut(&mut manager).unwrap().test_spawner = Some(Box::new(spawner));

        let barrier = StdArc::new(Barrier::new(2));
        let handles: Vec<_> = (0..2)
            .map(|_| {
                let m = manager.clone();
                let b = barrier.clone();
                let exe = exe.clone();
                let model = model.clone();
                let settings = AsrSettings::default();
                std::thread::spawn(move || {
                    b.wait();
                    m.start(&exe, &model, &settings)
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap().unwrap();
        }
        assert_eq!(
            spawned.load(Ordering::SeqCst),
            1,
            "double start spawned two servers"
        );
        let st = manager.status();
        assert!(st.running);
        assert!(st.pid.is_some());

        manager.stop().unwrap();
        let st = manager.status();
        assert!(!st.running);
        assert!(st.pid.is_none());
        assert!(manager.log_tail().iter().any(|l| l == "stopped"));
        // Idempotent.
        assert!(manager.stop().is_ok());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
