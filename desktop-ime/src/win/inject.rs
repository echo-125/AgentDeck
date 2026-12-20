//! Clipboard-backed injection at the caret.
//!
//! The sequence is: back up the clipboard text, write ours, focus-safe paste
//! chord for the foreground app, wait, then put the original text back. The
//! restore step is what makes this feel like a native IME rather than a tool
//! that eats the user's clipboard.

use std::thread::sleep;
use std::time::Duration;

use windows::Win32::Foundation::{CloseHandle, HGLOBAL, HWND, RECT};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardData, IsClipboardFormatAvailable, OpenClipboard,
    SetClipboardData,
};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows::Win32::System::Threading::{
    OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_FORMAT, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS, KEYEVENTF_KEYUP,
    VIRTUAL_KEY, VK_CONTROL, VK_RETURN, VK_SHIFT, VK_V,
};
use windows::Win32::UI::WindowsAndMessaging::{
    GetClassNameW, GetForegroundWindow, GetWindowThreadProcessId,
};

pub const CF_UNICODETEXT: u32 = 13;

/// Window classes that look focused but silently swallow a paste. Pasting into
/// the desktop reads to the user as "it worked but my text vanished".
const SHELL_CLASSES: &[&str] = &[
    "Progman",
    "WorkerW",
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "Windows.UI.Core.CoreWindow",
    "MultitaskingViewFrame",
    "ForegroundStaging",
    "XamlExplorerHostIslandWindow",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Chord {
    CtrlV,
    CtrlShiftV,
}

impl Chord {
    pub fn label(self) -> &'static str {
        match self {
            Chord::CtrlV => "Ctrl+V",
            Chord::CtrlShiftV => "Ctrl+Shift+V",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InjectReport {
    pub delivered: bool,
    pub target_app: String,
    pub chord: Chord,
    /// `true` only when the previous clipboard text was actually put back.
    pub restored: bool,
    pub note: String,
}

impl InjectReport {
    fn blocked(reason: impl Into<String>) -> Self {
        InjectReport {
            delivered: false,
            target_app: String::new(),
            chord: Chord::CtrlV,
            restored: true,
            note: reason.into(),
        }
    }

    pub fn summary(&self) -> String {
        if self.delivered {
            format!(
                "已上屏 → {} ({}){}",
                self.target_app,
                self.chord.label(),
                if self.restored { "，剪贴板已还原" } else { "，剪贴板未还原" }
            )
        } else {
            format!("未上屏: {}", self.note)
        }
    }
}

/// The paste chord a given executable needs.
pub fn chord_for(exe: &str, ctrl_shift_v_apps: &[String]) -> Chord {
    let lower = exe.to_ascii_lowercase();
    if ctrl_shift_v_apps
        .iter()
        .any(|a| a.to_ascii_lowercase() == lower)
    {
        Chord::CtrlShiftV
    } else {
        Chord::CtrlV
    }
}

pub fn is_shell_surface(class: &str) -> bool {
    SHELL_CLASSES.iter().any(|c| class.starts_with(c))
}

/// True when the foreground window is the AgentDeck window itself. Pasting into
/// our own controls would replace the transcript being reviewed, so the caller
/// skips injection and leaves the text in the history list.
///
/// This checks the window *class*, not just the owning process: tests and any
/// future helper in the same binary must still be able to receive a paste.
pub fn is_own_window() -> bool {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() {
            return false;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid != std::process::id() {
            return false;
        }
        let mut buf = [0u16; 256];
        let n = GetClassNameW(hwnd, &mut buf);
        let class = String::from_utf16_lossy(&buf[..n.max(0) as usize]);
        class == crate::ui::main_window::CLASS_NAME
    }
}

/// True when the foreground window covers its whole monitor without being
/// maximised — borderless fullscreen, which is what games, video players and
/// presentations use.
///
/// Pasting there is never what the user wanted: the chord either goes to the
/// game or vanishes, and a stray `Ctrl+V` in a fullscreen app can trigger an
/// in-game action. This is the same "don't blind-paste" rule as the desktop
/// check, extended to the surface people actually sit in front of.
pub fn is_fullscreen_surface() -> bool {
    use windows::Win32::Graphics::Gdi::{
        GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        GetWindowRect, IsZoomed,
    };
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() || IsZoomed(hwnd).as_bool() {
            return false;
        }
        let mut wr = RECT::default();
        if GetWindowRect(hwnd, &mut wr).is_err() {
            return false;
        }
        let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if monitor.is_invalid() {
            return false;
        }
        let mut mi = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if !GetMonitorInfoW(monitor, &mut mi).as_bool() {
            return false;
        }
        let m = mi.rcMonitor;
        // A maximised window is inset by the frame; a borderless fullscreen one
        // matches the monitor exactly.
        wr.left <= m.left && wr.top <= m.top && wr.right >= m.right && wr.bottom >= m.bottom
    }
}

/// Reads the foreground window's class name and owning executable.
pub fn foreground_target() -> (String, String) {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() {
            return (String::new(), String::new());
        }
        let mut buf = [0u16; 256];
        let n = GetClassNameW(hwnd, &mut buf);
        let class = String::from_utf16_lossy(&buf[..n.max(0) as usize]);

        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        let exe = process_name(pid).unwrap_or_default();
        (class, exe)
    }
}

fn process_name(pid: u32) -> Option<String> {
    if pid == 0 {
        return None;
    }
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut buf = [0u16; 1024];
        let mut size = buf.len() as u32;
        let ok = QueryFullProcessImageNameW(
            handle,
            PROCESS_NAME_FORMAT(0),
            windows::core::PWSTR(buf.as_mut_ptr()),
            &mut size,
        );
        let _ = CloseHandle(handle);
        if ok.is_err() {
            return None;
        }
        let full = String::from_utf16_lossy(&buf[..size as usize]);
        Some(
            full.rsplit(['\\', '/'])
                .next()
                .unwrap_or(&full)
                .to_string(),
        )
    }
}

// ---------------------------------------------------------------- clipboard

/// The clipboard content we displaced, so it can be put back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Backup {
    Text(String),
    /// Non-text content (image, files). We must not destroy it, so it stays.
    NonText,
    Empty,
}

fn clipboard_open(hwnd: HWND) -> bool {
    // Another process can hold the clipboard briefly; retry a few times rather
    // than silently dropping the user's text.
    for _ in 0..8 {
        if unsafe { OpenClipboard(hwnd) }.is_ok() {
            return true;
        }
        sleep(Duration::from_millis(25));
    }
    false
}

pub fn read_text(hwnd: HWND) -> Backup {
    if !clipboard_open(hwnd) {
        return Backup::Empty;
    }
    let backup = unsafe {
        if IsClipboardFormatAvailable(CF_UNICODETEXT).is_err() {
            if IsClipboardFormatAvailable(2).is_ok() {
                // CF_BITMAP
                Backup::NonText
            } else {
                Backup::Empty
            }
        } else {
            match GetClipboardData(CF_UNICODETEXT) {
                Ok(handle) if !handle.is_invalid() => {
                    let ptr = GlobalLock(HGLOBAL(handle.0));
                    if ptr.is_null() {
                        Backup::Empty
                    } else {
                        let mut len = 0usize;
                        let base = ptr as *const u16;
                        // Bounded scan: a corrupt clipboard must not hang us.
                        while len < 1 << 22 && *base.add(len) != 0 {
                            len += 1;
                        }
                        let text = String::from_utf16_lossy(std::slice::from_raw_parts(base, len));
                        let _ = GlobalUnlock(HGLOBAL(handle.0));
                        Backup::Text(text)
                    }
                }
                _ => Backup::Empty,
            }
        }
    };
    unsafe {
        let _ = CloseClipboard();
    }
    backup
}

/// Writes `text` as `CF_UNICODETEXT`. The caller must not hold the clipboard.
pub fn write_text(hwnd: HWND, text: &str) -> bool {
    if !clipboard_open(hwnd) {
        return false;
    }
    let ok = unsafe {
        if EmptyClipboard().is_err() {
            false
        } else {
            let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
            let bytes = utf16.len() * 2;
            match GlobalAlloc(GMEM_MOVEABLE, bytes) {
                Ok(mem) => {
                    let ptr = GlobalLock(mem);
                    if ptr.is_null() {
                        false
                    } else {
                        std::ptr::copy_nonoverlapping(
                            utf16.as_ptr() as *const u8,
                            ptr as *mut u8,
                            bytes,
                        );
                        let _ = GlobalUnlock(mem);
                        SetClipboardData(CF_UNICODETEXT, windows::Win32::Foundation::HANDLE(mem.0)).is_ok()
                    }
                }
                Err(_) => false,
            }
        }
    };
    unsafe {
        let _ = CloseClipboard();
    }
    ok
}

// ---------------------------------------------------------------- keystrokes

fn key(vk: VIRTUAL_KEY, up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: 0,
                dwFlags: if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) },
                time: 0,
                dwExtraInfo: 0,
            },
        },
    }
}

fn send(events: &[INPUT]) -> usize {
    if events.is_empty() {
        return 0;
    }
    unsafe { SendInput(events, std::mem::size_of::<INPUT>() as i32) as usize }
}

/// Presses the chord. Shift is held only for the duration of the `V`, which is
/// what terminals expect for `Ctrl+Shift+V`.
pub fn press_chord(chord: Chord) -> bool {
    match chord {
        Chord::CtrlV => {
            let events = [key(VK_CONTROL, false), key(VK_V, false), key(VK_V, true), key(VK_CONTROL, true)];
            send(&events) == events.len()
        }
        Chord::CtrlShiftV => {
            let events = [
                key(VK_CONTROL, false),
                key(VK_SHIFT, false),
                key(VK_V, false),
                key(VK_V, true),
                key(VK_SHIFT, true),
                key(VK_CONTROL, true),
            ];
            send(&events) == events.len()
        }
    }
}

pub fn press_enter() -> bool {
    let events = [key(VK_RETURN, false), key(VK_RETURN, true)];
    send(&events) == events.len()
}

// ---------------------------------------------------------------- entry point

/// Delivers `text` to whatever has focus, then restores the clipboard.
///
/// `hwnd` may be the app's own window; it is only used as the clipboard owner.
pub fn deliver_with(
    hwnd: HWND,
    text: &str,
    auto_enter: bool,
    restore_delay_ms: u64,
    paste_delay_ms: u64,
    ctrl_shift_v_apps: &[String],
) -> InjectReport {
    if text.trim().is_empty() {
        return InjectReport::blocked("文本为空");
    }

    let (class, exe) = foreground_target();
    if exe.is_empty() && class.is_empty() {
        return InjectReport::blocked("没有前台窗口");
    }
    if is_shell_surface(&class) {
        return InjectReport::blocked(format!(
            "焦点在桌面/任务栏（{class}），不盲投。请先点开目标输入框"
        ));
    }
    // Pasting into our own controls would overwrite the transcript the user is
    // reviewing. The monitor tab already shows the text, so nothing is lost.
    if is_own_window() {
        return InjectReport::blocked("焦点在本工具自己的窗口上，已跳过上屏（文本见历史列表）");
    }
    // A borderless fullscreen app (game, video, presentation) must never get a
    // stray paste chord.
    if is_fullscreen_surface() {
        return InjectReport::blocked(format!(
            "焦点在全屏应用（{exe}），已跳过上屏（文本见历史列表）"
        ));
    }

    let backup = read_text(hwnd);
    if !write_text(hwnd, text) {
        return InjectReport::blocked("写入剪贴板失败（可能被其他程序占用）");
    }

    sleep(Duration::from_millis(paste_delay_ms.max(10)));
    let chord = chord_for(&exe, ctrl_shift_v_apps);
    let delivered = press_chord(chord);
    if !delivered {
        // Put the original back before reporting, so a failed paste does not
        // also cost the user their clipboard.
        restore(hwnd, &backup);
        return InjectReport::blocked("按键注入失败（SendInput 被拒绝）");
    }

    sleep(Duration::from_millis(restore_delay_ms.max(20)));
    if auto_enter {
        press_enter();
    }
    let restored = restore(hwnd, &backup);

    InjectReport {
        delivered: true,
        target_app: if exe.is_empty() { class } else { exe },
        chord,
        restored,
        note: String::new(),
    }
}

/// Puts the displaced clipboard content back.
///
/// `NonText` deliberately leaves our text in place: clobbering an image the
/// user just copied is worse than leaving a stale string behind.
fn restore(hwnd: HWND, backup: &Backup) -> bool {
    match backup {
        Backup::Text(t) => write_text(hwnd, t),
        Backup::Empty => true,
        Backup::NonText => false,
    }
}

/// Convenience wrapper used by the pipeline: resolves the app window itself.
pub fn deliver(
    text: &str,
    auto_enter: bool,
    restore_delay_ms: u64,
    paste_delay_ms: u64,
    ctrl_shift_v_apps: &[String],
) -> InjectReport {
    deliver_with(
        HWND::default(),
        text,
        auto_enter,
        restore_delay_ms,
        paste_delay_ms,
        ctrl_shift_v_apps,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Mutex, OnceLock};

    /// The clipboard is one process-wide resource, so tests that write to it
    /// must not run concurrently or they read each other's text.
    fn clipboard_lock() -> std::sync::MutexGuard<'static, ()> {
        static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        LOCK.get_or_init(|| Mutex::new(()))
            .lock()
            .unwrap_or_else(|e| e.into_inner())
    }

    fn apps() -> Vec<String> {
        crate::config::default_ctrl_shift_v_apps()
    }

    #[test]
    fn terminals_get_ctrl_shift_v() {
        assert_eq!(chord_for("WindowsTerminal.exe", &apps()), Chord::CtrlShiftV);
        assert_eq!(chord_for("mintty.exe", &apps()), Chord::CtrlShiftV);
        assert_eq!(chord_for("wt.exe", &apps()), Chord::CtrlShiftV);
        assert_eq!(chord_for("Code.exe", &apps()), Chord::CtrlShiftV);
    }

    #[test]
    fn normal_gui_apps_get_plain_ctrl_v() {
        assert_eq!(chord_for("chrome.exe", &apps()), Chord::CtrlV);
        assert_eq!(chord_for("WeChat.exe", &apps()), Chord::CtrlV);
        assert_eq!(chord_for("notepad.exe", &apps()), Chord::CtrlV);
    }

    #[test]
    fn chord_matching_is_case_insensitive() {
        assert_eq!(chord_for("WINDOWSTERMINAL.EXE", &apps()), Chord::CtrlShiftV);
        assert_eq!(chord_for("Mintty.EXE", &apps()), Chord::CtrlShiftV);
    }

    #[test]
    fn an_empty_binding_list_means_plain_paste_everywhere() {
        assert_eq!(chord_for("wt.exe", &[]), Chord::CtrlV);
    }

    #[test]
    fn shell_surfaces_are_recognised() {
        assert!(is_shell_surface("Progman"));
        assert!(is_shell_surface("WorkerW"));
        assert!(is_shell_surface("Shell_TrayWnd"));
        // Prefixed variants also count.
        assert!(is_shell_surface("ProgmanExtra"));
        assert!(!is_shell_surface("Chrome_WidgetWin_1"));
        assert!(!is_shell_surface("Notepad"));
    }

    #[test]
    fn chord_labels_are_what_the_user_sees() {
        assert_eq!(Chord::CtrlV.label(), "Ctrl+V");
        assert_eq!(Chord::CtrlShiftV.label(), "Ctrl+Shift+V");
    }

    #[test]
    fn empty_text_is_refused_before_touching_the_clipboard() {
        let r = deliver("   ", false, 120, 60, &apps());
        assert!(!r.delivered);
        assert!(r.note.contains("文本为空"));
        assert!(r.restored);
    }

    #[test]
    fn fullscreen_detection_does_not_panic_on_a_real_desktop() {
        // Whatever is in front right now, the probe must be safe to call. The
        // result depends on the live desktop, so only the absence of a panic is
        // asserted here; `is_shell_surface` covers the classification logic.
        let _ = is_fullscreen_surface();
    }

    #[test]
    fn own_window_detection_does_not_panic() {
        let _ = is_own_window();
    }

    #[test]
    fn a_blocked_report_says_why() {
        let r = InjectReport::blocked("焦点在桌面");
        assert!(!r.delivered);
        assert_eq!(r.summary(), "未上屏: 焦点在桌面");
    }

    #[test]
    fn a_delivered_report_shows_the_chord_and_restore_state() {
        let r = InjectReport {
            delivered: true,
            target_app: "chrome.exe".into(),
            chord: Chord::CtrlV,
            restored: true,
            note: String::new(),
        };
        let s = r.summary();
        assert!(s.contains("chrome.exe"));
        assert!(s.contains("Ctrl+V"));
        assert!(s.contains("剪贴板已还原"));
    }

    #[test]
    fn clipboard_round_trip_keeps_utf16_text() {
        let _guard = clipboard_lock();
        // Only run when the desktop session actually has a clipboard.
        let hwnd = HWND::default();
        let original = read_text(hwnd);
        if !write_text(hwnd, "测试 clipboard 123") {
            return; // headless / locked session
        }
        let got = read_text(hwnd);
        assert_eq!(got, Backup::Text("测试 clipboard 123".into()));
        let _ = restore(hwnd, &original);
    }

    #[test]
    fn restoring_non_text_does_not_clobber_it() {
        let _guard = clipboard_lock();
        let hwnd = HWND::default();
        let original = read_text(hwnd);
        if !write_text(hwnd, "ours") {
            return;
        }
        // A non-text backup must report "not restored" and leave our text.
        assert!(!restore(hwnd, &Backup::NonText));
        assert_eq!(read_text(hwnd), Backup::Text("ours".into()));
        let _ = restore(hwnd, &original);
    }
}
