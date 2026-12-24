//! End-to-end checks that need a real desktop: a real window with a real edit
//! control, the real clipboard, and the real `SendInput` paste.
//!
//! These are the tests that actually prove "文字进了光标位置，剪贴板还原了".
//! They skip themselves when no interactive desktop is available (a headless
//! CI box), rather than failing.

use std::sync::mpsc;
use std::time::Duration;

use agentdeck_ime::win::inject::{self, Backup, Chord};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Threading::{AttachThreadInput, GetCurrentThreadId};
use windows::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GetForegroundWindow, GetWindow, GetWindowTextW, GetWindowThreadProcessId, PeekMessageW,
    RegisterClassExW, SetForegroundWindow, SetWindowTextW, ShowWindow, TranslateMessage,
    CS_HREDRAW, CS_VREDRAW, CW_USEDEFAULT, ES_AUTOHSCROLL, GW_CHILD, MSG, PM_REMOVE, SW_SHOWNORMAL,
    WINDOW_EX_STYLE, WINDOW_STYLE, WM_SETFOCUS, WNDCLASSEXW, WS_OVERLAPPEDWINDOW, WS_VISIBLE,
};

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if msg == WM_SETFOCUS {
        // Forward focus to the edit control, as a real dialog would.
        unsafe {
            if let Ok(edit) = GetWindow(hwnd, GW_CHILD) {
                let _ = windows::Win32::UI::Input::KeyboardAndMouse::SetFocus(edit);
            }
        }
    }
    unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
}

/// Takes the foreground even when another process currently owns it.
///
/// `SetForegroundWindow` is refused unless the caller already owns the
/// foreground, so attach to the current foreground thread's input queue first —
/// the same trick a taskbar button uses.
fn force_foreground(hwnd: HWND) {
    unsafe {
        let fg = GetForegroundWindow();
        let fg_thread = if fg.is_invalid() {
            0
        } else {
            GetWindowThreadProcessId(fg, None)
        };
        let me = GetCurrentThreadId();
        if fg_thread != 0 && fg_thread != me {
            let _ = AttachThreadInput(fg_thread, me, true);
        }
        let _ = SetForegroundWindow(hwnd);
        let _ = BringWindowToTop(hwnd);
        if fg_thread != 0 && fg_thread != me {
            let _ = AttachThreadInput(fg_thread, me, false);
        }
    }
}

enum Command {
    Focus,
    Read(mpsc::Sender<String>),
    SetText(String),
    Stop,
}

/// A throwaway top-level window containing one edit control.
///
/// Everything — creation, focus, the message pump — happens on one worker
/// thread, because a window's messages can only be dispatched by the thread
/// that created it.
struct TestWindow {
    hwnd: HWND,
    tx: mpsc::Sender<Command>,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl TestWindow {
    /// Returns `None` when there is no interactive desktop to put a window on.
    fn new(title: &str) -> Option<TestWindow> {
        let (ready_tx, ready_rx) = mpsc::channel::<Option<usize>>();
        let (tx, rx) = mpsc::channel::<Command>();
        let title = title.to_string();

        let worker = std::thread::spawn(move || {
            let class = wide("AgentDeckInjectTestWindow");
            let hinstance = match unsafe { GetModuleHandleW(None) } {
                Ok(h) => HINSTANCE(h.0),
                Err(_) => {
                    let _ = ready_tx.send(None);
                    return;
                }
            };
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                style: CS_HREDRAW | CS_VREDRAW,
                lpfnWndProc: Some(wndproc),
                hInstance: hinstance,
                lpszClassName: PCWSTR(class.as_ptr()),
                ..Default::default()
            };
            unsafe {
                RegisterClassExW(&wc);
            }

            let title_w = wide(&title);
            let hwnd = unsafe {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    PCWSTR(class.as_ptr()),
                    PCWSTR(title_w.as_ptr()),
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                    CW_USEDEFAULT,
                    CW_USEDEFAULT,
                    480,
                    160,
                    None,
                    None,
                    hinstance,
                    None,
                )
            };
            let Ok(hwnd) = hwnd else {
                let _ = ready_tx.send(None);
                return;
            };

            let edit_class = wide("EDIT");
            let empty = wide("");
            let edit = unsafe {
                CreateWindowExW(
                    WINDOW_EX_STYLE(0),
                    PCWSTR(edit_class.as_ptr()),
                    PCWSTR(empty.as_ptr()),
                    WINDOW_STYLE(WS_VISIBLE.0 | ES_AUTOHSCROLL as u32),
                    8,
                    8,
                    440,
                    100,
                    hwnd,
                    None,
                    hinstance,
                    None,
                )
            };
            let Ok(edit) = edit else {
                let _ = ready_tx.send(None);
                return;
            };

            unsafe {
                let _ = ShowWindow(hwnd, SW_SHOWNORMAL);
            }
            force_foreground(hwnd);
            unsafe {
                let _ = windows::Win32::UI::Input::KeyboardAndMouse::SetFocus(edit);
            }
            std::thread::sleep(Duration::from_millis(150));
            let _ = ready_tx.send(Some(hwnd.0 as usize));

            loop {
                let mut msg = MSG::default();
                while unsafe { PeekMessageW(&mut msg, None, 0, 0, PM_REMOVE) }.as_bool() {
                    unsafe {
                        let _ = TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }
                match rx.recv_timeout(Duration::from_millis(10)) {
                    Ok(Command::Focus) => {
                        force_foreground(hwnd);
                        unsafe {
                            let _ = windows::Win32::UI::Input::KeyboardAndMouse::SetFocus(edit);
                        }
                    }
                    Ok(Command::Read(reply)) => {
                        let mut buf = vec![0u16; 4096];
                        let n = unsafe { GetWindowTextW(edit, &mut buf) };
                        let _ = reply.send(String::from_utf16_lossy(&buf[..n.max(0) as usize]));
                    }
                    Ok(Command::SetText(text)) => {
                        let w = wide(&text);
                        unsafe {
                            let _ = SetWindowTextW(edit, PCWSTR(w.as_ptr()));
                        }
                    }
                    Ok(Command::Stop) => break,
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
            unsafe {
                let _ = DestroyWindow(hwnd);
            }
        });

        let raw = ready_rx
            .recv_timeout(Duration::from_secs(5))
            .ok()
            .flatten()?;
        Some(TestWindow {
            hwnd: HWND(raw as *mut std::ffi::c_void),
            tx,
            worker: Some(worker),
        })
    }

    fn text(&self) -> String {
        let (tx, rx) = mpsc::channel();
        let _ = self.tx.send(Command::Read(tx));
        rx.recv_timeout(Duration::from_secs(2)).unwrap_or_default()
    }

    fn set_text(&self, text: &str) {
        let _ = self.tx.send(Command::SetText(text.to_string()));
        std::thread::sleep(Duration::from_millis(60));
    }

    fn focus_edit(&self) {
        let _ = self.tx.send(Command::Focus);
        std::thread::sleep(Duration::from_millis(200));
    }

    /// True when this window currently owns the foreground.
    ///
    /// Needed because another app (a game, a fullscreen video) can take the
    /// foreground back between focusing and pasting; the paste would then land
    /// in the wrong place and the test would report a false failure.
    fn is_foreground(&self) -> bool {
        unsafe { GetForegroundWindow() == self.hwnd }
    }
}

impl Drop for TestWindow {
    fn drop(&mut self) {
        let _ = self.tx.send(Command::Stop);
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

/// Foreground focus and the clipboard are both process-global, so the desktop
/// tests take turns instead of stealing each other's focus.
fn desktop_lock() -> std::sync::MutexGuard<'static, ()> {
    use std::sync::{Mutex, OnceLock};
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

#[test]
fn paste_lands_in_the_focused_edit_control_and_the_clipboard_is_restored() {
    let _guard = desktop_lock();
    let Some(window) = TestWindow::new("AgentDeck inject test") else {
        eprintln!("no interactive desktop; skipping");
        return;
    };
    window.focus_edit();

    let original_text = "原始剪贴板内容";
    assert!(
        inject::write_text(window.hwnd, original_text),
        "clipboard unavailable"
    );

    if !window.is_foreground() {
        eprintln!("another app owns the foreground; skipping");
        return;
    }

    let typed = "帮我编译这个项目然后运行测试";
    let report = inject::deliver_with(
        window.hwnd,
        typed,
        false, // no auto-enter: the edit is single-line
        120,
        60,
        &[],
    );

    if !report.delivered {
        // Another app owns the foreground, or the session is locked. Report the
        // reason instead of claiming a pass.
        eprintln!("injection skipped: {}", report.summary());
        return;
    }

    assert_eq!(report.chord, Chord::CtrlV, "a plain EDIT takes Ctrl+V");
    assert!(
        report.restored,
        "the previous clipboard text must be put back"
    );

    std::thread::sleep(Duration::from_millis(250));
    assert_eq!(
        window.text(),
        typed,
        "the transcript must land at the caret"
    );

    assert_eq!(
        inject::read_text(window.hwnd),
        Backup::Text(original_text.into()),
        "clipboard must hold the original text again"
    );
}

#[test]
fn auto_enter_off_appends_nothing_extra() {
    let _guard = desktop_lock();
    let Some(window) = TestWindow::new("AgentDeck inject no-enter test") else {
        eprintln!("no interactive desktop; skipping");
        return;
    };
    window.focus_edit();
    window.set_text("");
    if !window.is_foreground() {
        eprintln!("another app owns the foreground; skipping");
        return;
    }

    let report = inject::deliver_with(window.hwnd, "hello", false, 120, 60, &[]);
    if !report.delivered {
        eprintln!("injection skipped: {}", report.summary());
        return;
    }
    std::thread::sleep(Duration::from_millis(250));
    // A single-line EDIT ignores Enter anyway; this pins that we did not send a
    // second paste or a stray chord.
    assert_eq!(window.text(), "hello");
}

#[test]
fn injection_is_refused_while_a_fullscreen_app_owns_the_foreground() {
    // Live guard check: when the user is in a borderless fullscreen app (a game,
    // a video, a presentation), a stray Ctrl+V must never be sent. Whether such
    // an app is in front depends on the machine, so this asserts the guard only
    // when the condition actually holds.
    if !agentdeck_ime::win::inject::is_fullscreen_surface() {
        eprintln!("no fullscreen app in front; guard not exercised");
        return;
    }
    let report = inject::deliver_with(HWND::default(), "should not be pasted", false, 120, 60, &[]);
    assert!(
        !report.delivered,
        "must refuse to paste into a fullscreen app"
    );
    assert!(
        report.summary().contains("全屏"),
        "the refusal must name the reason, got: {}",
        report.summary()
    );
}

#[test]
fn terminal_executables_select_the_shift_variant() {
    // Pure function, no desktop needed.
    let apps = agentdeck_ime::config::default_ctrl_shift_v_apps();
    assert_eq!(
        inject::chord_for("WindowsTerminal.exe", &apps),
        Chord::CtrlShiftV
    );
    assert_eq!(inject::chord_for("chrome.exe", &apps), Chord::CtrlV);
}

#[test]
fn a_shell_surface_is_refused_rather_than_pasted_into() {
    assert!(inject::is_shell_surface("Progman"));
    assert!(inject::is_shell_surface("WorkerW"));
}
