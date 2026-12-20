//! AgentDeck v1 desktop voice input method.
//!
//! One small native window, one tray icon, one clipboard-backed delivery path.
//! The ASR model runs in a separate `whisper-server` process, so this binary's
//! resident footprint stays in the low megabytes.

use agentdeck_ime::{config, engine, net, state, ui, win};

use windows::Win32::UI::WindowsAndMessaging::MessageBoxW;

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

/// A single named mutex keeps a second instance from fighting over the port and
/// the tray icon.
fn acquire_single_instance() -> Option<windows::Win32::Foundation::HANDLE> {
    use windows::Win32::System::Threading::CreateMutexW;
    let name = win::wide("Local\\AgentDeckIME.SingleInstance");
    unsafe {
        let handle = CreateMutexW(None, true, win::pcwstr(&name)).ok()?;
        if windows::Win32::Foundation::GetLastError()
            == windows::Win32::Foundation::ERROR_ALREADY_EXISTS
        {
            return None;
        }
        Some(handle)
    }
}

fn main() {
    ui::main_window::set_dpi_aware();
    ui::main_window::init_common_controls();

    let Some(_guard) = acquire_single_instance() else {
        fatal("AgentDeck 语音输入法", "已经有一个实例在运行（看系统托盘）。");
        return;
    };

    let (cfg, cfg_err) = config::Config::load(&config::Config::config_path());
    // Write the file on first run so every knob is discoverable and editable
    // without having to change something in the GUI first.
    if !config::Config::config_path().exists() {
        let _ = cfg.save(&config::Config::config_path());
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
        std::thread::spawn(move || {
            let cfg = st.config();
            let dir = std::path::PathBuf::from(&cfg.model_dir);
            let Ok(models) = engine::scan_models(&dir) else {
                return;
            };
            let Some(name) = engine::pick_default(&models) else {
                return;
            };
            let Some(model) = models.into_iter().find(|m| m.name == name) else {
                return;
            };
            let exe = std::path::PathBuf::from(&cfg.whisper_exe);
            if engine.start(&exe, &model, &cfg.asr).is_ok() {
                let _ = engine.wait_ready(std::time::Duration::from_secs(120));
            }
            st.notify(state::Notify::Status);
        });
    }

    if ui::main_window::create(state.clone()).is_none() {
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
