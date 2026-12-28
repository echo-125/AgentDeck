//! Clipboard-backed injection at the caret.
//!
//! The sequence is: snapshot the whole clipboard, write ours, focus-safe paste
//! chord for the foreground app, wait, then put every original format back. The
//! restore step is what makes this feel like a native IME rather than a tool
//! that eats the user's clipboard.
//!
//! Transaction rules:
//! * One process-wide mutex wraps the entire snapshot → write → paste → restore
//!   transaction, and is also shared by `write_text()` / `read_text()`, so two
//!   recordings can never interleave their clipboard writes or pastes.
//! * Every original clipboard format is copied before the clipboard is touched.
//!   If any format cannot be saved, injection is refused and the clipboard is
//!   left exactly as it was. If the clipboard cannot be opened at all, nothing
//!   is overwritten and the failure is reported.
//! * Before restoring, the clipboard sequence number must still be the one
//!   produced by our write; if another program changed the clipboard meanwhile
//!   we leave its new content alone and report `restored = false`.

use std::sync::{Mutex, MutexGuard, OnceLock};
use std::thread::sleep;
use std::time::Duration;

use windows::core::PCWSTR;
use windows::Win32::Foundation::{
    CloseHandle, GetLastError, GlobalFree, SetLastError, ERROR_SUCCESS, HANDLE, HGLOBAL, HWND, RECT,
};
use windows::Win32::Graphics::Gdi::{
    CopyEnhMetaFileW, DeleteEnhMetaFile, DeleteObject, GetMonitorInfoW, MonitorFromWindow, HBITMAP,
    HENHMETAFILE, HGDIOBJ, MONITORINFO, MONITOR_DEFAULTTONEAREST,
};
use windows::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, EnumClipboardFormats, GetClipboardData,
    GetClipboardFormatNameW, GetClipboardSequenceNumber, IsClipboardFormatAvailable, OpenClipboard,
    SetClipboardData,
};
use windows::Win32::System::Memory::{
    GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock, GMEM_MOVEABLE,
};
use windows::Win32::Security::{
    GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, TokenIntegrityLevel,
    TOKEN_MANDATORY_LABEL, TOKEN_QUERY,
};
use windows::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, OpenProcessToken, QueryFullProcessImageNameW,
    PROCESS_NAME_FORMAT, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS, KEYEVENTF_KEYUP,
    KEYEVENTF_UNICODE, VIRTUAL_KEY, VK_BACK, VK_CONTROL, VK_DELETE, VK_DOWN, VK_ESCAPE, VK_LEFT,
    VK_RETURN, VK_RIGHT, VK_SHIFT, VK_SPACE, VK_TAB, VK_UP, VK_V, VK_Z,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CopyImage, GetClassNameW, GetForegroundWindow, GetWindowRect, GetWindowThreadProcessId,
    IsZoomed, IMAGE_BITMAP, IMAGE_FLAGS,
};

pub const CF_TEXT: u32 = 1;
pub const CF_BITMAP: u32 = 2;
pub const CF_METAFILEPICT: u32 = 3;
pub const CF_OEMTEXT: u32 = 7;
pub const CF_DIB: u32 = 8;
pub const CF_PALETTE: u32 = 9;
pub const CF_UNICODETEXT: u32 = 13;
pub const CF_ENHMETAFILE: u32 = 14;
pub const CF_HDROP: u32 = 15;
pub const CF_LOCALE: u32 = 16;
pub const CF_DIBV5: u32 = 17;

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
    Unicode,
}

impl Chord {
    pub fn label(self) -> &'static str {
        match self {
            Chord::CtrlV => "Ctrl+V",
            Chord::CtrlShiftV => "Ctrl+Shift+V",
            Chord::Unicode => "Unicode 直输",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InjectReport {
    pub delivered: bool,
    pub target_app: String,
    pub chord: Chord,
    /// `true` only when the previous clipboard was actually put back (or was
    /// never touched in the first place).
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
            let mut s = format!(
                "已上屏 → {} ({}){}",
                self.target_app,
                self.chord.label(),
                if self.restored {
                    "，剪贴板已还原"
                } else {
                    "，剪贴板未还原"
                }
            );
            if !self.note.is_empty() {
                s.push_str(&format!("（{}）", self.note));
            }
            s
        } else {
            format!("未上屏: {}", self.note)
        }
    }

    /// Compact single-line summary for the main window without verbose
    /// parenthetical diagnostics (those stay in the hover tooltip).
    pub fn short_summary(&self) -> String {
        if self.delivered {
            if self.restored {
                format!("已上屏 → {}", self.target_app)
            } else if self.note.contains("其他程序修改") {
                format!("已上屏 → {} · 剪贴板已保留", self.target_app)
            } else {
                format!("已上屏 → {} · 剪贴板未还原", self.target_app)
            }
        } else if self.note.contains("本工具自己的窗口") {
            "前台已拦截 · 本工具窗口".into()
        } else if self.note.contains("桌面/任务栏") {
            "前台已拦截 · 桌面/任务栏".into()
        } else if self.note.contains("全屏应用") {
            "前台已拦截 · 全屏应用".into()
        } else if self.note.contains("UIPI") || self.note.contains("管理员权限") {
            "前台已拦截 · 管理员窗口".into()
        } else if self.note.contains("前台窗口已变化") {
            "已取消 · 前台窗口变化".into()
        } else {
            format!("未上屏 · {}", clip_chars(&self.note, 18))
        }
    }
}

fn clip_chars(s: &str, max_chars: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let head: String = trimmed.chars().take(max_chars).collect();
    format!("{head}…")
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

// ---------------------------------------------------------------- foreground

fn window_class(hwnd: HWND) -> String {
    let mut buf = [0u16; 256];
    let n = unsafe { GetClassNameW(hwnd, &mut buf) };
    String::from_utf16_lossy(&buf[..n.max(0) as usize])
}

fn window_pid(hwnd: HWND) -> u32 {
    let mut pid = 0u32;
    unsafe {
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
    }
    pid
}

/// Our own process has exactly two top-level surfaces that must never receive a
/// paste: the main AgentDeck window and its `#32770` common dialogs (file
/// pickers, message boxes). Other windows of the same test binary (such as the
/// integration test's throwaway EDIT window) are deliberately still allowed.
fn is_own_window_pid_class(pid: u32, class: &str) -> bool {
    pid != 0
        && pid == std::process::id()
        && (class == crate::ui::main_window::CLASS_NAME || class == "#32770")
}

/// True when the foreground window is the AgentDeck window or one of its own
/// `#32770` dialogs. Pasting into our own controls would replace the transcript
/// being reviewed, so the caller skips injection and leaves the text in the
/// history list.
pub fn is_own_window() -> bool {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() {
            return false;
        }
        let class = window_class(hwnd);
        is_own_window_pid_class(window_pid(hwnd), &class)
    }
}

fn is_fullscreen_hwnd(hwnd: HWND) -> bool {
    unsafe {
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

/// True when the foreground window covers its whole monitor without being
/// maximised — borderless fullscreen, which is what games, video players and
/// presentations use.
pub fn is_fullscreen_surface() -> bool {
    let hwnd = unsafe { GetForegroundWindow() };
    if hwnd.is_invalid() {
        return false;
    }
    is_fullscreen_hwnd(hwnd)
}

/// Reads the foreground window's class name and owning executable.
pub fn foreground_target() -> (String, String) {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() {
            return (String::new(), String::new());
        }
        let class = window_class(hwnd);
        let pid = window_pid(hwnd);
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
        Some(full.rsplit(['\\', '/']).next().unwrap_or(&full).to_string())
    }
}

/// Integrity level RID for a process token (e.g. 0x2000 Medium, 0x3000 High).
/// Returns `None` on failure so callers fail open without blocking normal apps.
fn token_integrity_rid(process: HANDLE) -> Option<u32> {
    unsafe {
        let mut token = HANDLE::default();
        if OpenProcessToken(process, TOKEN_QUERY, &mut token).is_err() {
            return None;
        }
        let mut needed = 0u32;
        let _ = GetTokenInformation(token, TokenIntegrityLevel, None, 0, &mut needed);
        if needed == 0 || needed > 4096 {
            let _ = CloseHandle(token);
            return None;
        }
        let mut buf = vec![0u8; needed as usize];
        let ok = GetTokenInformation(
            token,
            TokenIntegrityLevel,
            Some(buf.as_mut_ptr() as *mut _),
            needed,
            &mut needed,
        );
        let _ = CloseHandle(token);
        if ok.is_err() {
            return None;
        }
        let label = &*(buf.as_ptr() as *const TOKEN_MANDATORY_LABEL);
        if label.Label.Sid.is_invalid() {
            return None;
        }
        let count_ptr = GetSidSubAuthorityCount(label.Label.Sid);
        if count_ptr.is_null() || *count_ptr == 0 {
            return None;
        }
        let last_idx = (*count_ptr - 1) as u32;
        let sub_ptr = GetSidSubAuthority(label.Label.Sid, last_idx);
        if sub_ptr.is_null() {
            return None;
        }
        Some(*sub_ptr)
    }
}

/// True when the target process runs at a strictly higher UIPI integrity level
/// than AgentDeck (e.g. Administrator terminal while we are Medium). Synthetic
/// keystrokes to such windows are silently dropped by Windows.
fn is_uipi_blocked(pid: u32) -> bool {
    if pid == 0 || pid == std::process::id() {
        return false;
    }
    unsafe {
        let self_rid = token_integrity_rid(GetCurrentProcess());
        let Some(our_il) = self_rid else {
            return false;
        };
        let target_proc = match OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) {
            Ok(handle) => handle,
            // ACCESS_DENIED against a known PID usually means a protected or
            // higher-integrity process that will also reject SendInput.
            Err(e) => return e.code().0 as u32 == 0x8007_0005,
        };
        let target_il = token_integrity_rid(target_proc);
        let _ = CloseHandle(target_proc);
        matches!(target_il, Some(il) if il > our_il)
    }
}

/// Everything we need to know about the paste target, sampled once from one
/// `GetForegroundWindow()` call so the shell/own/fullscreen guards and the
/// executable/chord choice cannot disagree about which window is focused.
struct Target {
    hwnd: isize,
    class: String,
    exe: String,
    own: bool,
    shell: bool,
    fullscreen: bool,
    elevated: bool,
}

fn sample_target() -> Option<Target> {
    unsafe {
        let hwnd = GetForegroundWindow();
        if hwnd.is_invalid() {
            return None;
        }
        let class = window_class(hwnd);
        let pid = window_pid(hwnd);
        let exe = process_name(pid).unwrap_or_default();
        if class.is_empty() && exe.is_empty() {
            return None;
        }
        Some(Target {
            hwnd: hwnd.0 as isize,
            own: is_own_window_pid_class(pid, &class),
            shell: is_shell_surface(&class),
            fullscreen: is_fullscreen_hwnd(hwnd),
            elevated: is_uipi_blocked(pid),
            class,
            exe,
        })
    }
}

impl Target {
    /// A final identity check right before synthetic keystrokes: if focus moved
    /// after the initial sample we cancel instead of pasting into a different
    /// (possibly own/fullscreen) window. This does not re-run the classification.
    fn still_foreground(&self) -> bool {
        let now = unsafe { GetForegroundWindow() };
        !now.is_invalid() && now.0 as isize == self.hwnd
    }
}

// ---------------------------------------------------------------- clipboard

/// A lightweight view used by `read_text()` and the legacy integration tests.
/// The full transaction backup lives in `ClipboardSnapshot` below.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Backup {
    Text(String),
    /// Non-text content (image, files, ...).
    NonText,
    Empty,
}

/// The clipboard is one process-wide resource, and a delivery transaction spans
/// several Win32 calls plus sleeps. Hold this lock for the entire transaction so
/// concurrent captures cannot paste each other's text or restore each other's
/// backup. Also taken by `write_text()` and `read_text()`.
fn clipboard_mutex() -> MutexGuard<'static, ()> {
    static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| Mutex::new(()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn clipboard_open(hwnd: HWND) -> bool {
    // Another process can hold the clipboard briefly; retry a few times rather
    // than silently dropping the user's clipboard.
    for _ in 0..8 {
        if unsafe { OpenClipboard(hwnd) }.is_ok() {
            return true;
        }
        sleep(Duration::from_millis(25));
    }
    false
}

/// How a clipboard format's data is stored in the clipboard.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FormatKind {
    /// Handle to a `GMEM_MOVEABLE` block, copied byte-for-byte via `GlobalSize`.
    HGlobal,
    /// GDI bitmap handle, copied with `CopyImage`.
    Bitmap,
    /// GDI enhanced metafile handle, copied with `CopyEnhMetaFileW`.
    EnhMetaFile,
    /// We cannot make an independent lossless copy, so injection must abort
    /// before the clipboard is overwritten.
    Unsupported,
}

/// Classifies a standard or registered clipboard format by how its handle must
/// be duplicated. Unknown/private/GDI-object formats are treated as
/// unsupported: refusing to inject is always better than destroying them.
fn format_kind(format: u32) -> FormatKind {
    match format {
        // Standard HGLOBAL-backed formats: text, OEM text, Unicode text,
        // symbolic link/DIF/TIFF/RIFF/WAVE, DIB/DIBV5, file list (CF_HDROP),
        // locale, and pen data.
        CF_TEXT | 4 | 5 | 6 | CF_OEMTEXT | CF_DIB | 10 | 11 | 12 | CF_UNICODETEXT | CF_HDROP
        | CF_LOCALE | CF_DIBV5 => FormatKind::HGlobal,
        CF_BITMAP => FormatKind::Bitmap,
        CF_ENHMETAFILE => FormatKind::EnhMetaFile,
        // CF_METAFILEPICT / CF_PALETTE need format-specific deep copies we do
        // not implement; owner-display, DSP, private and raw GDI-object formats
        // cannot be duplicated generically.
        CF_METAFILEPICT | CF_PALETTE | 0x80..=0x8F | 0x200..=0x2FF | 0x300..=0x3FF => {
            FormatKind::Unsupported
        }
        // Registered (application-defined) formats are conventionally HGLOBAL
        // blocks. GlobalSize/GlobalLock validate that assumption before copy.
        f if f >= 0xC000 => FormatKind::HGlobal,
        _ => FormatKind::Unsupported,
    }
}

fn format_name(format: u32) -> String {
    let standard = match format {
        CF_TEXT => "CF_TEXT",
        CF_BITMAP => "CF_BITMAP",
        CF_METAFILEPICT => "CF_METAFILEPICT",
        4 => "CF_SYLK",
        5 => "CF_DIF",
        6 => "CF_TIFF",
        CF_OEMTEXT => "CF_OEMTEXT",
        CF_DIB => "CF_DIB",
        CF_PALETTE => "CF_PALETTE",
        10 => "CF_PENDATA",
        11 => "CF_RIFF",
        12 => "CF_WAVE",
        CF_UNICODETEXT => "CF_UNICODETEXT",
        CF_ENHMETAFILE => "CF_ENHMETAFILE",
        CF_HDROP => "CF_HDROP",
        CF_LOCALE => "CF_LOCALE",
        CF_DIBV5 => "CF_DIBV5",
        _ => "",
    };
    if !standard.is_empty() {
        return standard.to_string();
    }
    let mut buf = [0u16; 128];
    let n = unsafe { GetClipboardFormatNameW(format, &mut buf) };
    if n > 0 {
        String::from_utf16_lossy(&buf[..n as usize])
    } else {
        format!("格式 #{format}")
    }
}

/// Maximum clipboard payload we are willing to copy. Larger data aborts
/// injection before overwrite instead of risking an OOM in the small desktop app.
const MAX_SAVED_FORMAT_BYTES: usize = 256 * 1024 * 1024;

/// RAII owner of a `GMEM_MOVEABLE` allocation. `disarm()` is called only after
/// `SetClipboardData` accepted the handle; every other path frees it.
struct GlobalMem {
    handle: HGLOBAL,
    owned: bool,
}

impl GlobalMem {
    fn alloc(bytes: &[u8]) -> Option<GlobalMem> {
        let handle = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len()) }.ok()?;
        let mem = GlobalMem {
            handle,
            owned: true,
        };
        if bytes.is_empty() {
            return Some(mem);
        }
        let ptr = unsafe { GlobalLock(handle) };
        if ptr.is_null() {
            // `mem` drops here and GlobalFree's the handle.
            return None;
        }
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr as *mut u8, bytes.len());
            let _ = GlobalUnlock(handle);
        }
        Some(mem)
    }

    fn raw(&self) -> HGLOBAL {
        self.handle
    }

    fn disarm(&mut self) {
        self.owned = false;
    }
}

impl Drop for GlobalMem {
    fn drop(&mut self) {
        if self.owned && !self.handle.is_invalid() {
            unsafe {
                let _ = GlobalFree(self.handle);
            }
        }
    }
}

/// A copied clipboard payload, owned by us until it is transferred back to the
/// clipboard by `SetClipboardData` (which takes ownership).
enum SavedData {
    Bytes(Vec<u8>),
    Bitmap(HBITMAP),
    EnhMetaFile(HENHMETAFILE),
}

impl Drop for SavedData {
    fn drop(&mut self) {
        match self {
            SavedData::Bytes(_) => {}
            SavedData::Bitmap(h) => {
                if !h.0.is_null() {
                    unsafe {
                        let _ = DeleteObject(HGDIOBJ(h.0));
                    }
                }
            }
            SavedData::EnhMetaFile(h) => {
                if !h.0.is_null() {
                    unsafe {
                        let _ = DeleteEnhMetaFile(*h);
                    }
                }
            }
        }
    }
}

struct SavedFormat {
    format: u32,
    data: SavedData,
}

/// Complete, restorable backup of every format that was on the clipboard.
struct ClipboardSnapshot {
    formats: Vec<SavedFormat>,
    seq: u32,
}

fn snapshot_format(format: u32) -> Result<SavedData, String> {
    let name = format_name(format);
    match format_kind(format) {
        FormatKind::HGlobal => {
            let handle = unsafe { GetClipboardData(format) }
                .map_err(|e| format!("读取剪贴板格式 {name} 失败: {e}"))?;
            if handle.is_invalid() {
                return Err(format!("剪贴板格式 {name} 返回空句柄"));
            }
            let hglobal = HGLOBAL(handle.0);
            let size = unsafe { GlobalSize(hglobal) };
            if size == 0 {
                // GlobalSize returning 0 means this is not a plain HGLOBAL (or
                // it is empty). We cannot safely duplicate it -> abort.
                return Err(format!("剪贴板格式 {name} 不是可复制的 HGLOBAL 或内容为空"));
            }
            if size > MAX_SAVED_FORMAT_BYTES {
                return Err(format!("剪贴板格式 {name} 数据过大（{size} 字节）"));
            }
            let ptr = unsafe { GlobalLock(hglobal) };
            if ptr.is_null() {
                return Err(format!("无法锁定剪贴板格式 {name}"));
            }
            let mut bytes = vec![0u8; size];
            unsafe {
                std::ptr::copy_nonoverlapping(ptr as *const u8, bytes.as_mut_ptr(), size);
                let _ = GlobalUnlock(hglobal);
            }
            Ok(SavedData::Bytes(bytes))
        }
        FormatKind::Bitmap => {
            let handle = unsafe { GetClipboardData(format) }
                .map_err(|e| format!("读取剪贴板位图失败: {e}"))?;
            if handle.is_invalid() {
                return Err("剪贴板位图句柄为空".into());
            }
            // CopyImage duplicates the bitmap; the clipboard-owned original
            // stays in the clipboard until EmptyClipboard.
            let copy = unsafe { CopyImage(handle, IMAGE_BITMAP, 0, 0, IMAGE_FLAGS(0)) }
                .map_err(|e| format!("复制剪贴板位图失败: {e}"))?;
            if copy.is_invalid() {
                return Err("复制剪贴板位图失败".into());
            }
            Ok(SavedData::Bitmap(HBITMAP(copy.0)))
        }
        FormatKind::EnhMetaFile => {
            let handle = unsafe { GetClipboardData(format) }
                .map_err(|e| format!("读取剪贴板增强图元文件失败: {e}"))?;
            if handle.is_invalid() {
                return Err("剪贴板增强图元文件句柄为空".into());
            }
            let copy = unsafe { CopyEnhMetaFileW(HENHMETAFILE(handle.0), PCWSTR::null()) };
            if copy.0.is_null() {
                return Err("复制剪贴板增强图元文件失败".into());
            }
            Ok(SavedData::EnhMetaFile(copy))
        }
        FormatKind::Unsupported => Err(format!(
            "剪贴板格式 {name} 不支持无损备份，为避免破坏原内容已在覆写前中止"
        )),
    }
}

/// Copies every format currently on the clipboard. Must be called while the
/// clipboard is not already open. Any failure drops the partial snapshot
/// (freeing duplicated GDI handles) and returns an error before overwrite.
fn snapshot_clipboard(hwnd: HWND) -> Result<ClipboardSnapshot, String> {
    if !clipboard_open(hwnd) {
        return Err("无法打开剪贴板（可能被其他程序占用）".into());
    }
    let mut formats: Vec<SavedFormat> = Vec::new();
    let result = (|| -> Result<(), String> {
        let mut format = 0u32;
        loop {
            // EnumClipboardFormats returns 0 both at end-of-list and on error;
            // reset LastError so we can tell "no more formats" from a failure.
            unsafe {
                SetLastError(ERROR_SUCCESS);
            }
            let next = unsafe { EnumClipboardFormats(format) };
            if next == 0 {
                let err = unsafe { GetLastError() };
                if err != ERROR_SUCCESS {
                    return Err(format!("枚举剪贴板格式失败 (code {})", err.0));
                }
                break;
            }
            format = next;
            let data = snapshot_format(format)?;
            formats.push(SavedFormat { format, data });
        }
        Ok(())
    })();
    let seq = unsafe { GetClipboardSequenceNumber() };
    unsafe {
        let _ = CloseClipboard();
    }
    result?;
    Ok(ClipboardSnapshot { formats, seq })
}

enum WriteOutcome {
    Written(u32),
    /// Another program changed the clipboard between snapshot and write.
    Changed,
    /// Clipboard could not be opened; nothing was changed.
    OpenFailed,
    /// Clipboard was opened and emptied, but writing our text failed.
    WriteFailed,
}

/// Writes `text` as `CF_UNICODETEXT` and returns the clipboard sequence number
/// observed while we still own the clipboard. Caller must hold the mutex and
/// must not hold the clipboard open. If `expected_seq` is supplied and the
/// clipboard changed before we opened it, nothing is overwritten.
fn write_text_internal(hwnd: HWND, text: &str, expected_seq: Option<u32>) -> WriteOutcome {
    let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let mut bytes = Vec::with_capacity(utf16.len() * 2);
    for unit in &utf16 {
        bytes.extend_from_slice(&unit.to_le_bytes());
    }
    // Allocate before touching the clipboard so an allocation failure leaves
    // the current contents untouched; GlobalMem frees it on every error path.
    let Some(mut mem) = GlobalMem::alloc(&bytes) else {
        return WriteOutcome::OpenFailed;
    };
    if !clipboard_open(hwnd) {
        return WriteOutcome::OpenFailed;
    }
    let mut outcome = WriteOutcome::WriteFailed;
    unsafe {
        if let Some(expected) = expected_seq {
            if expected != 0 && GetClipboardSequenceNumber() != expected {
                let _ = CloseClipboard();
                return WriteOutcome::Changed;
            }
        }
        if EmptyClipboard().is_ok() && SetClipboardData(CF_UNICODETEXT, HANDLE(mem.raw().0)).is_ok()
        {
            // Ownership moved to the clipboard.
            mem.disarm();
            outcome = WriteOutcome::Written(GetClipboardSequenceNumber());
        }
        let _ = CloseClipboard();
    }
    outcome
}

enum RestoreOutcome {
    Restored,
    /// Another program changed the clipboard after our write; we left it alone.
    Changed,
    Failed(String),
}

impl RestoreOutcome {
    fn restored(&self) -> bool {
        matches!(self, RestoreOutcome::Restored)
    }
}

/// Puts the entire snapshot back, but only if the clipboard sequence number is
/// still the one produced by our write (checked while we hold the clipboard
/// open, so no other process can slip in between check and EmptyClipboard).
/// `expected_seq == None` skips the check (used after a failed write).
fn restore_snapshot(
    hwnd: HWND,
    snapshot: &mut ClipboardSnapshot,
    expected_seq: Option<u32>,
) -> RestoreOutcome {
    if !clipboard_open(hwnd) {
        return RestoreOutcome::Failed("无法打开剪贴板".into());
    }
    let outcome = unsafe {
        if let Some(expected) = expected_seq {
            if expected != 0 {
                let current = GetClipboardSequenceNumber();
                if current != expected {
                    let _ = CloseClipboard();
                    return RestoreOutcome::Changed;
                }
            }
        }
        if let Err(e) = EmptyClipboard() {
            let _ = CloseClipboard();
            return RestoreOutcome::Failed(format!("清空剪贴板失败: {e}"));
        }
        let mut failed: Option<String> = None;
        for saved in snapshot.formats.iter_mut() {
            let format = saved.format;
            match &mut saved.data {
                SavedData::Bytes(bytes) => {
                    let Some(mut mem) = GlobalMem::alloc(bytes) else {
                        failed = Some(format!("为格式 {} 分配剪贴板内存失败", format_name(format)));
                        break;
                    };
                    match SetClipboardData(format, HANDLE(mem.raw().0)) {
                        Ok(_) => mem.disarm(),
                        Err(e) => {
                            failed =
                                Some(format!("还原剪贴板格式 {} 失败: {e}", format_name(format)));
                            break;
                        }
                    }
                }
                SavedData::Bitmap(handle) => {
                    // Move the owned copy into SetClipboardData. Only on failure
                    // do we put it back so SavedData::drop frees it.
                    let raw = std::mem::replace(handle, HBITMAP(std::ptr::null_mut()));
                    if let Err(e) = SetClipboardData(format, HANDLE(raw.0)) {
                        *handle = raw;
                        failed = Some(format!("还原剪贴板位图失败: {e}"));
                        break;
                    }
                }
                SavedData::EnhMetaFile(handle) => {
                    let raw = std::mem::replace(handle, HENHMETAFILE(std::ptr::null_mut()));
                    if let Err(e) = SetClipboardData(format, HANDLE(raw.0)) {
                        *handle = raw;
                        failed = Some(format!("还原剪贴板增强图元文件失败: {e}"));
                        break;
                    }
                }
            }
        }
        let _ = CloseClipboard();
        match failed {
            Some(e) => RestoreOutcome::Failed(e),
            None => RestoreOutcome::Restored,
        }
    };
    outcome
}

/// Read-only view of the current clipboard. Text is read from an HGLOBAL whose
/// length is bounded by `GlobalSize` first (never by an unbounded scan), and
/// images/files/other formats are reported as `NonText` rather than `Empty`.
pub fn read_text(hwnd: HWND) -> Backup {
    let _guard = clipboard_mutex();
    if !clipboard_open(hwnd) {
        return Backup::Empty;
    }
    let backup = unsafe {
        let has_any_format = EnumClipboardFormats(0) != 0;
        if IsClipboardFormatAvailable(CF_UNICODETEXT).is_ok() {
            match GetClipboardData(CF_UNICODETEXT) {
                Ok(handle) if !handle.is_invalid() => {
                    let hglobal = HGLOBAL(handle.0);
                    let size = GlobalSize(hglobal);
                    if size < 2 {
                        Backup::NonText
                    } else {
                        let ptr = GlobalLock(hglobal);
                        if ptr.is_null() {
                            Backup::NonText
                        } else {
                            // Bound by the real allocation size as well as a hard
                            // cap for corrupt clipboards.
                            let max_units = (size / 2).min(1 << 22);
                            let base = ptr as *const u16;
                            let mut len = 0usize;
                            while len < max_units && *base.add(len) != 0 {
                                len += 1;
                            }
                            let text =
                                String::from_utf16_lossy(std::slice::from_raw_parts(base, len));
                            let _ = GlobalUnlock(hglobal);
                            Backup::Text(text)
                        }
                    }
                }
                _ => Backup::NonText,
            }
        } else if has_any_format {
            Backup::NonText
        } else {
            Backup::Empty
        }
    };
    unsafe {
        let _ = CloseClipboard();
    }
    backup
}

/// Writes `text` as `CF_UNICODETEXT`. The caller must not hold the clipboard.
/// Takes the same process-wide lock as injection transactions.
pub fn write_text(hwnd: HWND, text: &str) -> bool {
    let _guard = clipboard_mutex();
    matches!(
        write_text_internal(hwnd, text, None),
        WriteOutcome::Written(_)
    )
}

// ---------------------------------------------------------------- keystrokes

fn key(vk: VIRTUAL_KEY, up: bool) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: 0,
                dwFlags: if up {
                    KEYEVENTF_KEYUP
                } else {
                    KEYBD_EVENT_FLAGS(0)
                },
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

fn release_held(held: &[VIRTUAL_KEY]) {
    for &vk in held.iter().rev() {
        let _ = send(&[key(vk, true)]);
    }
}

/// Sends key events one at a time, tracking which keys are currently held.
/// If any event is rejected (partial `SendInput` acceptance or UIPI refusal),
/// every held modifier/key is released in reverse order so Ctrl/Shift can never
/// stay stuck down.
fn press_sequence(events: &[(VIRTUAL_KEY, bool)]) -> bool {
    let mut held: Vec<VIRTUAL_KEY> = Vec::new();
    for &(vk, up) in events {
        if up {
            if send(&[key(vk, true)]) != 1 {
                release_held(&held);
                return false;
            }
            if let Some(pos) = held.iter().rposition(|&k| k == vk) {
                held.remove(pos);
            }
        } else {
            if send(&[key(vk, false)]) != 1 {
                release_held(&held);
                return false;
            }
            held.push(vk);
        }
    }
    true
}

const CTRL_V_EVENTS: [(VIRTUAL_KEY, bool); 4] = [
    (VK_CONTROL, false),
    (VK_V, false),
    (VK_V, true),
    (VK_CONTROL, true),
];

const CTRL_SHIFT_V_EVENTS: [(VIRTUAL_KEY, bool); 6] = [
    (VK_CONTROL, false),
    (VK_SHIFT, false),
    (VK_V, false),
    (VK_V, true),
    (VK_SHIFT, true),
    (VK_CONTROL, true),
];

/// Presses the chord. Shift is held only for the duration of the `V`, which is
/// what terminals expect for `Ctrl+Shift+V`.
pub fn press_chord(chord: Chord) -> bool {
    match chord {
        Chord::CtrlV => press_sequence(&CTRL_V_EVENTS),
        Chord::CtrlShiftV => press_sequence(&CTRL_SHIFT_V_EVENTS),
        Chord::Unicode => false,
    }
}

pub fn press_enter() -> bool {
    press_sequence(&[(VK_RETURN, false), (VK_RETURN, true)])
}

const CTRL_Z_EVENTS: [(VIRTUAL_KEY, bool); 4] = [
    (VK_CONTROL, false),
    (VK_Z, false),
    (VK_Z, true),
    (VK_CONTROL, true),
];

/// Sends a single remote key action from the `KEY_ACTION` whitelist to the
/// foreground window while enforcing the exact same own/shell/fullscreen/UIPI
/// safety guards as text injection. Punctuation (`comma`/`period`) goes
/// straight through `KEYEVENTF_UNICODE` without touching the clipboard.
/// Modifier chords (`undo`) release held modifiers in reverse order on error.
pub fn send_key_action(key: crate::protocol::KeyAction, repeat: u32) -> Result<String, String> {
    let count = repeat.clamp(1, crate::protocol::MAX_KEY_ACTION_REPEAT);
    let _tx = clipboard_mutex();

    let Some(target) = sample_target() else {
        return Err("没有前台窗口".into());
    };
    if target.own {
        return Err("焦点在本工具自己的窗口上，已跳过远程按键".into());
    }
    if target.shell {
        return Err(format!("焦点在桌面/任务栏（{}），已跳过远程按键", target.class));
    }
    if target.fullscreen {
        let app = target_label(&target);
        return Err(format!("焦点在全屏应用（{app}），已跳过远程按键"));
    }
    if target.elevated {
        let app = target_label(&target);
        return Err(format!("目标窗口 {app} 为管理员权限（UIPI 拦截），已跳过远程按键"));
    }
    if !target.still_foreground() {
        return Err("前台窗口已变化，已取消远程按键".into());
    }

    let app = target_label(&target);
    if let Some(text) = key.unicode_text() {
        for i in 0..count {
            if i > 0 && !target.still_foreground() {
                return Err("前台窗口已变化，已中断远程按键".into());
            }
            let (ok, dropped) = type_unicode(text);
            if !ok || dropped > 0 {
                return Err(format!(
                    "远程标点 {} 注入失败（有 {dropped} 个字符被系统拒绝）",
                    key.label()
                ));
            }
        }
        return if count == 1 {
            Ok(format!("已输入 {text} → {app}"))
        } else {
            Ok(format!("已输入 {text}×{count} → {app}"))
        };
    }

    if key == crate::protocol::KeyAction::Undo {
        for i in 0..count {
            if i > 0 && !target.still_foreground() {
                return Err("前台窗口已变化，已中断远程按键".into());
            }
            if !press_sequence(&CTRL_Z_EVENTS) {
                return Err(format!("远程按键 {} 注入失败（SendInput 被拒绝）", key.label()));
            }
        }
        return if count == 1 {
            Ok(format!("已发送按键 {} → {}", key.label(), app))
        } else {
            Ok(format!("已发送按键 {}×{} → {}", key.label(), count, app))
        };
    }

    let vk = match key {
        crate::protocol::KeyAction::Backspace => VK_BACK,
        crate::protocol::KeyAction::Enter => VK_RETURN,
        crate::protocol::KeyAction::Space => VK_SPACE,
        crate::protocol::KeyAction::Tab => VK_TAB,
        crate::protocol::KeyAction::Esc => VK_ESCAPE,
        crate::protocol::KeyAction::Delete => VK_DELETE,
        crate::protocol::KeyAction::Up => VK_UP,
        crate::protocol::KeyAction::Down => VK_DOWN,
        crate::protocol::KeyAction::Left => VK_LEFT,
        crate::protocol::KeyAction::Right => VK_RIGHT,
        crate::protocol::KeyAction::Comma
        | crate::protocol::KeyAction::Period
        | crate::protocol::KeyAction::Undo => unreachable!(),
    };
    for i in 0..count {
        if i > 0 && !target.still_foreground() {
            return Err("前台窗口已变化，已中断远程按键".into());
        }
        if !press_sequence(&[(vk, false), (vk, true)]) {
            return Err(format!("远程按键 {} 注入失败（SendInput 被拒绝）", key.label()));
        }
    }
    if count == 1 {
        Ok(format!("已发送按键 {} → {}", key.label(), app))
    } else {
        Ok(format!("已发送按键 {}×{} → {}", key.label(), count, app))
    }
}

/// Sends text directly via `KEYEVENTF_UNICODE` without touching the clipboard.
/// Returns `(all_sent, dropped_units)`. Newlines emit a real `VK_RETURN` so
/// chat boxes and editors treat them as line breaks rather than literal 0x0A.
pub fn type_unicode(text: &str) -> (bool, usize) {
    const CHUNK_EVENTS: usize = 40; // 20 UTF-16 code units per SendInput call
    let clean = text.replace('\r', "");
    let mut dropped = 0usize;
    let mut batch: Vec<INPUT> = Vec::with_capacity(CHUNK_EVENTS);

    for (line_idx, line) in clean.split('\n').enumerate() {
        if line_idx > 0 && !press_enter() {
            dropped += 1;
        }
        batch.clear();
        for unit in line.encode_utf16() {
            batch.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: unit,
                        dwFlags: KEYEVENTF_UNICODE,
                        time: 0,
                        dwExtraInfo: 0,
                    },
                },
            });
            batch.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(0),
                        wScan: unit,
                        dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: 0,
                    },
                },
            });
            if batch.len() >= CHUNK_EVENTS {
                let sent = send(&batch);
                if sent < batch.len() {
                    dropped += (batch.len() - sent).div_ceil(2);
                }
                batch.clear();
                sleep(Duration::from_millis(1));
            }
        }
        if !batch.is_empty() {
            let sent = send(&batch);
            if sent < batch.len() {
                dropped += (batch.len() - sent).div_ceil(2);
            }
            batch.clear();
            sleep(Duration::from_millis(1));
        }
    }
    (dropped == 0, dropped)
}

/// Per-app delivery rules passed into [`deliver_with_policy`].
#[derive(Debug, Clone, Default)]
pub struct InjectPolicy<'a> {
    pub auto_enter: bool,
    pub restore_delay_ms: u64,
    pub paste_delay_ms: u64,
    pub ctrl_shift_v_apps: &'a [String],
    pub direct_apps: &'a [String],
    pub paste_apps: &'a [String],
    pub enter_apps: &'a [String],
}

fn app_listed(exe: &str, apps: &[String]) -> bool {
    if exe.is_empty() {
        return false;
    }
    let lower = exe.to_ascii_lowercase();
    apps.iter().any(|a| a.to_ascii_lowercase() == lower)
}

fn target_label(target: &Target) -> String {
    if target.exe.is_empty() {
        target.class.clone()
    } else {
        target.exe.clone()
    }
}

// ---------------------------------------------------------------- entry point

fn blocked_after_write(reason: String, outcome: RestoreOutcome) -> InjectReport {
    let restored = outcome.restored();
    let note = match outcome {
        RestoreOutcome::Restored => reason,
        RestoreOutcome::Changed => format!("{reason}；剪贴板已被其他程序修改，未能还原原内容"),
        RestoreOutcome::Failed(e) => format!("{reason}；还原剪贴板失败：{e}"),
    };
    InjectReport {
        delivered: false,
        target_app: String::new(),
        chord: Chord::CtrlV,
        restored,
        note,
    }
}

/// Delivers `text` to whatever has focus, then restores the whole clipboard.
///
/// `hwnd` may be the app's own window; it is only used as the clipboard owner.
/// The entire snapshot → write → paste → restore transaction is serialized by
/// a process-wide mutex.
pub fn deliver_with(
    hwnd: HWND,
    text: &str,
    auto_enter: bool,
    restore_delay_ms: u64,
    paste_delay_ms: u64,
    ctrl_shift_v_apps: &[String],
) -> InjectReport {
    deliver_with_policy(
        hwnd,
        text,
        &InjectPolicy {
            auto_enter,
            restore_delay_ms,
            paste_delay_ms,
            ctrl_shift_v_apps,
            direct_apps: &[],
            paste_apps: &[],
            enter_apps: &[],
        },
    )
}

/// Delivers `text` according to foreground safety guards and per-app policy:
/// * Elevated (UIPI) targets are skipped explicitly instead of failing silently.
/// * `direct_apps` (unless overridden by `paste_apps`) use `KEYEVENTF_UNICODE`
///   without touching the clipboard.
/// * If full clipboard backup fails because of an unsupported format, falls back
///   to `KEYEVENTF_UNICODE` so neither the clipboard nor the utterance is lost.
pub fn deliver_with_policy(hwnd: HWND, text: &str, policy: &InjectPolicy<'_>) -> InjectReport {
    if text.trim().is_empty() {
        return InjectReport::blocked("文本为空");
    }

    // One lock for the whole transaction: no other injection (or clipboard
    // write/copy from this process) can interleave while we sleep or paste.
    let _tx = clipboard_mutex();

    // Sample the foreground target exactly once; every guard below uses this
    // snapshot, eliminating the previous three-sample TOCTOU window.
    let Some(target) = sample_target() else {
        return InjectReport::blocked("没有前台窗口");
    };
    // Pasting into our own main window or its #32770 dialogs would overwrite
    // the transcript being reviewed. The monitor tab already shows the text.
    if target.own {
        return InjectReport::blocked("焦点在本工具自己的窗口上，已跳过上屏（文本见历史列表）");
    }
    if target.shell {
        return InjectReport::blocked(format!(
            "焦点在桌面/任务栏（{}），不盲投。请先点开目标输入框",
            target.class
        ));
    }
    // A borderless fullscreen app (game, video, presentation) must never get a
    // stray paste chord.
    if target.fullscreen {
        let app = target_label(&target);
        return InjectReport::blocked(format!(
            "焦点在全屏应用（{app}），已跳过上屏（文本见历史列表）"
        ));
    }
    if target.elevated {
        let app = target_label(&target);
        return InjectReport::blocked(format!(
            "目标窗口 {app} 为管理员权限（UIPI 拦截），已跳过上屏"
        ));
    }

    let should_enter = policy.auto_enter || app_listed(&target.exe, policy.enter_apps);
    let force_paste = app_listed(&target.exe, policy.paste_apps);
    let prefer_direct = !force_paste && app_listed(&target.exe, policy.direct_apps);

    let deliver_unicode = |reason: &str| -> InjectReport {
        if !target.still_foreground() {
            return InjectReport::blocked("前台窗口已变化，已取消上屏");
        }
        let (ok, dropped) = type_unicode(text);
        let mut note = reason.to_string();
        if dropped > 0 {
            if !note.is_empty() {
                note.push('；');
            }
            note.push_str(&format!("有 {dropped} 个字符被系统拒绝"));
        }
        if ok && should_enter && !press_enter() {
            if !note.is_empty() {
                note.push('；');
            }
            note.push_str("自动回车按键失败");
        }
        InjectReport {
            delivered: ok || dropped == 0,
            target_app: target_label(&target),
            chord: Chord::Unicode,
            restored: true,
            note,
        }
    };

    if prefer_direct {
        return deliver_unicode("");
    }

    // Snapshot EVERY original format before touching the clipboard. If even one
    // cannot be saved, fall back to direct Unicode typing instead of losing
    // either the clipboard or the utterance.
    let mut snapshot = match snapshot_clipboard(hwnd) {
        Ok(snapshot) => snapshot,
        Err(e) => {
            crate::win::log::warn(&format!("剪贴板无法完整备份，回退 Unicode 直输: {e}"));
            return deliver_unicode("剪贴板格式不支持备份，已改用直输");
        }
    };

    let our_seq = match write_text_internal(hwnd, text, Some(snapshot.seq)) {
        WriteOutcome::Written(seq) => seq,
        WriteOutcome::Changed => {
            return InjectReport::blocked("备份后剪贴板已被其他程序修改，已取消上屏");
        }
        WriteOutcome::OpenFailed => {
            // OpenClipboard failed (or alloc failed before opening): nothing
            // was overwritten. Do not claim we restored anything we didn't touch.
            return InjectReport::blocked(
                "写入剪贴板失败：无法打开剪贴板（被其他程序占用），原内容未被修改",
            );
        }
        WriteOutcome::WriteFailed => {
            // We may have emptied the clipboard before SetClipboardData failed.
            // Best-effort restore before reporting, and report real restore state.
            let outcome = restore_snapshot(hwnd, &mut snapshot, None);
            return blocked_after_write("写入剪贴板失败（可能被其他程序占用）".into(), outcome);
        }
    };

    sleep(Duration::from_millis(policy.paste_delay_ms.max(10)));
    // Re-check foreground focus right before pressing the paste chord so a
    // window switch during paste_delay_ms never receives stray text.
    if !target.still_foreground() {
        let outcome = restore_snapshot(hwnd, &mut snapshot, Some(our_seq));
        return blocked_after_write("前台窗口已变化，已取消上屏".into(), outcome);
    }

    let chord = chord_for(&target.exe, policy.ctrl_shift_v_apps);
    if !press_chord(chord) {
        // Put the original back before reporting, so a failed paste does not
        // also cost the user their clipboard.
        let outcome = restore_snapshot(hwnd, &mut snapshot, Some(our_seq));
        return blocked_after_write("按键注入失败（SendInput 被拒绝）".into(), outcome);
    }

    sleep(Duration::from_millis(policy.restore_delay_ms.max(20)));
    let mut note = String::new();
    if should_enter && !press_enter() {
        note.push_str("自动回车按键失败；");
    }
    let outcome = restore_snapshot(hwnd, &mut snapshot, Some(our_seq));
    let restored = outcome.restored();
    match &outcome {
        RestoreOutcome::Restored => {}
        RestoreOutcome::Changed => note.push_str("剪贴板已被其他程序修改，未覆盖还原"),
        RestoreOutcome::Failed(e) => note.push_str(&format!("还原剪贴板失败：{e}")),
    }

    InjectReport {
        delivered: true,
        target_app: target_label(&target),
        chord,
        restored,
        note,
    }
}

/// Legacy helper retained for the read-only view type: puts displaced text back.
/// The delivery transaction itself uses `restore_snapshot` so every format and
/// the sequence number are handled together.
#[cfg_attr(not(test), allow(dead_code))]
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

// ---------------------------------------------------------------- image paste

/// Behavior when an image arrives via TCP `0x0E` or HTTP `POST /api/v1/image`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImagePasteMode {
    Auto,
    ClipboardOnly,
    AlwaysPaste,
}

impl ImagePasteMode {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "clipboard_only" => ImagePasteMode::ClipboardOnly,
            "always_paste" => ImagePasteMode::AlwaysPaste,
            _ => ImagePasteMode::Auto,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ImagePasteMode::Auto => "auto",
            ImagePasteMode::ClipboardOnly => "clipboard_only",
            ImagePasteMode::AlwaysPaste => "always_paste",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ImageInjectReport {
    pub ok: bool,
    pub clipboard: bool,
    pub pasted: bool,
    pub width: u32,
    pub height: u32,
    pub target_app: String,
    pub summary: String,
    pub err: String,
}

/// Writes a 24-bit BGR bottom-up `CF_DIB` buffer to the system clipboard and
/// intentionally does NOT restore the previous contents.
pub fn write_cf_dib(hwnd: HWND, dib_bytes: &[u8]) -> Result<(), String> {
    if dib_bytes.len() < 40 {
        return Err("CF_DIB 数据无效".into());
    }
    let _tx = clipboard_mutex();
    let Some(mut mem) = GlobalMem::alloc(dib_bytes) else {
        return Err("分配 CF_DIB 剪贴板内存失败".into());
    };
    if !clipboard_open(hwnd) {
        return Err("无法打开剪贴板（可能被其他程序占用）".into());
    }
    let ok = unsafe {
        let emptied = EmptyClipboard().is_ok();
        let set = emptied && SetClipboardData(CF_DIB, HANDLE(mem.raw().0)).is_ok();
        if set {
            mem.disarm();
        }
        let _ = CloseClipboard();
        set
    };
    if ok {
        Ok(())
    } else {
        Err("写入 CF_DIB 剪贴板失败".into())
    }
}

// Raw Win32 / COM declarations for caret & UI Automation focus detection
// (keeps Cargo.toml free of extra features or crates).
#[repr(C)]
struct GuiThreadInfo {
    cb_size: u32,
    flags: u32,
    hwnd_active: isize,
    hwnd_focus: isize,
    hwnd_capture: isize,
    hwnd_menu_owner: isize,
    hwnd_move_size: isize,
    hwnd_caret: isize,
    rc_caret: RECT,
}

const GUI_CARETBLINKING: u32 = 0x0000_0001;

#[link(name = "user32")]
extern "system" {
    fn GetGUIThreadInfo(id_thread: u32, pgui: *mut GuiThreadInfo) -> i32;
}

#[repr(C)]
#[derive(Clone, Copy)]
struct ComGuid {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [u8; 8],
}

const CLSID_CUI_AUTOMATION: ComGuid = ComGuid {
    data1: 0xFF48_DBA4,
    data2: 0x60EF,
    data3: 0x4201,
    data4: [0xAA, 0x87, 0x54, 0x10, 0x3E, 0xEF, 0x59, 0x4E],
};

const IID_IUI_AUTOMATION: ComGuid = ComGuid {
    data1: 0x30CB_E57D,
    data2: 0xD9D0,
    data3: 0x452A,
    data4: [0xAB, 0x13, 0x7A, 0xC5, 0xAC, 0x48, 0x25, 0xEE],
};

const CLSCTX_INPROC_SERVER: u32 = 1;
const COINIT_APARTMENTTHREADED: u32 = 0x2;
const UIA_EDIT_CONTROL_TYPE_ID: i32 = 50004;
const UIA_DOCUMENT_CONTROL_TYPE_ID: i32 = 50030;
const UIA_COMBOBOX_CONTROL_TYPE_ID: i32 = 50003;
const UIA_VALUE_PATTERN_ID: i32 = 10002;
const UIA_TEXT_PATTERN_ID: i32 = 10014;

#[link(name = "ole32")]
extern "system" {
    fn CoInitializeEx(pv_reserved: *mut std::ffi::c_void, dw_co_init: u32) -> i32;
    fn CoUninitialize();
    fn CoCreateInstance(
        rclsid: *const ComGuid,
        p_unk_outer: *mut std::ffi::c_void,
        dw_cls_context: u32,
        riid: *const ComGuid,
        ppv: *mut *mut std::ffi::c_void,
    ) -> i32;
}

struct ComPtr(*mut std::ffi::c_void);

impl Drop for ComPtr {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let vtbl = *(self.0 as *const *const usize);
                let release: unsafe extern "system" fn(*mut std::ffi::c_void) -> u32 =
                    std::mem::transmute(*vtbl.add(2));
                let _ = release(self.0);
            }
        }
    }
}

struct CoInitGuard(bool);

impl Drop for CoInitGuard {
    fn drop(&mut self) {
        if self.0 {
            unsafe {
                CoUninitialize();
            }
        }
    }
}

fn has_gui_caret(hwnd: HWND) -> bool {
    let tid = unsafe { GetWindowThreadProcessId(hwnd, None) };
    if tid == 0 {
        return false;
    }
    let mut info = GuiThreadInfo {
        cb_size: std::mem::size_of::<GuiThreadInfo>() as u32,
        flags: 0,
        hwnd_active: 0,
        hwnd_focus: 0,
        hwnd_capture: 0,
        hwnd_menu_owner: 0,
        hwnd_move_size: 0,
        hwnd_caret: 0,
        rc_caret: RECT::default(),
    };
    let ok = unsafe { GetGUIThreadInfo(tid, &mut info) };
    ok != 0 && (info.hwnd_caret != 0 || (info.flags & GUI_CARETBLINKING) != 0)
}

/// Checks via Windows UI Automation whether the focused control is an editable
/// text input element (`Edit`, `Document`, `ComboBox`, or writable `ValuePattern`
/// / `TextPattern`). Fails closed (`false`) if COM/UIA is unavailable.
fn has_uia_editable_focus() -> bool {
    unsafe {
        let hr_init = CoInitializeEx(std::ptr::null_mut(), COINIT_APARTMENTTHREADED);
        // S_OK (0) or S_FALSE (1) require matching CoUninitialize; RPC_E_CHANGED_MODE
        // (0x80010106) means the thread is already MTA and must NOT uninitialize.
        let _co_guard = CoInitGuard(hr_init == 0 || hr_init == 1);

        let mut uia_raw: *mut std::ffi::c_void = std::ptr::null_mut();
        let hr = CoCreateInstance(
            &CLSID_CUI_AUTOMATION,
            std::ptr::null_mut(),
            CLSCTX_INPROC_SERVER,
            &IID_IUI_AUTOMATION,
            &mut uia_raw,
        );
        if hr < 0 || uia_raw.is_null() {
            return false;
        }
        let uia = ComPtr(uia_raw);

        // IUIAutomation::GetFocusedElement (vtable slot 8)
        let uia_vtbl = *(uia.0 as *const *const usize);
        let get_focused: unsafe extern "system" fn(
            *mut std::ffi::c_void,
            *mut *mut std::ffi::c_void,
        ) -> i32 = std::mem::transmute(*uia_vtbl.add(8));
        let mut elem_raw: *mut std::ffi::c_void = std::ptr::null_mut();
        if get_focused(uia.0, &mut elem_raw) < 0 || elem_raw.is_null() {
            return false;
        }
        let elem = ComPtr(elem_raw);

        // IUIAutomationElement::get_CurrentControlType (vtable slot 21)
        let elem_vtbl = *(elem.0 as *const *const usize);
        let get_ctrl_type: unsafe extern "system" fn(*mut std::ffi::c_void, *mut i32) -> i32 =
            std::mem::transmute(*elem_vtbl.add(21));
        let mut ctrl_type: i32 = 0;
        if get_ctrl_type(elem.0, &mut ctrl_type) < 0 {
            return false;
        }

        // IUIAutomationElement::GetCurrentPattern (vtable slot 16)
        let get_pattern: unsafe extern "system" fn(
            *mut std::ffi::c_void,
            i32,
            *mut *mut std::ffi::c_void,
        ) -> i32 = std::mem::transmute(*elem_vtbl.add(16));

        // Prefer checking writable ValuePattern first.
        let mut val_raw: *mut std::ffi::c_void = std::ptr::null_mut();
        if get_pattern(elem.0, UIA_VALUE_PATTERN_ID, &mut val_raw) >= 0 && !val_raw.is_null() {
            let val_pat = ComPtr(val_raw);
            let vp_vtbl = *(val_pat.0 as *const *const usize);
            // IUIAutomationValuePattern::get_CurrentIsReadOnly (vtable slot 5)
            let is_readonly: unsafe extern "system" fn(*mut std::ffi::c_void, *mut i16) -> i32 =
                std::mem::transmute(*vp_vtbl.add(5));
            let mut ro: i16 = 0;
            if is_readonly(val_pat.0, &mut ro) >= 0 {
                if ro != 0 {
                    return false;
                }
                if matches!(
                    ctrl_type,
                    UIA_EDIT_CONTROL_TYPE_ID
                        | UIA_DOCUMENT_CONTROL_TYPE_ID
                        | UIA_COMBOBOX_CONTROL_TYPE_ID
                ) {
                    return true;
                }
                return true;
            }
        }

        if matches!(ctrl_type, UIA_EDIT_CONTROL_TYPE_ID | UIA_DOCUMENT_CONTROL_TYPE_ID) {
            let mut text_raw: *mut std::ffi::c_void = std::ptr::null_mut();
            if get_pattern(elem.0, UIA_TEXT_PATTERN_ID, &mut text_raw) >= 0 && !text_raw.is_null() {
                let _text_pat = ComPtr(text_raw);
                return true;
            }
            return true;
        }
        false
    }
}

/// Returns true when the sampled foreground window appears to have an editable
/// text input focus (either a classic Win32 caret or a UIA editable control).
pub fn is_editable_focus(hwnd: isize) -> bool {
    let h = HWND(hwnd as *mut std::ffi::c_void);
    if has_gui_caret(h) {
        return true;
    }
    has_uia_editable_focus()
}

/// Decodes an incoming image into `CF_DIB`, writes it to the system clipboard
/// (never restoring the old clipboard), and optionally sends `Ctrl+V` when
/// foreground guards and `ImagePasteMode` allow it.
pub fn inject_image(
    bytes: &[u8],
    mode: ImagePasteMode,
    auto_inject: bool,
    paste_delay_ms: u64,
) -> ImageInjectReport {
    let dib = match crate::win::image::decode_to_cf_dib(bytes) {
        Ok(d) => d,
        Err(err) => {
            return ImageInjectReport {
                ok: false,
                clipboard: false,
                pasted: false,
                width: 0,
                height: 0,
                target_app: String::new(),
                summary: format!("图片解码失败: {err}"),
                err,
            };
        }
    };

    if let Err(err) = write_cf_dib(HWND::default(), &dib.dib_bytes) {
        return ImageInjectReport {
            ok: false,
            clipboard: false,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: String::new(),
            summary: format!("图片写入剪贴板失败: {err}"),
            err,
        };
    }

    let stored_summary = "图片已存入剪贴板".to_string();
    if mode == ImagePasteMode::ClipboardOnly || !auto_inject {
        return ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: String::new(),
            summary: stored_summary,
            err: String::new(),
        };
    }

    let Some(target) = sample_target() else {
        return ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: String::new(),
            summary: stored_summary,
            err: String::new(),
        };
    };
    if target.own || target.shell || target.fullscreen || target.elevated {
        return ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: target_label(&target),
            summary: stored_summary,
            err: String::new(),
        };
    }

    if mode == ImagePasteMode::Auto && !is_editable_focus(target.hwnd) {
        return ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: target_label(&target),
            summary: stored_summary,
            err: String::new(),
        };
    }

    sleep(Duration::from_millis(paste_delay_ms.max(10)));
    if !target.still_foreground() {
        return ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: target_label(&target),
            summary: stored_summary,
            err: String::new(),
        };
    }

    let app = target_label(&target);
    let pasted = press_chord(Chord::CtrlV);
    if pasted {
        ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: true,
            width: dib.width,
            height: dib.height,
            summary: format!("已粘贴图片 → {app}"),
            target_app: app,
            err: String::new(),
        }
    } else {
        ImageInjectReport {
            ok: true,
            clipboard: true,
            pasted: false,
            width: dib.width,
            height: dib.height,
            target_app: app,
            summary: stored_summary,
            err: String::new(),
        }
    }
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
    fn own_process_dialogs_are_excluded_but_test_windows_are_not() {
        let me = std::process::id();
        assert!(is_own_window_pid_class(
            me,
            crate::ui::main_window::CLASS_NAME
        ));
        assert!(is_own_window_pid_class(me, "#32770"));
        assert!(!is_own_window_pid_class(me, "AgentDeckInjectTestWindow"));
        assert!(!is_own_window_pid_class(me + 1, "#32770"));
        assert!(!is_own_window_pid_class(0, "#32770"));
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
    fn summary_mentions_the_reason_when_restore_was_skipped() {
        let r = InjectReport {
            delivered: true,
            target_app: "chrome.exe".into(),
            chord: Chord::CtrlV,
            restored: false,
            note: "剪贴板已被其他程序修改，未覆盖还原".into(),
        };
        let s = r.summary();
        assert!(s.contains("剪贴板未还原"));
        assert!(s.contains("其他程序修改"));
    }

    #[test]
    fn clipboard_format_classification_keeps_text_files_dib_and_copyable_gdi() {
        for f in [
            CF_TEXT,
            CF_OEMTEXT,
            CF_UNICODETEXT,
            CF_HDROP,
            CF_DIB,
            CF_DIBV5,
            CF_LOCALE,
            0xC000, // registered format, conventionally HGLOBAL
            "PNG".len() as u32 + 0xC000,
        ] {
            assert_eq!(format_kind(f), FormatKind::HGlobal, "format {f}");
        }
        assert_eq!(format_kind(CF_BITMAP), FormatKind::Bitmap);
        assert_eq!(format_kind(CF_ENHMETAFILE), FormatKind::EnhMetaFile);
    }

    #[test]
    fn formats_we_cannot_copy_are_refused_before_overwrite() {
        for f in [
            CF_METAFILEPICT,
            CF_PALETTE,
            0x80, // CF_OWNERDISPLAY
            0x82,
            0x200,
            0x2FF,
            0x300,
            0x3FF,
            99, // unknown below the registered range
        ] {
            assert_eq!(
                format_kind(f),
                FormatKind::Unsupported,
                "format {f} must abort instead of clobbering"
            );
        }
    }

    #[test]
    fn global_mem_copies_bytes_and_frees_on_drop() {
        let original = [0x11u8, 0x22, 0x33, 0x44, 0x55];
        let mut mem = GlobalMem::alloc(&original).expect("GlobalAlloc");
        unsafe {
            let ptr = GlobalLock(mem.raw());
            assert!(!ptr.is_null());
            let copied = std::slice::from_raw_parts(ptr as *const u8, original.len());
            assert_eq!(copied, &original);
            let _ = GlobalUnlock(mem.raw());
        }
        // Disarm + drop simulates ownership transfer: no double free.
        mem.disarm();
        drop(mem);
    }

    #[test]
    fn failed_or_changed_restore_reports_not_restored() {
        let r = blocked_after_write(
            "按键注入失败（SendInput 被拒绝）".into(),
            RestoreOutcome::Changed,
        );
        assert!(!r.delivered);
        assert!(!r.restored);
        assert!(r.note.contains("未能还原原内容"));

        let r = blocked_after_write(
            "前台窗口已变化，已取消上屏".into(),
            RestoreOutcome::Failed("无法打开剪贴板".into()),
        );
        assert!(!r.restored);
        assert!(r.note.contains("无法打开剪贴板"));

        let r = blocked_after_write(
            "按键注入失败（SendInput 被拒绝）".into(),
            RestoreOutcome::Restored,
        );
        assert!(r.restored);
    }

    #[test]
    #[ignore = "touches the real clipboard; run manually on an interactive desktop"]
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
    #[ignore = "touches the real clipboard; run manually on an interactive desktop"]
    fn restoring_non_text_does_not_clobber_it() {
        let _guard = clipboard_lock();
        let hwnd = HWND::default();
        let original = read_text(hwnd);
        if !write_text(hwnd, "ours") {
            return;
        }
        // A non-text view must report "not restored" and leave our text.
        assert!(!restore(hwnd, &Backup::NonText));
        assert_eq!(read_text(hwnd), Backup::Text("ours".into()));
        let _ = restore(hwnd, &original);
    }

    #[test]
    fn short_summary_condenses_delivery_and_block_reasons() {
        let ok = InjectReport {
            delivered: true,
            target_app: "Antigravity.exe".into(),
            chord: Chord::CtrlV,
            restored: true,
            note: String::new(),
        };
        assert_eq!(ok.short_summary(), "已上屏 → Antigravity.exe");

        let kept = InjectReport {
            delivered: true,
            target_app: "Antigravity.exe".into(),
            chord: Chord::CtrlV,
            restored: false,
            note: "剪贴板已被其他程序修改，未覆盖还原".into(),
        };
        assert_eq!(
            kept.short_summary(),
            "已上屏 → Antigravity.exe · 剪贴板已保留"
        );

        assert_eq!(
            InjectReport::blocked("焦点在本工具自己的窗口上，已跳过上屏").short_summary(),
            "前台已拦截 · 本工具窗口"
        );
        assert_eq!(
            InjectReport::blocked("焦点在桌面/任务栏（Progman），不盲投").short_summary(),
            "前台已拦截 · 桌面/任务栏"
        );
        assert_eq!(
            InjectReport::blocked("焦点在全屏应用（game.exe），已跳过上屏").short_summary(),
            "前台已拦截 · 全屏应用"
        );
        assert_eq!(
            InjectReport::blocked("目标窗口 cmd.exe 为管理员权限（UIPI 拦截），已跳过上屏")
                .short_summary(),
            "前台已拦截 · 管理员窗口"
        );
    }
}
