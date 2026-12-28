//! AgentDeck v1 desktop voice input method.
//!
//! One small native window, one tray icon, one clipboard-backed delivery path.
//! The ASR model runs in a separate `whisper-server` process, so this binary's
//! resident footprint stays in the low megabytes.

// GUI subsystem: never spawn a black console window when launched from the
// desktop shortcut or Explorer.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use agentdeck_ime::{config, engine, net, state, ui, win};

use windows::Win32::Foundation::{CloseHandle, GetLastError, ERROR_ALREADY_EXISTS, HANDLE};
use windows::Win32::System::Threading::CreateMutexW;
use windows::Win32::UI::WindowsAndMessaging::{
    FindWindowW, MessageBoxW, SetForegroundWindow, ShowWindow, SW_RESTORE,
};

use crate::state::AppState;

/// Shows a modal error. Used only for conditions that stop the app working at
/// all (a second instance, an unregisterable window class).
fn fatal(title: &str, body: &str) {
    let t = win::wide(title);
    let b = win::wide(body);
    unsafe {
        MessageBoxW(
            None,
            win::pcwstr(&b),
            win::pcwstr(&t),
            windows::Win32::UI::WindowsAndMessaging::MB_ICONERROR
                | windows::Win32::UI::WindowsAndMessaging::MB_OK,
        );
    }
}

/// Owns the single-instance mutex for as long as the app is alive and closes
/// the kernel handle on every return path (including "already running").
struct SingleInstanceGuard(HANDLE);

impl Drop for SingleInstanceGuard {
    fn drop(&mut self) {
        unsafe {
            let _ = CloseHandle(self.0);
        }
    }
}

/// A single named mutex keeps a second instance from fighting over the port and
/// the tray icon.
fn acquire_single_instance() -> Option<SingleInstanceGuard> {
    let name = win::wide("Local\\AgentDeckIME.SingleInstance");
    unsafe {
        let handle = CreateMutexW(None, true, win::pcwstr(&name)).ok()?;
        if GetLastError() == ERROR_ALREADY_EXISTS {
            // This process does not own the mutex; close the handle it opened
            // so a rejected second launch does not leak it.
            let _ = CloseHandle(handle);
            return None;
        }
        Some(SingleInstanceGuard(handle))
    }
}

/// Brings the already-running instance's main window to the foreground instead
/// of showing a blocking error dialog when the user launches the exe again.
fn focus_existing_window() -> bool {
    let class = win::wide(ui::main_window::CLASS_NAME);
    unsafe {
        let Ok(hwnd) = FindWindowW(win::pcwstr(&class), windows::core::PCWSTR::null()) else {
            return false;
        };
        if hwnd.is_invalid() {
            return false;
        }
        let _ = ShowWindow(hwnd, SW_RESTORE);
        let _ = SetForegroundWindow(hwnd);
        true
    }
}

fn main() {
    ui::main_window::set_dpi_aware();
    ui::main_window::init_common_controls();
    win::log::init(&config::Config::base_dir());

    let Some(_guard) = acquire_single_instance() else {
        if !focus_existing_window() {
            fatal(
                "AgentDeck 语音输入法",
                "已经有一个实例在运行（看系统托盘）。",
            );
        }
        return;
    };
    win::log::info("AgentDeck IME starting");

    let config_path = config::Config::config_path();
    let (cfg, cfg_err) = config::Config::load(&config_path);
    // Write the file on first run so every knob is discoverable and editable
    // without having to change something in the GUI first.
    if !config_path.exists() {
        let _ = cfg.save(&config_path);
    }
    let engine = ui::main_window::make_engine(cfg.whisper_port);
    let state = AppState::new(cfg.clone(), engine.clone(), cfg_err);

    if !ui::main_window::register_class() {
        fatal("AgentDeck 语音输入法", "注册窗口类失败。");
        return;
    }

    // Start the engine before the window so the status light is truthful on the
    // first paint.
    if cfg.autostart_engine {
        let st = state.clone();
        let engine = engine.clone();
        std::thread::spawn(move || {
            let cfg = st.config();
            let dir = std::path::PathBuf::from(&cfg.model_dir);
            let models = match engine::scan_models(&dir) {
                Ok(models) => models,
                Err(e) => {
                    engine.note_error(e);
                    st.notify(state::Notify::Status);
                    return;
                }
            };
            // Respect an explicitly configured `asr.model`; only an empty
            // setting falls back to the backend-matched default pick.
            let model = match engine::select_model_for_backend(
                &models,
                &cfg.asr.model,
                cfg.asr_backend,
            ) {
                Ok(Some(model)) => model,
                Ok(None) => {
                    engine.note_error(format!("模型目录里没有可用的 ASR 模型: {}", dir.display()));
                    st.notify(state::Notify::Status);
                    return;
                }
                Err(e) => {
                    engine.note_error(e);
                    st.notify(state::Notify::Status);
                    return;
                }
            };
            let backend = config::AsrBackend::for_model_name(&model.name);
            let exe = cfg.server_exe_for(backend);
            if let Err(e) = engine.start_with_backend(backend, &exe, &model, &cfg.asr) {
                engine.note_error(e);
            } else {
                let _ = engine.wait_ready(std::time::Duration::from_secs(120));
            }
            st.notify(state::Notify::Status);
        });
    }

    let start_minimized = win::autostart::has_minimized_arg(std::env::args());
    if ui::main_window::create(state.clone(), start_minimized).is_none() {
        fatal("AgentDeck 语音输入法", "创建主窗口失败。");
        return;
    }

    // LAN ingest runs on its own thread for the whole process lifetime.
    let server = net::AudioServer::start(state.clone(), cfg.listen_port);

    // A tray tool is idle most of the time; keep the reported footprint honest.
    win::mem::trim_periodically(std::time::Duration::from_secs(30));

    ui::main_window::run_message_loop();

    server.stop();
    let _ = state.engine.stop();
}
