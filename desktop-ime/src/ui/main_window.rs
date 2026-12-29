//! Single-window Win32 UI: status bar, three tabs, all controls.
//!
//! The window procedure never blocks. Anything slow (ASR, model start, export)
//! runs on a worker thread that mutates `AppState` and then posts `WM_APP`, so
//! the message loop stays responsive while a 2 GB model loads.

use std::collections::VecDeque;
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use windows::core::PCWSTR;
use windows::Win32::Foundation::{COLORREF, HINSTANCE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, CreateFontW, CreatePen, CreateSolidBrush, DeleteDC,
    DeleteObject, FillRect, GetPixel, GetStockObject, InvalidateRect, RedrawWindow, RoundRect,
    SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HBRUSH, HFONT, PS_SOLID,
    RDW_ALLCHILDREN, RDW_ERASE, RDW_INVALIDATE, RDW_UPDATENOW, WHITE_BRUSH,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{
    InitCommonControlsEx, LVCFMT_LEFT, LVCF_FMT, LVCF_TEXT, LVCF_WIDTH, LVCOLUMNW, LVCOLUMNW_MASK,
    LVIF_PARAM, LVIF_STATE, LVIF_TEXT, LVIS_SELECTED, LVITEMW, LVM_DELETEALLITEMS,
    LVM_INSERTCOLUMNW, LVM_INSERTITEMW, LVM_SETCOLUMNWIDTH, LVM_SETEXTENDEDLISTVIEWSTYLE,
    LVM_SETITEMTEXTW, LVN_ITEMCHANGED, LVS_EX_DOUBLEBUFFER, LVS_EX_FULLROWSELECT, LVS_REPORT,
    LVS_SHOWSELALWAYS, NMHDR, NMLISTVIEW, TCIF_TEXT, TCITEMW, TCM_ADJUSTRECT, TCM_GETCURSEL,
    TCM_INSERTITEMW, TCM_SETCURSEL, TCN_SELCHANGE, TOOLTIPS_CLASSW, TTF_IDISHWND, TTF_SUBCLASS,
    TTM_ADDTOOLW, TTM_SETMAXTIPWIDTH, TTM_UPDATETIPTEXTW, TTS_ALWAYSTIP, TTS_NOPREFIX,
    TTTOOLINFOW, WC_LISTVIEWW, WC_TABCONTROLW,
};
use windows::Win32::UI::HiDpi::{
    GetDpiForSystem, SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows::Win32::UI::WindowsAndMessaging::{
    CallWindowProcW, CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW,
    GetClientRect, GetDlgCtrlID, GetDlgItem, GetMessageW, GetParent, GetSystemMetrics,
    GetWindowLongPtrW, GetWindowRect, GetWindowTextW, IsIconic, IsWindowVisible, KillTimer,
    LoadCursorW, LoadIconW, LoadImageW, MoveWindow, PostMessageW, PostQuitMessage,
    RegisterClassExW, SendMessageW, SetForegroundWindow, SetTimer, SetWindowLongPtrW, SetWindowPos,
    SetWindowTextW, ShowWindow, TranslateMessage, BM_GETCHECK, BM_SETCHECK, BN_CLICKED,
    BS_AUTOCHECKBOX, BS_PUSHBUTTON, CBN_SELCHANGE, CBS_DROPDOWNLIST, CB_ADDSTRING, CB_GETCURSEL,
    CB_RESETCONTENT, CB_SETCURSEL, CREATESTRUCTW, CS_HREDRAW, CS_VREDRAW, CW_USEDEFAULT,
    ES_AUTOVSCROLL, ES_MULTILINE, ES_WANTRETURN, GWLP_USERDATA, GWLP_WNDPROC, HCURSOR, HICON,
    HMENU, HWND_BOTTOM, IDC_ARROW, IMAGE_ICON, LR_DEFAULTCOLOR, MINMAXINFO, MSG, SM_CXICON,
    SM_CXSMICON, SM_CYICON, SM_CYSMICON, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SWP_NOZORDER,
    SW_HIDE, SW_RESTORE, SW_SHOW, SW_SHOWNORMAL, WINDOW_EX_STYLE, WINDOW_STYLE, WM_CLOSE,
    WM_COMMAND, WM_CREATE, WM_CTLCOLORSTATIC, WM_DESTROY, WM_DISPLAYCHANGE, WM_DPICHANGED,
    WM_ERASEBKGND, WM_GETMINMAXINFO, WM_NCDESTROY, WM_NOTIFY, WM_PAINT, WM_SETFONT, WM_SETREDRAW,
    WM_SIZE, WM_TIMER, WNDCLASSEXW, WNDPROC, WS_BORDER, WS_CHILD, WS_CLIPCHILDREN, WS_CLIPSIBLINGS,
    WS_EX_CLIENTEDGE, WS_OVERLAPPEDWINDOW, WS_POPUP, WS_VISIBLE, WS_VSCROLL,
};

use crate::correct;
use crate::engine::{self, EngineManager};
use crate::state::{AppState, Notify, MSG_NOTIFY, MSG_RELAYOUT};
use crate::ui::layout::{id, param_grid_columns, Rect, HISTORY_COLUMNS, TAB_TITLES};
use crate::win::{from_wide, pcwstr, wide};

pub const CLASS_NAME: &str = "AgentDeckIMEWindow";
pub const WINDOW_TITLE: &str = "AgentDeck";
const METER_CLASS: &str = "AgentDeckIMEMeter";

const BASE_W: i32 = 512;
const BASE_H_COLLAPSED: i32 = 232;
const BASE_H_EXPANDED: i32 = 548;
const BASE_H_TAB: i32 = 554;
const MARGIN: i32 = 12;
const ROW: i32 = 26;
const GAP: i32 = 9;
const TIMER_ID: usize = 1;
const TIMER_MS: u32 = 700;
const WM_CTLCOLORBTN_MSG: u32 = 0x0135;
const WM_PRINTCLIENT_MSG: u32 = 0x0318;
const BS_GROUPBOX_STYLE: u32 = 0x0000_0007;
const ES_PASSWORD_STYLE: u32 = 0x0020;

static ORIG_GROUPBOX_PROC: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);

/// Subclass procedure for `BS_GROUPBOX` controls on Tab 4.
///
/// Because every control uses `WS_CLIPSIBLINGS` to avoid flicker, the tab
/// control behind a groupbox clips out the groupbox rectangle during paint,
/// and Win32's default groupbox does not fill its own interior — leaving stale
/// pixels from previously visible tabs. Painting the groupbox interior with
/// the sampled tab pane brush makes every tab switch spotless.
unsafe extern "system" fn groupbox_wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    let fill_with_tab_bg = |hdc: windows::Win32::Graphics::Gdi::HDC| -> bool {
        let Ok(parent) = GetParent(hwnd) else {
            return false;
        };
        let raw = GetWindowLongPtrW(parent, GWLP_USERDATA) as *const Ui;
        if raw.is_null() {
            return false;
        }
        let brush = (*raw).tab_bg_brush;
        if brush.0.is_null() {
            return false;
        }
        let mut rc = RECT::default();
        if GetClientRect(hwnd, &mut rc).is_ok() {
            FillRect(hdc, &rc, brush);
            return true;
        }
        false
    };

    if msg == WM_ERASEBKGND {
        let hdc = windows::Win32::Graphics::Gdi::HDC(wparam.0 as *mut std::ffi::c_void);
        if fill_with_tab_bg(hdc) {
            return LRESULT(1);
        }
    } else if msg == WM_PRINTCLIENT_MSG {
        let hdc = windows::Win32::Graphics::Gdi::HDC(wparam.0 as *mut std::ffi::c_void);
        let _ = fill_with_tab_bg(hdc);
    }

    let orig = ORIG_GROUPBOX_PROC.load(Ordering::Relaxed);
    if orig != 0 {
        let proc_fn: WNDPROC = std::mem::transmute(orig);
        CallWindowProcW(proc_fn, hwnd, msg, wparam, lparam)
    } else {
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
}

/// Single-line vertical-center + ellipsis styles for STATIC controls so long
/// text never wraps behind adjacent controls.
const SS_CENTERIMAGE_STYLE: u32 = 0x0200;
const SS_ENDELLIPSIS_STYLE: u32 = 0x4000;
const SS_NOTIFY_STYLE: u32 = 0x0100;
const SINGLE_LINE_STATIC: u32 = SS_CENTERIMAGE_STYLE | SS_ENDELLIPSIS_STYLE | SS_NOTIFY_STYLE;

fn short_model_name(name: &str) -> &str {
    let s = name.strip_prefix("ggml-").unwrap_or(name);
    s.strip_suffix(".bin").unwrap_or(s)
}
/// Posted by background workers after they queue a [`Completion`]. It carries
/// no pointers: the UI thread drains the queue and only accepts entries whose
/// target handle equals its own window.
const MSG_UI_DONE: u32 = 0x8000 + 3;
const VRAM_POLL_INTERVAL: Duration = Duration::from_secs(5);
const LAN_POLL_INTERVAL: Duration = Duration::from_secs(15);

pub struct Ui {
    pub state: Arc<AppState>,
    pub hwnd: HWND,
    pub font: HFONT,
    pub font_bold: HFONT,
    pub dpi: u32,
    pub tab: usize,
    pub history_expanded: bool,
    pub history_count: usize,
    pub tab_controls: [Vec<HWND>; 4],
    pub tab_bg_color: COLORREF,
    pub tab_bg_brush: HBRUSH,
    pub models: Vec<engine::ModelInfo>,
    pub tray: Option<crate::win::tray::Tray>,
    pub mic: Option<crate::win::mic::MicCapture>,
    pub overlay: Option<super::overlay::Overlay>,
    pub mini: Option<super::mini_window::MiniWindow>,
    tooltip: HWND,
    tip_status: String,
    tip_devices: String,
    tip_last: String,
    cached_status: String,
    cached_devices: String,
    cached_last: String,
    cached_inject_btn: String,
    cached_enter_btn: String,
    cached_hist_btn: String,
    /// Cached slow probes. They are refreshed on worker threads; the UI only
    /// ever reads these fields.
    lan_ip: String,
    lan_inflight: bool,
    lan_polled: Option<Instant>,
    vram: Option<(u64, u64, String)>,
    vram_inflight: bool,
    vram_polled: Option<Instant>,
    /// Indices into `Config::presets` for the rows shown in the preset combo
    /// (`note:` pseudo-presets are excluded from the dropdown).
    preset_indices: Vec<usize>,
}

#[derive(Clone, Copy, PartialEq)]
struct MeterState {
    level: f32,
    mode: MeterMode,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum MeterMode {
    Idle,
    Recording,
    Processing,
}

unsafe extern "system" fn meter_wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_NCDESTROY => {
            let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut MeterState;
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            if !raw.is_null() {
                drop(Box::from_raw(raw));
            }
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_ERASEBKGND => LRESULT(1),
        WM_PAINT => {
            use windows::Win32::Graphics::Gdi::{BeginPaint, EndPaint, FillRect, PAINTSTRUCT};
            let mut ps = PAINTSTRUCT::default();
            let hdc = BeginPaint(hwnd, &mut ps);
            let mut rc = RECT::default();
            let _ = GetClientRect(hwnd, &mut rc);
            let white = windows::Win32::Graphics::Gdi::HBRUSH(GetStockObject(WHITE_BRUSH).0);
            let _ = FillRect(hdc, &rc, white);

            let h = (rc.bottom - rc.top).max(1);
            let radius = h;
            let track_brush = CreateSolidBrush(COLORREF(0x00EE_E9E6));
            let track_pen = CreatePen(PS_SOLID, 1, COLORREF(0x00E1_D9D3));
            let old_brush = SelectObject(hdc, track_brush);
            let old_pen = SelectObject(hdc, track_pen);
            let _ = RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, radius, radius);
            SelectObject(hdc, old_pen);
            SelectObject(hdc, old_brush);
            let _ = DeleteObject(track_pen);
            let _ = DeleteObject(track_brush);

            let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *const MeterState;
            if !raw.is_null() {
                let st = *raw;
                let (fill_frac, color) = match st.mode {
                    MeterMode::Idle => (0.0, COLORREF(0)),
                    MeterMode::Recording => {
                        let c = if st.level > 0.72 {
                            COLORREF(0x0026_8BEE) // warm amber peak highlight
                        } else {
                            COLORREF(0x005D_B32F) // vibrant emerald green
                        };
                        (st.level.sqrt().clamp(0.06, 1.0), c)
                    }
                    MeterMode::Processing => (0.38, COLORREF(0x0040_A6E9)),
                };
                if fill_frac > 0.0 {
                    let inner_w = (rc.right - rc.left - 2).max(1);
                    let fw = ((inner_w as f32 * fill_frac).round() as i32)
                        .clamp(h.min(inner_w), inner_w);
                    let fill_brush = CreateSolidBrush(color);
                    let null_pen = GetStockObject(windows::Win32::Graphics::Gdi::NULL_PEN);
                    let ob = SelectObject(hdc, fill_brush);
                    let op = SelectObject(hdc, null_pen);
                    let _ = RoundRect(
                        hdc,
                        rc.left + 1,
                        rc.top + 1,
                        rc.left + 1 + fw + 1,
                        rc.bottom,
                        radius,
                        radius,
                    );
                    SelectObject(hdc, op);
                    SelectObject(hdc, ob);
                    let _ = DeleteObject(fill_brush);
                }
            }
            let _ = EndPaint(hwnd, &ps);
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

fn ensure_meter_class() {
    static REG: std::sync::Once = std::sync::Once::new();
    REG.call_once(|| unsafe {
        let name = wide(METER_CLASS);
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(meter_wndproc),
            hInstance: hinst.into(),
            lpszClassName: pcwstr(&name),
            ..Default::default()
        };
        RegisterClassExW(&wc);
    });
}

fn update_meter(meter: HWND, level: f32, mode: MeterMode) {
    let raw = unsafe { GetWindowLongPtrW(meter, GWLP_USERDATA) } as *mut MeterState;
    if raw.is_null() {
        return;
    }
    let next = MeterState {
        level: level.clamp(0.0, 1.0),
        mode,
    };
    let prev = unsafe { *raw };
    if prev != next {
        unsafe {
            *raw = next;
            let _ = InvalidateRect(meter, None, false);
        }
    }
}

/// Owned result of a blocking job. Deliberately contains no pointers and no
/// `Ui`/`AppState` borrows: the worker drops its `Arc` clones when it exits.
enum Completion {
    Lan(String),
    Vram(Option<(u64, u64, String)>),
    Export(Result<crate::store::ExportReport, String>),
    ModelImported(Result<std::path::PathBuf, String>),
    EngineStopped(Result<(), String>),
}

fn completions() -> &'static Mutex<VecDeque<(usize, Completion)>> {
    static QUEUE: OnceLock<Mutex<VecDeque<(usize, Completion)>>> = OnceLock::new();
    QUEUE.get_or_init(|| Mutex::new(VecDeque::new()))
}

/// Queues a finished background job and nudges the UI thread. Safe from any
/// thread; `target` is the numeric window handle, never dereferenced here.
fn push_completion(target: usize, completion: Completion) {
    if target == 0 {
        return;
    }
    let mut queue = completions().lock().unwrap_or_else(|e| e.into_inner());
    queue.push_back((target, completion));
    let posted = unsafe {
        PostMessageW(
            HWND(target as *mut std::ffi::c_void),
            MSG_UI_DONE,
            WPARAM(0),
            LPARAM(0),
        )
        .is_ok()
    };
    if !posted {
        // The window is already gone. Do not leave an entry for a handle that
        // Windows may later hand to an unrelated window.
        queue.pop_back();
    }
}

/// Drops queued results addressed to a window that no longer exists.
fn purge_completions(target: usize) {
    completions()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|(t, _)| *t != target);
}

impl Ui {
    fn child(&self, ctrl: i32) -> Option<HWND> {
        unsafe { GetDlgItem(self.hwnd, ctrl).ok() }
    }

    fn set_text(&self, ctrl: i32, text: &str) {
        if let Some(h) = self.child(ctrl) {
            let w = wide(text);
            unsafe {
                let _ = SetWindowTextW(h, pcwstr(&w));
            }
        }
    }

    fn text(&self, ctrl: i32) -> String {
        let Some(h) = self.child(ctrl) else {
            return String::new();
        };
        let mut buf = vec![0u16; 8192];
        let n = unsafe { GetWindowTextW(h, &mut buf) };
        from_wide(&buf[..n.max(0) as usize])
    }

    fn combo_index(&self, ctrl: i32) -> i32 {
        match self.child(ctrl) {
            Some(h) => unsafe { SendMessageW(h, CB_GETCURSEL, WPARAM(0), LPARAM(0)).0 as i32 },
            None => -1,
        }
    }

    fn combo_set(&self, ctrl: i32, index: usize) {
        if let Some(h) = self.child(ctrl) {
            unsafe {
                SendMessageW(h, CB_SETCURSEL, WPARAM(index), LPARAM(0));
            }
        }
    }

    fn checked(&self, ctrl: i32) -> bool {
        match self.child(ctrl) {
            Some(h) => unsafe { SendMessageW(h, BM_GETCHECK, WPARAM(0), LPARAM(0)).0 != 0 },
            None => false,
        }
    }

    fn set_checked(&self, ctrl: i32, on: bool) {
        if let Some(h) = self.child(ctrl) {
            unsafe {
                SendMessageW(h, BM_SETCHECK, WPARAM(if on { 1 } else { 0 }), LPARAM(0));
            }
        }
    }
}

// ---------------------------------------------------------------- startup

pub fn set_dpi_aware() {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
}

pub fn init_common_controls() {
    use windows::Win32::UI::Controls::{
        ICC_LISTVIEW_CLASSES, ICC_PROGRESS_CLASS, ICC_STANDARD_CLASSES, ICC_TAB_CLASSES,
        INITCOMMONCONTROLSEX,
    };
    let icc = INITCOMMONCONTROLSEX {
        dwSize: std::mem::size_of::<INITCOMMONCONTROLSEX>() as u32,
        dwICC: ICC_LISTVIEW_CLASSES
            | ICC_STANDARD_CLASSES
            | ICC_TAB_CLASSES
            | ICC_PROGRESS_CLASS,
    };
    unsafe {
        let _ = InitCommonControlsEx(&icc);
    }
}

fn load_app_icon(cx: i32, cy: i32) -> HICON {
    unsafe {
        let hinst = GetModuleHandleW(None).unwrap_or_default();
        if let Ok(handle) = LoadImageW(
            hinst,
            PCWSTR(1 as *const u16),
            IMAGE_ICON,
            cx,
            cy,
            LR_DEFAULTCOLOR,
        ) {
            if !handle.is_invalid() {
                return HICON(handle.0);
            }
        }
        LoadIconW(
            None,
            windows::Win32::UI::WindowsAndMessaging::IDI_APPLICATION,
        )
        .unwrap_or_default()
    }
}

fn app_icon() -> HICON {
    let cx = unsafe { GetSystemMetrics(SM_CXICON) }.max(32);
    let cy = unsafe { GetSystemMetrics(SM_CYICON) }.max(32);
    load_app_icon(cx, cy)
}

fn app_icon_sm() -> HICON {
    let cx = unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16);
    let cy = unsafe { GetSystemMetrics(SM_CYSMICON) }.max(16);
    load_app_icon(cx, cy)
}

pub fn register_class() -> bool {
    let name = wide(CLASS_NAME);
    let cursor = unsafe { LoadCursorW(None, IDC_ARROW) }.unwrap_or(HCURSOR::default());
    let wc = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        style: CS_HREDRAW | CS_VREDRAW,
        lpfnWndProc: Some(wndproc),
        cbClsExtra: 0,
        cbWndExtra: 0,
        hInstance: windows::Win32::Foundation::HINSTANCE(
            unsafe { GetModuleHandleW(None) }
                .map(|m| m.0)
                .unwrap_or(std::ptr::null_mut()),
        ),
        hIcon: app_icon(),
        hCursor: cursor,
        hbrBackground: windows::Win32::Graphics::Gdi::HBRUSH(
            (windows::Win32::Graphics::Gdi::COLOR_BTNFACE.0 + 1) as *mut std::ffi::c_void,
        ),
        lpszMenuName: PCWSTR::null(),
        lpszClassName: pcwstr(&name),
        hIconSm: app_icon_sm(),
    };
    unsafe { RegisterClassExW(&wc) != 0 }
}

/// Creates the window, builds every control, and shows it unless
/// `start_minimized` is true (e.g. launched with `--minimized` at login).
pub fn create(state: Arc<AppState>, start_minimized: bool) -> Option<HWND> {
    let class = wide(CLASS_NAME);
    let title = wide(WINDOW_TITLE);
    let hinstance = HINSTANCE(unsafe { GetModuleHandleW(None) }.ok()?.0);
    let state_ptr = Arc::into_raw(state.clone()) as *const std::ffi::c_void;
    // Window sizes are physical pixels under Per-Monitor-V2 awareness. Scale
    // the initial frame to the system DPI so a first run on a 144 DPI monitor
    // is not born cramped.
    let sys_dpi = unsafe { GetDpiForSystem() };
    let sys_dpi = if sys_dpi == 0 { 96 } else { sys_dpi };
    let (win_w, win_h) = (scale(BASE_W, sys_dpi), scale(BASE_H_COLLAPSED, sys_dpi));

    let hwnd = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            pcwstr(&class),
            pcwstr(&title),
            WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            win_w,
            win_h,
            None,
            None,
            hinstance,
            Some(state_ptr),
        )
    }
    .ok()?;

    if !start_minimized {
        unsafe {
            let _ = ShowWindow(hwnd, SW_SHOWNORMAL);
        }
    }
    Some(hwnd)
}

// ---------------------------------------------------------------- wndproc

/// # Safety
///
/// Called by the OS with a window handle this module created. `GWLP_USERDATA`
/// is either null or the `Ui` this module boxed in `WM_CREATE`.
pub unsafe extern "system" fn wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    // A panic must never unwind across an `extern "system"` boundary. Debug
    // builds use unwinding, so catch it here; release builds set
    // `panic = "abort"` and there is nothing to catch.
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
        wndproc_inner(hwnd, msg, wparam, lparam)
    })) {
        Ok(result) => result,
        Err(_) => {
            if msg == WM_CREATE {
                // Make CreateWindowExW fail instead of surfacing a half-built window.
                LRESULT(-1)
            } else {
                LRESULT(0)
            }
        }
    }
}

unsafe fn wndproc_inner(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if msg == WM_CREATE {
        let create = lparam.0 as *const CREATESTRUCTW;
        let state = unsafe { Arc::from_raw((*create).lpCreateParams as *const AppState) };

        let dpi = unsafe { windows::Win32::UI::HiDpi::GetDpiForWindow(hwnd) };
        let mut ui = Box::new(Ui {
            state,
            hwnd,
            font: HFONT::default(),
            font_bold: HFONT::default(),
            dpi: if dpi == 0 { 96 } else { dpi },
            tab: 0,
            history_expanded: false,
            history_count: 0,
            tab_controls: [Vec::new(), Vec::new(), Vec::new(), Vec::new()],
            tab_bg_color: COLORREF(0x00FFFFFF),
            tab_bg_brush: HBRUSH::default(),
            models: Vec::new(),
            tray: None,
            mic: None,
            overlay: None,
            mini: None,
            tooltip: HWND::default(),
            tip_status: String::new(),
            tip_devices: String::new(),
            tip_last: String::new(),
            cached_status: String::new(),
            cached_devices: String::new(),
            cached_last: String::new(),
            cached_inject_btn: String::new(),
            cached_enter_btn: String::new(),
            cached_hist_btn: String::new(),
            lan_ip: String::new(),
            lan_inflight: false,
            lan_polled: None,
            vram: None,
            vram_inflight: false,
            vram_polled: None,
            preset_indices: Vec::new(),
        });
        ui.font = make_font(ui.dpi);
        ui.font_bold = make_font_bold(ui.dpi);
        let cfg = ui.state.config();
        ui.overlay = super::overlay::Overlay::create(ui.dpi);
        ui.mini = super::mini_window::MiniWindow::create(
            hwnd,
            ui.dpi,
            cfg.mini_window_mode,
            cfg.mini_window_opacity,
            cfg.mini_window_x,
            cfg.mini_window_y,
        );
        build_controls(&mut ui);
        if let Some(tabs) = ui.child(id::TABS) {
            let color = sample_tab_pane_color(tabs);
            ui.tab_bg_color = color;
            ui.tab_bg_brush = unsafe { CreateSolidBrush(color) };
        }
        attach_tooltips(&mut ui);
        load_config_into_controls(&mut ui);
        load_system_settings_into_controls(&mut ui);
        refresh_models(&mut ui);
        refresh_history(&mut ui);
        refresh_status(&mut ui);

        // The tray is attached once the state pointer exists, so its menu can
        // read live toggles.
        attach_tray(&mut ui);
        // Publish the handle only once the Ui is fully built. GWLP_USERDATA is
        // set right afterwards, before WM_CREATE returns; no posted message can
        // be dispatched in between, so a worker never sees an uninitialised slot.
        ui.state
            .hwnd
            .store(hwnd.0 as usize as u64, Ordering::Release);
        let raw = Box::into_raw(ui);
        unsafe {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, raw as isize);
            SetTimer(hwnd, TIMER_ID, TIMER_MS, None);
        }
        return LRESULT(0);
    }

    let raw = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *mut Ui;
    if raw.is_null() {
        return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) };
    }

    if msg == WM_NCDESTROY {
        // Last message this window ever receives: release whatever is still
        // alive and clear the user-data slot so any later message can never
        // dereference freed memory.
        unsafe {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        }
        purge_completions(hwnd.0 as usize);
        let mut ui = unsafe { Box::from_raw(raw) };
        let _ = ui.state.hwnd.compare_exchange(
            hwnd.0 as usize as u64,
            0,
            Ordering::AcqRel,
            Ordering::Relaxed,
        );
        drop(ui.tray.take());
        drop(ui.mic.take());
        drop(ui.overlay.take());
        drop(ui.mini.take());
        if !ui.tooltip.is_invalid() {
            unsafe {
                let _ = DestroyWindow(ui.tooltip);
            }
            ui.tooltip = HWND::default();
        }
        if !ui.font.0.is_null() {
            unsafe {
                let _ = DeleteObject(ui.font);
            }
        }
        if !ui.font_bold.0.is_null() {
            unsafe {
                let _ = DeleteObject(ui.font_bold);
            }
        }
        if !ui.tab_bg_brush.0.is_null() {
            unsafe {
                let _ = DeleteObject(ui.tab_bg_brush);
            }
        }
        drop(ui);
        return unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) };
    }

    let ui = unsafe { &mut *raw };

    match msg {
        WM_SIZE => {
            relayout(ui);
            LRESULT(0)
        }
        WM_DPICHANGED => {
            let dpi = (wparam.0 & 0xFFFF) as u32;
            if dpi > 0 && dpi != ui.dpi {
                ui.dpi = dpi;
                let old = ui.font;
                let old_bold = ui.font_bold;
                ui.font = make_font(dpi);
                ui.font_bold = make_font_bold(dpi);
                apply_font(ui);
                if !old.0.is_null() {
                    unsafe {
                        let _ = DeleteObject(old);
                    }
                }
                if !old_bold.0.is_null() {
                    unsafe {
                        let _ = DeleteObject(old_bold);
                    }
                }
            }
            // Windows hands us the rectangle the window should occupy at the
            // new DPI. Ignoring it left the frame at its old physical size (and
            // the layout cramped) after moving between monitors.
            let suggested = lparam.0 as *const RECT;
            if !suggested.is_null() {
                let rc = unsafe { *suggested };
                unsafe {
                    let _ = SetWindowPos(
                        hwnd,
                        HWND(std::ptr::null_mut()),
                        rc.left,
                        rc.top,
                        rc.right - rc.left,
                        rc.bottom - rc.top,
                        SWP_NOZORDER | SWP_NOACTIVATE,
                    );
                }
            }
            relayout(ui);
            LRESULT(0)
        }
        MSG_RELAYOUT => {
            relayout(ui);
            LRESULT(0)
        }
        MSG_UI_DONE => {
            drain_completions(ui);
            LRESULT(0)
        }
        MSG_NOTIFY => {
            let tag = wparam.0;
            if tag == Notify::Level as usize {
                ui.state.clear_level_notify();
            }
            if tag == Notify::History as usize {
                refresh_history(ui);
            }
            if tag == Notify::Balloon as usize {
                if let Some((title, text)) = ui.state.take_balloon() {
                    if let Some(tray) = ui.tray.as_ref() {
                        tray.show_balloon(&title, &text);
                    }
                }
            }
            refresh_status(ui);
            LRESULT(0)
        }
        super::mini_window::MSG_MINI_CMD => {
            on_mini_command(ui, wparam.0 as i32);
            LRESULT(0)
        }
        super::mini_window::MSG_MINI_POS => {
            let x = wparam.0 as u32 as i32;
            let y = lparam.0 as i32;
            let _ = ui.state.mutate_config(|c| {
                c.mini_window_x = Some(x);
                c.mini_window_y = Some(y);
            });
            LRESULT(0)
        }
        WM_DISPLAYCHANGE => {
            if let Some(mini) = ui.mini.as_mut() {
                mini.ensure_on_screen();
            }
            LRESULT(0)
        }
        crate::win::tray::TRAY_CALLBACK => {
            if crate::win::tray::Tray::is_right_click(lparam.0) {
                on_tray_menu(ui);
            } else if crate::win::tray::Tray::is_left_click(lparam.0) {
                show_main_window(ui);
            }
            // Mouse-move and other shell notifications are intentionally
            // ignored: hovering the icon must not pop the window open.
            LRESULT(0)
        }
        WM_COMMAND => {
            let ctrl = (wparam.0 & 0xFFFF) as i32;
            let code = ((wparam.0 >> 16) & 0xFFFF) as u32;
            on_command(ui, ctrl, code);
            LRESULT(0)
        }
        WM_NOTIFY => {
            let hdr = lparam.0 as *const NMHDR;
            if !hdr.is_null() {
                let hdr = unsafe { &*hdr };
                if hdr.idFrom == id::TABS as usize && hdr.code == TCN_SELCHANGE {
                    // Ask the tab control, not the frame window: `TCM_GETCURSEL`
                    // sent to the frame returns -1 and every tab would resolve to
                    // "monitor", which is why the tabs appeared not to switch.
                    if let Some(tabs) = ui.child(id::TABS) {
                        let sel =
                            unsafe { SendMessageW(tabs, TCM_GETCURSEL, WPARAM(0), LPARAM(0)).0 };
                        if sel >= 0 {
                            ui.tab = (sel as usize).min(TAB_TITLES.len() - 1);
                            if ui.tab == 3 {
                                load_system_settings_into_controls(ui);
                            }
                        }
                    }
                    show_tab(ui);
                    resize_for_current_view(ui);
                    relayout(ui);
                    // Force the tab control and all children to repaint immediately
                    // so switching between tabs never shows stale pixels.
                    unsafe {
                        let _ = RedrawWindow(
                            ui.hwnd,
                            None,
                            None,
                            RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_UPDATENOW,
                        );
                    }
                    refresh_status(ui);
                } else if hdr.idFrom == id::MON_HISTORY as usize && hdr.code == LVN_ITEMCHANGED {
                    sync_selected_text(ui, lparam);
                }
            }
            LRESULT(0)
        }
        WM_TIMER => {
            refresh_status(ui);
            LRESULT(0)
        }
        WM_ERASEBKGND => {
            // Returning 1 claims the background was erased. It must actually be
            // erased, or every relayout leaves the old child positions painted
            // on top of the new ones (a ghost tab bar, text over buttons).
            erase_background(
                ui,
                windows::Win32::Graphics::Gdi::HDC(wparam.0 as *mut std::ffi::c_void),
            );
            LRESULT(1)
        }
        WM_CTLCOLORSTATIC | WM_CTLCOLORBTN_MSG => {
            let hdc = windows::Win32::Graphics::Gdi::HDC(wparam.0 as *mut std::ffi::c_void);
            let child_hwnd = HWND(lparam.0 as *mut std::ffi::c_void);
            let ctrl_id = unsafe { GetDlgCtrlID(child_hwnd) };
            // Only the top-bar STATUS label and top-bar buttons sit on the
            // grey dialog chrome. Everything inside the Tab page uses the
            // sampled Tab pane color so no stark white rectangles appear.
            let on_tab_page = !matches!(
                ctrl_id,
                id::STATUS | id::BTN_TOGGLE_INJECT | id::BTN_TOGGLE_ENTER
            );
            let (brush, bg_color) = if on_tab_page {
                if !ui.tab_bg_brush.0.is_null() {
                    (ui.tab_bg_brush, ui.tab_bg_color)
                } else {
                    (
                        unsafe { HBRUSH(GetStockObject(WHITE_BRUSH).0) },
                        COLORREF(0x00FFFFFF),
                    )
                }
            } else {
                (
                    unsafe {
                        windows::Win32::Graphics::Gdi::GetSysColorBrush(
                            windows::Win32::Graphics::Gdi::COLOR_BTNFACE,
                        )
                    },
                    COLORREF(unsafe {
                        windows::Win32::Graphics::Gdi::GetSysColor(
                            windows::Win32::Graphics::Gdi::COLOR_BTNFACE,
                        )
                    }),
                )
            };
            unsafe {
                windows::Win32::Graphics::Gdi::SetBkMode(
                    hdc,
                    windows::Win32::Graphics::Gdi::OPAQUE,
                );
                windows::Win32::Graphics::Gdi::SetBkColor(hdc, bg_color);
                let color = if ctrl_id == id::STATUS {
                    if ui.state.config_error().is_some() {
                        COLORREF(0x002020B8)
                    } else if ui.state.engine.status().running {
                        COLORREF(0x00327D1E)
                    } else if ui.state.is_net_listening()
                        && !ui.state.device_snapshot().sessions.is_empty()
                    {
                        // Rich cyan-blue (#0284C7 in BGR) matching ReadyRelay.
                        COLORREF(0x00C78402)
                    } else {
                        COLORREF(0x00585858)
                    }
                } else if ctrl_id == id::MON_DEVICES
                    || ctrl_id == id::MON_LAST
                    || ctrl_id == id::SYS_NET_HINT
                {
                    COLORREF(0x00525964)
                } else {
                    COLORREF(windows::Win32::Graphics::Gdi::GetSysColor(
                        windows::Win32::Graphics::Gdi::COLOR_WINDOWTEXT,
                    ))
                };
                windows::Win32::Graphics::Gdi::SetTextColor(hdc, color);
            }
            LRESULT(brush.0 as isize)
        }
        WM_GETMINMAXINFO => {
            let mmi = lparam.0 as *mut MINMAXINFO;
            if !mmi.is_null() {
                let min_h = if ui.tab == 0 && !ui.history_expanded {
                    218
                } else {
                    440
                };
                unsafe {
                    (*mmi).ptMinTrackSize.x = scale(460, ui.dpi);
                    (*mmi).ptMinTrackSize.y = scale(min_h, ui.dpi);
                }
            }
            LRESULT(0)
        }
        WM_CLOSE => {
            // Close means "hide to tray". Quitting is explicit, from the tray.
            unsafe {
                let _ = ShowWindow(hwnd, SW_HIDE);
            }
            LRESULT(0)
        }
        WM_DESTROY => {
            unsafe {
                let _ = KillTimer(hwnd, TIMER_ID);
            }
            // Stop workers from targeting a handle that is going away.
            let _ = ui.state.hwnd.compare_exchange(
                hwnd.0 as usize as u64,
                0,
                Ordering::AcqRel,
                Ordering::Relaxed,
            );
            purge_completions(hwnd.0 as usize);
            // Remove the tray icon while the handle is still valid and stop any
            // microphone capture. The Ui itself stays alive until WM_NCDESTROY,
            // where GWLP_USERDATA is cleared and the font is released.
            drop(ui.tray.take());
            drop(ui.mic.take());
            unsafe {
                PostQuitMessage(0);
            }
            LRESULT(0)
        }
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}

fn show_main_window(ui: &Ui) {
    unsafe {
        if IsIconic(ui.hwnd).as_bool() {
            let _ = ShowWindow(ui.hwnd, SW_RESTORE);
        } else {
            let _ = ShowWindow(ui.hwnd, SW_SHOW);
        }
        let _ = SetForegroundWindow(ui.hwnd);
    }
}

fn toggle_main_window(ui: &Ui) {
    let visible = unsafe { IsWindowVisible(ui.hwnd).as_bool() && !IsIconic(ui.hwnd).as_bool() };
    if visible {
        unsafe {
            let _ = ShowWindow(ui.hwnd, SW_HIDE);
        }
    } else {
        show_main_window(ui);
    }
}

fn attach_tooltips(ui: &mut Ui) {
    let Ok(hinst) = (unsafe { GetModuleHandleW(None) }) else {
        return;
    };
    let tip = unsafe {
        CreateWindowExW(
            WINDOW_EX_STYLE(0),
            TOOLTIPS_CLASSW,
            pcwstr(&wide("")),
            WS_POPUP | WINDOW_STYLE(TTS_ALWAYSTIP | TTS_NOPREFIX),
            0,
            0,
            0,
            0,
            ui.hwnd,
            None,
            hinst,
            None,
        )
        .unwrap_or_default()
    };
    if tip.is_invalid() {
        return;
    }
    unsafe {
        SendMessageW(tip, TTM_SETMAXTIPWIDTH, WPARAM(0), LPARAM(420));
    }
    for ctrl in [id::STATUS, id::MON_DEVICES, id::MON_LAST] {
        if let Some(child) = ui.child(ctrl) {
            let mut empty = wide("");
            let ti = TTTOOLINFOW {
                cbSize: std::mem::size_of::<TTTOOLINFOW>() as u32,
                uFlags: TTF_IDISHWND | TTF_SUBCLASS,
                hwnd: ui.hwnd,
                uId: child.0 as usize,
                lpszText: windows::core::PWSTR(empty.as_mut_ptr()),
                ..Default::default()
            };
            unsafe {
                SendMessageW(
                    tip,
                    TTM_ADDTOOLW,
                    WPARAM(0),
                    LPARAM(&ti as *const TTTOOLINFOW as isize),
                );
            }
        }
    }
    ui.tooltip = tip;
}

fn set_control_tooltip(tooltip: HWND, owner: HWND, ctrl: Option<HWND>, cached: &mut String, text: &str) {
    let Some(target) = ctrl else {
        return;
    };
    if tooltip.is_invalid() || cached.as_str() == text {
        return;
    }
    *cached = text.to_string();
    let mut w = wide(text);
    let ti = TTTOOLINFOW {
        cbSize: std::mem::size_of::<TTTOOLINFOW>() as u32,
        hwnd: owner,
        uId: target.0 as usize,
        lpszText: windows::core::PWSTR(w.as_mut_ptr()),
        ..Default::default()
    };
    unsafe {
        SendMessageW(
            tooltip,
            TTM_UPDATETIPTEXTW,
            WPARAM(0),
            LPARAM(&ti as *const TTTOOLINFOW as isize),
        );
    }
}

fn set_cached_text(parent: HWND, ctrl: i32, cached: &mut String, text: &str) {
    if cached.as_str() != text {
        *cached = text.to_string();
        if let Ok(h) = unsafe { GetDlgItem(parent, ctrl) } {
            let w = wide(text);
            unsafe {
                let _ = SetWindowTextW(h, pcwstr(&w));
            }
        }
    }
}

// ---------------------------------------------------------------- layout

fn scale(v: i32, dpi: u32) -> i32 {
    (v as f64 * dpi as f64 / 96.0).round() as i32
}

/// Fills the client area with the dialog background colour.
///
/// Child controls do not repaint the pixels they vacate, so without this the
/// frame keeps a copy of wherever they used to be.
fn erase_background(ui: &Ui, hdc: windows::Win32::Graphics::Gdi::HDC) {
    use windows::Win32::Graphics::Gdi::{FillRect, GetSysColorBrush, COLOR_BTNFACE};
    let mut rc = RECT::default();
    if unsafe { GetClientRect(ui.hwnd, &mut rc) }.is_err() {
        return;
    }
    unsafe {
        FillRect(hdc, &rc, GetSysColorBrush(COLOR_BTNFACE));
    }
}

fn target_height_for_view(ui: &Ui) -> i32 {
    if ui.tab == 0 {
        if ui.history_expanded {
            scale(BASE_H_EXPANDED, ui.dpi)
        } else {
            scale(BASE_H_COLLAPSED, ui.dpi)
        }
    } else {
        scale(BASE_H_TAB, ui.dpi)
    }
}

fn resize_for_current_view(ui: &Ui) {
    let mut wr = RECT::default();
    if unsafe { GetWindowRect(ui.hwnd, &mut wr) }.is_err() {
        return;
    }
    let cur_w = (wr.right - wr.left).max(scale(440, ui.dpi));
    let target_h = target_height_for_view(ui);
    unsafe {
        let _ = SetWindowPos(
            ui.hwnd,
            HWND(std::ptr::null_mut()),
            0,
            0,
            cur_w,
            target_h,
            SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE,
        );
    }
}

/// Samples the exact themed background pixel of a Common-Controls v6 Tab body
/// via `uxtheme.dll`, falling back to `COLOR_WINDOW` if unthemed.
fn sample_tab_pane_color(tabs: HWND) -> COLORREF {
    use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    let fallback = COLORREF(unsafe {
        windows::Win32::Graphics::Gdi::GetSysColor(windows::Win32::Graphics::Gdi::COLOR_WINDOW)
    });
    let dll = wide("uxtheme.dll");
    let Ok(hmod) = (unsafe { LoadLibraryW(pcwstr(&dll)) }) else {
        return fallback;
    };
    type FnOpenTheme = unsafe extern "system" fn(HWND, *const u16) -> isize;
    type FnCloseTheme = unsafe extern "system" fn(isize) -> i32;
    type FnDrawBg = unsafe extern "system" fn(
        isize,
        windows::Win32::Graphics::Gdi::HDC,
        i32,
        i32,
        *const RECT,
        *const RECT,
    ) -> i32;

    let (Some(p_open), Some(p_close), Some(p_draw)) = (unsafe {
        (
            GetProcAddress(hmod, windows::core::PCSTR(c"OpenThemeData".as_ptr().cast())),
            GetProcAddress(hmod, windows::core::PCSTR(c"CloseThemeData".as_ptr().cast())),
            GetProcAddress(hmod, windows::core::PCSTR(c"DrawThemeBackground".as_ptr().cast())),
        )
    }) else {
        return fallback;
    };
    let open: FnOpenTheme = unsafe { std::mem::transmute(p_open) };
    let close: FnCloseTheme = unsafe { std::mem::transmute(p_close) };
    let draw: FnDrawBg = unsafe { std::mem::transmute(p_draw) };

    let cls = wide("TAB");
    let htheme = unsafe { open(tabs, cls.as_ptr()) };
    if htheme == 0 {
        return fallback;
    }

    unsafe {
        let hdc = CreateCompatibleDC(windows::Win32::Graphics::Gdi::HDC::default());
        if hdc.is_invalid() {
            close(htheme);
            return fallback;
        }
        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: 16,
                biHeight: -16,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
        let Ok(bmp) = CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0) else {
            let _ = DeleteDC(hdc);
            close(htheme);
            return fallback;
        };
        let old = SelectObject(hdc, bmp);
        let rc = RECT {
            left: 0,
            top: 0,
            right: 16,
            bottom: 16,
        };
        // TABP_BODY = 10, state = 0 (normal tab interior on Win10/11).
        let hr = draw(htheme, hdc, 10, 0, &rc, std::ptr::null());
        let px = if hr >= 0 {
            GetPixel(hdc, 8, 8)
        } else {
            COLORREF(0xFFFF_FFFF)
        };
        SelectObject(hdc, old);
        let _ = DeleteObject(bmp);
        let _ = DeleteDC(hdc);
        close(htheme);
        if px.0 == 0xFFFF_FFFF {
            fallback
        } else {
            px
        }
    }
}

fn relayout(ui: &Ui) {
    let mut client = RECT::default();
    if unsafe { GetClientRect(ui.hwnd, &mut client) }.is_err() {
        return;
    }
    let (cw, ch) = (client.right, client.bottom);
    let dpi = ui.dpi;
    let m = scale(MARGIN, dpi);
    let row = scale(ROW, dpi);
    let gap = scale(GAP, dpi);

    // Compact single-row header: bold status on the left, two quick toggles right.
    let inject_w = scale(98, dpi);
    let enter_w = scale(72, dpi);
    let top_y = scale(10, dpi);
    let status_w = (cw - 2 * m - inject_w - enter_w - gap - scale(8, dpi)).max(scale(120, dpi));
    place(ui, id::STATUS, Rect::new(m, top_y, status_w, row), dpi);
    place(
        ui,
        id::BTN_TOGGLE_ENTER,
        Rect::right_of(cw, enter_w, m, top_y, row),
        dpi,
    );
    place(
        ui,
        id::BTN_TOGGLE_INJECT,
        Rect::right_of(cw, inject_w, m + enter_w + scale(6, dpi), top_y, row),
        dpi,
    );

    let tabs_y = top_y + row + scale(10, dpi);
    let tabs_h = (ch - tabs_y - m).max(scale(120, dpi));
    place(ui, id::TABS, Rect::new(m, tabs_y, cw - 2 * m, tabs_h), dpi);

    let mut inner = RECT {
        left: m,
        top: tabs_y,
        right: cw - m,
        bottom: tabs_y + tabs_h,
    };
    if let Some(h) = ui.child(id::TABS) {
        unsafe {
            SendMessageW(
                h,
                TCM_ADJUSTRECT,
                WPARAM(0),
                LPARAM(&mut inner as *mut RECT as isize),
            );
        }
    }
    let ix = inner.left + gap;
    let iy = inner.top + gap;
    let iw = (inner.right - inner.left) - 2 * gap;
    let avail_bottom = ch - m - scale(4, dpi);
    let ih = (inner.bottom.min(avail_bottom) - iy).max(scale(88, dpi));

    match ui.tab {
        0 => layout_monitor(ui, ix, iy, iw, ih, dpi),
        1 => layout_models(ui, ix, iy, iw, ih, dpi),
        2 => layout_params(ui, ix, iy, iw, ih, dpi),
        _ => layout_system_settings(ui, ix, iy, iw, ih, dpi),
    }
}

/// Positions a control. The rect is already in physical pixels: the caller
/// derived it from `scale()`d constants and from rects the OS handed back
/// (`GetClientRect`, `TCM_ADJUSTRECT`), which are physical too. Scaling here as
/// well would move every control off-screen at any DPI above 96.
fn place(ui: &Ui, ctrl: i32, r: Rect, _dpi: u32) {
    if let Some(h) = ui.child(ctrl) {
        unsafe {
            let _ = MoveWindow(h, r.x, r.y, r.w.max(1), r.h.max(1), true);
        }
    }
}

fn layout_monitor(ui: &Ui, x: i32, y: i32, w: i32, h: i32, dpi: u32) {
    let row = scale(ROW, dpi);
    let gap = scale(GAP, dpi);
    let info_h = scale(22, dpi);
    let meter_h = scale(10, dpi);
    let mut cy = y + scale(3, dpi);

    // Always-visible compact summary card.
    place(ui, id::MON_DEVICES, Rect::new(x, cy, w, info_h), dpi);
    cy += info_h + scale(6, dpi);
    place(ui, id::MON_METER, Rect::new(x, cy, w, meter_h), dpi);
    cy += meter_h + scale(8, dpi);
    place(ui, id::MON_LAST, Rect::new(x, cy, w, info_h), dpi);
    cy += info_h + scale(11, dpi);

    // Compact primary button strip: Mic | Import WAV | Expand/Collapse History
    let bw3 = (w - gap * 2) / 3;
    let last_w = w - 2 * (bw3 + gap);
    place(ui, id::MON_BTN_MIC, Rect::new(x, cy, bw3, row), dpi);
    place(ui, id::MON_BTN_WAV, Rect::new(x + bw3 + gap, cy, bw3, row), dpi);
    place(
        ui,
        id::MON_BTN_TOGGLE_HIST,
        Rect::new(x + 2 * (bw3 + gap), cy, last_w, row),
        dpi,
    );
    cy += row + gap;

    if !ui.history_expanded {
        return;
    }

    // Expanded history drawer, bottom-anchored.
    let bottom = y + h;
    let util_y = bottom - row;
    let action_y = util_y - scale(5, dpi) - row;
    let text_h = scale(52, dpi);
    let text_y = action_y - scale(5, dpi) - text_h;

    let hist_h = (text_y - gap - cy).max(scale(84, dpi));
    place(ui, id::MON_HISTORY, Rect::new(x, cy, w, hist_h), dpi);
    place(ui, id::MON_TEXT, Rect::new(x, text_y, w, text_h), dpi);
    size_history_columns(ui, w, dpi);

    let bw4 = (w - gap * 3) / 4;
    place(ui, id::MON_BTN_COPY, Rect::new(x, action_y, bw4, row), dpi);
    place(
        ui,
        id::MON_BTN_PLAY,
        Rect::new(x + bw4 + gap, action_y, bw4, row),
        dpi,
    );
    place(
        ui,
        id::MON_BTN_RERUN,
        Rect::new(x + 2 * (bw4 + gap), action_y, bw4, row),
        dpi,
    );
    place(
        ui,
        id::MON_BTN_SAVE,
        Rect::new(x + 3 * (bw4 + gap), action_y, w - 3 * (bw4 + gap), row),
        dpi,
    );

    let bw2 = (w - gap) / 2;
    place(ui, id::MON_BTN_EXPORT, Rect::new(x, util_y, bw2, row), dpi);
    place(
        ui,
        id::MON_BTN_CLEAR,
        Rect::new(x + bw2 + gap, util_y, w - bw2 - gap, row),
        dpi,
    );
}

/// Sets the history list's column widths to fit its real client area without
/// introducing a superfluous horizontal scrollbar.
fn size_history_columns(ui: &Ui, fallback_w: i32, dpi: u32) {
    let Some(list) = ui.child(id::MON_HISTORY) else {
        return;
    };
    let mut rc = RECT::default();
    let client_w = if unsafe { GetClientRect(list, &mut rc) }.is_ok() && rc.right > rc.left {
        rc.right - rc.left
    } else {
        (fallback_w - scale(4, dpi)).max(100)
    };
    let avail = (client_w - scale(2, dpi)).max(100);
    let fixed: i32 = HISTORY_COLUMNS[..4]
        .iter()
        .map(|(_, cw)| scale(*cw, dpi))
        .sum();
    let last_w = (avail - fixed).max(scale(80, dpi));
    for (i, (_, cw)) in HISTORY_COLUMNS.iter().enumerate() {
        let width = if i == HISTORY_COLUMNS.len() - 1 {
            last_w
        } else {
            scale(*cw, dpi)
        };
        unsafe {
            SendMessageW(list, LVM_SETCOLUMNWIDTH, WPARAM(i), LPARAM(width as isize));
        }
    }
    unsafe {
        let _ = InvalidateRect(list, None, false);
    }
}

/// Sizes the model list columns to fill its exact client area (zero h-scroll).
fn size_model_columns(ui: &Ui, fallback_w: i32, dpi: u32) {
    let Some(list) = ui.child(id::MOD_LIST) else {
        return;
    };
    let mut rc = RECT::default();
    let client_w = if unsafe { GetClientRect(list, &mut rc) }.is_ok() && rc.right > rc.left {
        rc.right - rc.left
    } else {
        (fallback_w - scale(4, dpi)).max(100)
    };
    let avail = (client_w - scale(2, dpi)).max(100);
    let size_w = scale(72, dpi);
    let note_w = scale(120, dpi);
    let model_w = (avail - size_w - note_w).max(scale(140, dpi));
    let actual_note_w = (avail - model_w - size_w).max(scale(60, dpi));
    unsafe {
        SendMessageW(list, LVM_SETCOLUMNWIDTH, WPARAM(0), LPARAM(model_w as isize));
        SendMessageW(list, LVM_SETCOLUMNWIDTH, WPARAM(1), LPARAM(size_w as isize));
        SendMessageW(
            list,
            LVM_SETCOLUMNWIDTH,
            WPARAM(2),
            LPARAM(actual_note_w as isize),
        );
        let _ = InvalidateRect(list, None, false);
    }
}

fn layout_models(ui: &Ui, x: i32, y: i32, w: i32, h: i32, dpi: u32) {
    let row = scale(ROW, dpi);
    let gap = scale(GAP, dpi);
    // Reserve room for 4 crisp status lines (state, port/model, VRAM, latest log).
    let status_h = scale(88, dpi);
    let list_h = (h - status_h - row * 2 - gap * 3).max(scale(96, dpi));

    place(ui, id::MOD_LIST, Rect::new(x, y, w, list_h), dpi);
    size_model_columns(ui, w, dpi);
    let mut cy = y + list_h + gap;
    place(ui, id::MOD_STATUS, Rect::new(x, cy, w, status_h), dpi);
    cy += status_h + gap;

    let bw = (w - gap * 3) / 4;
    place(ui, id::MOD_BTN_START, Rect::new(x, cy, bw, row), dpi);
    place(
        ui,
        id::MOD_BTN_STOP,
        Rect::new(x + bw + gap, cy, bw, row),
        dpi,
    );
    place(
        ui,
        id::MOD_BTN_RESTART,
        Rect::new(x + 2 * (bw + gap), cy, bw, row),
        dpi,
    );
    place(
        ui,
        id::MOD_BTN_IMPORT,
        Rect::new(x + 3 * (bw + gap), cy, w - 3 * (bw + gap), row),
        dpi,
    );
    cy += row + gap / 2;

    let back_w = scale(124, dpi);
    let save_w = scale(76, dpi);
    let note_w = (w - back_w - save_w - gap * 2).max(scale(80, dpi));
    place(ui, id::MOD_BTN_BACKEND, Rect::new(x, cy, back_w, row), dpi);
    place(
        ui,
        id::MOD_NOTE,
        Rect::new(x + back_w + gap, cy, note_w, row),
        dpi,
    );
    place(
        ui,
        id::MOD_BTN_SAVE_NOTE,
        Rect::new(x + w - save_w, cy, save_w, row),
        dpi,
    );
}

/// The parameter tab's label texts, in control-id order (`PAR_LABEL + i`).
const PARAM_LABELS: [&str; 8] = [
    "语种",
    "温度",
    "best_of",
    "beam_size",
    "线程",
    "静音 RMS",
    "最短语音(s)",
    "最大增益",
];

/// Widest label in `labels`, measured with the window's own font.
///
/// Guessing a fixed width is what produced overlapping text at some DPI/font
/// combinations; measuring is exact and costs one `GetTextExtentPoint32W` per
/// label, once per relayout.
fn measure_labels(ui: &Ui, labels: &[&str], dpi: u32) -> i32 {
    use windows::Win32::Foundation::SIZE;
    use windows::Win32::Graphics::Gdi::{GetDC, GetTextExtentPoint32W, ReleaseDC, SelectObject};
    let pad = scale(8, dpi);
    let hdc = unsafe { GetDC(ui.hwnd) };
    if hdc.is_invalid() {
        return scale(96, dpi) + pad;
    }
    let old = unsafe { SelectObject(hdc, ui.font) };
    let mut widest = 0i32;
    for label in labels {
        let w = wide(label);
        let mut size = SIZE::default();
        let ok = unsafe { GetTextExtentPoint32W(hdc, &w[..w.len() - 1], &mut size) };
        if ok.as_bool() && size.cx > widest {
            widest = size.cx;
        }
    }
    unsafe {
        SelectObject(hdc, old);
        ReleaseDC(ui.hwnd, hdc);
    }
    widest.max(scale(48, dpi)) + pad
}

fn layout_params(ui: &Ui, x: i32, y: i32, w: i32, h: i32, dpi: u32) {
    let row = scale(ROW, dpi);
    let gap = scale(GAP, dpi);
    // Measure the label column instead of guessing: "最短语音(s)" at 13 px
    // YaHei UI is wider than a fixed 118 px, and a too-narrow column made each
    // label overlap the edit box beside it.
    let label_w = measure_labels(ui, &PARAM_LABELS, dpi) + gap;
    // Up to three (label, field) pairs per row, but never so many that a field
    // would spill into the next cell: at 144 DPI the measured label column plus
    // a usable edit box no longer fits in a third of the page, so fall back to
    // two (or one) columns instead of letting the fields overlap.
    let min_field_w = scale(64, dpi);
    let cols = param_grid_columns(w, label_w, min_field_w, gap, 3);
    let cell_w = (w - gap * (cols - 1)) / cols;
    let field_w = (cell_w - label_w).max(scale(40, dpi));
    let mut cy = y;

    // Order matches `PARAM_LABELS` and the control ids built in
    // `build_controls` (`PAR_LABEL + i`).
    let fields = [
        id::PAR_LANG,
        id::PAR_TEMP,
        id::PAR_BEST_OF,
        id::PAR_BEAM,
        id::PAR_THREADS,
        id::PAR_RMS,
        id::PAR_MINVOICE,
        id::PAR_MAXGAIN,
    ];
    for (i, ctrl) in fields.iter().enumerate() {
        let col = (i as i32) % cols;
        if i > 0 && col == 0 {
            cy += row + gap / 2;
        }
        let cx = x + col * (cell_w + gap);
        place(
            ui,
            id::PAR_LABEL + i as i32,
            Rect::new(
                cx,
                cy + (row - scale(18, dpi)) / 2,
                label_w - gap / 2,
                scale(18, dpi),
            ),
            dpi,
        );
        place(ui, *ctrl, Rect::new(cx + label_w, cy, field_w, row), dpi);
    }
    cy += row + gap / 2;
    // Put all 3 checkboxes on one clean row unless extremely narrow.
    let chk_cols = if w >= scale(330, dpi) { 3 } else { 1 };
    let chk_w = (w - gap * (chk_cols - 1)) / chk_cols;
    for (i, ctrl) in [id::PAR_NORM, id::PAR_NF, id::PAR_CORRECT]
        .iter()
        .enumerate()
    {
        let col = (i as i32) % chk_cols;
        if i > 0 && col == 0 {
            cy += row + scale(2, dpi);
        }
        let cx = x + col * (chk_w + gap);
        place(ui, *ctrl, Rect::new(cx, cy, chk_w, row), dpi);
    }
    cy += row + gap;

    // A combo box needs room for its drop-down list below the closed field, so
    // it gets a taller rect than a plain edit.
    let combo_h = row + scale(120, dpi);
    let bw = (w - gap * 2) / 3;
    place(ui, id::PAR_PRESET, Rect::new(x, cy, bw, combo_h), dpi);
    place(
        ui,
        id::PAR_BTN_SAVE_PRESET,
        Rect::new(x + bw + gap, cy, bw, row),
        dpi,
    );
    place(
        ui,
        id::PAR_BTN_RESET,
        Rect::new(x + 2 * (bw + gap), cy, w - 2 * (bw + gap), row),
        dpi,
    );
    cy += row + gap;

    let lbl_h = scale(18, dpi);
    let bottom_pad = scale(4, dpi);
    let apply_y = y + h - row - bottom_pad;
    let remaining = (apply_y - cy - gap - lbl_h * 2 - scale(10, dpi)).max(scale(116, dpi));
    let prompt_h = remaining / 2;
    let terms_h = remaining - prompt_h;

    place(ui, id::PAR_PROMPT_LABEL, Rect::new(x, cy, w, lbl_h), dpi);
    cy += lbl_h + scale(2, dpi);
    place(ui, id::PAR_PROMPT, Rect::new(x, cy, w, prompt_h), dpi);
    cy += prompt_h + scale(8, dpi);

    place(ui, id::PAR_TERMS_LABEL, Rect::new(x, cy, w, lbl_h), dpi);
    cy += lbl_h + scale(2, dpi);
    place(ui, id::PAR_TERMS, Rect::new(x, cy, w, terms_h), dpi);

    place(
        ui,
        id::PAR_BTN_APPLY,
        Rect::new(x + w - bw, apply_y, bw, row),
        dpi,
    );
}

fn layout_system_settings(ui: &Ui, x: i32, y: i32, w: i32, h: i32, dpi: u32) {
    let row = scale(24, dpi);
    let pad = scale(12, dpi);
    let gap = scale(8, dpi);
    let combo_h = row + scale(120, dpi);
    let mut cy = y;

    // Group 1: Startup & runtime
    let g1_h = scale(82, dpi);
    place(ui, id::SYS_GRP_STARTUP, Rect::new(x, cy, w, g1_h), dpi);
    let half = (w - pad * 2 - gap) / 2;
    place(
        ui,
        id::SYS_AUTOSTART,
        Rect::new(x + pad, cy + scale(22, dpi), w - pad * 2, row),
        dpi,
    );
    place(
        ui,
        id::SYS_AUTO_ENGINE,
        Rect::new(x + pad, cy + scale(50, dpi), half, row),
        dpi,
    );
    place(
        ui,
        id::SYS_SAVE_WAV,
        Rect::new(x + pad + half + gap, cy + scale(50, dpi), half, row),
        dpi,
    );
    cy += g1_h + gap;

    // Group 2: Floating mini window
    let g2_h = scale(82, dpi);
    place(ui, id::SYS_GRP_MINI, Rect::new(x, cy, w, g2_h), dpi);
    place(
        ui,
        id::SYS_MINI_ENABLE,
        Rect::new(x + pad, cy + scale(22, dpi), w - pad * 2, row),
        dpi,
    );
    let mode_lbl_w = scale(58, dpi);
    let mode_w = scale(84, dpi);
    let op_lbl_w = scale(126, dpi);
    let op_x = x + pad + mode_lbl_w + mode_w + gap * 2;
    let op_w = (x + w - pad - op_x - op_lbl_w).max(scale(54, dpi));
    place(
        ui,
        id::SYS_MINI_MODE_LBL,
        Rect::new(x + pad, cy + scale(52, dpi), mode_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_MINI_MODE,
        Rect::new(x + pad + mode_lbl_w, cy + scale(49, dpi), mode_w, combo_h),
        dpi,
    );
    place(
        ui,
        id::SYS_MINI_OPACITY_LBL,
        Rect::new(op_x, cy + scale(52, dpi), op_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_MINI_OPACITY,
        Rect::new(op_x + op_lbl_w, cy + scale(49, dpi), op_w, row),
        dpi,
    );
    cy += g2_h + gap;

    // Group 3: LAN & HTTP/WS Gateway
    let g3_h = scale(114, dpi);
    place(ui, id::SYS_GRP_NET, Rect::new(x, cy, w, g3_h), dpi);
    let port_lbl_w = scale(58, dpi);
    let port_w = scale(54, dpi);
    let gw_chk_w = scale(146, dpi);
    let gw_lbl_w = scale(58, dpi);
    let gw_chk_x = x + pad + port_lbl_w + port_w + scale(10, dpi);
    let gw_port_x = gw_chk_x + gw_chk_w + scale(6, dpi);
    let gw_port_w = (x + w - pad - gw_port_x - gw_lbl_w).max(scale(52, dpi));
    place(
        ui,
        id::SYS_TCP_PORT_LBL,
        Rect::new(x + pad, cy + scale(24, dpi), port_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_TCP_PORT,
        Rect::new(x + pad + port_lbl_w, cy + scale(21, dpi), port_w, row),
        dpi,
    );
    place(
        ui,
        id::SYS_GW_ENABLE,
        Rect::new(gw_chk_x, cy + scale(21, dpi), gw_chk_w, row),
        dpi,
    );
    place(
        ui,
        id::SYS_GW_PORT_LBL,
        Rect::new(gw_port_x, cy + scale(24, dpi), gw_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_GW_PORT,
        Rect::new(gw_port_x + gw_lbl_w, cy + scale(21, dpi), gw_port_w, row),
        dpi,
    );
    let tok_lbl_w = scale(104, dpi);
    place(
        ui,
        id::SYS_TOKEN_LBL,
        Rect::new(x + pad, cy + scale(56, dpi), tok_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_TOKEN,
        Rect::new(
            x + pad + tok_lbl_w,
            cy + scale(53, dpi),
            w - pad * 2 - tok_lbl_w,
            row,
        ),
        dpi,
    );
    place(
        ui,
        id::SYS_NET_HINT,
        Rect::new(x + pad, cy + scale(84, dpi), w - pad * 2, scale(20, dpi)),
        dpi,
    );
    cy += g3_h + gap;

    // Group 4: Image & text injection
    let g4_h = scale(82, dpi);
    place(ui, id::SYS_GRP_INJECT, Rect::new(x, cy, w, g4_h), dpi);
    let img_lbl_w = scale(68, dpi);
    place(
        ui,
        id::SYS_IMG_MODE_LBL,
        Rect::new(x + pad, cy + scale(24, dpi), img_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_IMG_MODE,
        Rect::new(
            x + pad + img_lbl_w,
            cy + scale(21, dpi),
            w - pad * 2 - img_lbl_w,
            combo_h,
        ),
        dpi,
    );
    let punc_lbl_w = scale(122, dpi);
    place(
        ui,
        id::SYS_TRASH_PUNC_LBL,
        Rect::new(x + pad, cy + scale(54, dpi), punc_lbl_w, scale(20, dpi)),
        dpi,
    );
    place(
        ui,
        id::SYS_TRASH_PUNC,
        Rect::new(x + pad + punc_lbl_w, cy + scale(51, dpi), scale(72, dpi), row),
        dpi,
    );

    // Bottom action row
    let btn_row = scale(ROW, dpi);
    let bottom_y = y + h - btn_row - scale(4, dpi);
    let bw = (w - gap * 2) / 3;
    place(ui, id::SYS_BTN_OPEN_DIR, Rect::new(x, bottom_y, bw, btn_row), dpi);
    place(
        ui,
        id::SYS_BTN_OPEN_CFG,
        Rect::new(x + bw + gap, bottom_y, bw, btn_row),
        dpi,
    );
    place(
        ui,
        id::SYS_BTN_SAVE,
        Rect::new(x + 2 * (bw + gap), bottom_y, w - 2 * (bw + gap), btn_row),
        dpi,
    );
}

fn is_history_drawer_control(ctrl_id: i32) -> bool {
    matches!(
        ctrl_id,
        id::MON_HISTORY
            | id::MON_TEXT
            | id::MON_BTN_COPY
            | id::MON_BTN_PLAY
            | id::MON_BTN_RERUN
            | id::MON_BTN_SAVE
            | id::MON_BTN_EXPORT
            | id::MON_BTN_CLEAR
    )
}

fn show_tab(ui: &Ui) {
    for (i, controls) in ui.tab_controls.iter().enumerate() {
        let show_page = i == ui.tab;
        for &h in controls {
            let show = if show_page && i == 0 && !ui.history_expanded {
                let ctrl_id = unsafe { GetDlgCtrlID(h) };
                !is_history_drawer_control(ctrl_id)
            } else {
                show_page
            };
            unsafe {
                let _ = ShowWindow(h, if show { SW_SHOW } else { SW_HIDE });
            }
        }
    }
}

// ---------------------------------------------------------------- control creation

fn create_child(
    parent: HWND,
    class: PCWSTR,
    text: &str,
    style: u32,
    ex: WINDOW_EX_STYLE,
    ctrl: i32,
) -> Option<HWND> {
    let t = wide(text);
    let hinstance = HINSTANCE(unsafe { GetModuleHandleW(None) }.ok()?.0);
    unsafe {
        CreateWindowExW(
            ex,
            class,
            pcwstr(&t),
            // WS_CLIPSIBLINGS keeps a repainting sibling (notably the tab
            // control) from drawing over the controls stacked above it.
            WINDOW_STYLE(style) | WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS,
            0,
            0,
            10,
            10,
            parent,
            HMENU(ctrl as usize as *mut std::ffi::c_void),
            hinstance,
            None,
        )
        .ok()
    }
}

fn static_class() -> PCWSTR {
    windows::core::w!("STATIC")
}
fn edit_class() -> PCWSTR {
    windows::core::w!("EDIT")
}
fn button_class() -> PCWSTR {
    windows::core::w!("BUTTON")
}
fn combo_class() -> PCWSTR {
    windows::core::w!("COMBOBOX")
}

const MULTILINE: u32 = (ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN) as u32;

fn build_controls(ui: &mut Ui) {
    let parent = ui.hwnd;

    create_child(
        parent,
        static_class(),
        "",
        SINGLE_LINE_STATIC,
        WINDOW_EX_STYLE(0),
        id::STATUS,
    );
    create_child(
        parent,
        button_class(),
        "自动上屏: 开",
        BS_PUSHBUTTON as u32,
        WINDOW_EX_STYLE(0),
        id::BTN_TOGGLE_INJECT,
    );
    create_child(
        parent,
        button_class(),
        "回车: 关",
        BS_PUSHBUTTON as u32,
        WINDOW_EX_STYLE(0),
        id::BTN_TOGGLE_ENTER,
    );

    create_child(parent, WC_TABCONTROLW, "", 0, WINDOW_EX_STYLE(0), id::TABS);
    if let Some(tabs) = ui.child(id::TABS) {
        for (i, title) in TAB_TITLES.iter().enumerate() {
            let mut text: Vec<u16> = title.encode_utf16().chain(std::iter::once(0)).collect();
            let item = TCITEMW {
                mask: TCIF_TEXT,
                pszText: windows::core::PWSTR(text.as_mut_ptr()),
                ..Default::default()
            };
            unsafe {
                SendMessageW(
                    tabs,
                    TCM_INSERTITEMW,
                    WPARAM(i),
                    LPARAM(&item as *const TCITEMW as isize),
                );
            }
        }
        unsafe {
            SendMessageW(tabs, TCM_SETCURSEL, WPARAM(0), LPARAM(0));
        }
    }

    let mut monitor = Vec::new();
    let mut models = Vec::new();
    let mut params = Vec::new();
    let mut sys = Vec::new();

    // ---- monitor
    monitor.push(create_child(
        parent,
        static_class(),
        "",
        SINGLE_LINE_STATIC,
        WINDOW_EX_STYLE(0),
        id::MON_DEVICES,
    ));
    ensure_meter_class();
    let meter_class = wide(METER_CLASS);
    monitor.push(create_child(
        parent,
        pcwstr(&meter_class),
        "",
        0,
        WINDOW_EX_STYLE(0),
        id::MON_METER,
    ));
    if let Some(meter) = ui.child(id::MON_METER) {
        let initial = Box::into_raw(Box::new(MeterState {
            level: 0.0,
            mode: MeterMode::Idle,
        }));
        unsafe {
            SetWindowLongPtrW(meter, GWLP_USERDATA, initial as isize);
        }
    }
    monitor.push(create_child(
        parent,
        static_class(),
        "",
        SINGLE_LINE_STATIC,
        WINDOW_EX_STYLE(0),
        id::MON_LAST,
    ));
    monitor.push(create_child(
        parent,
        WC_LISTVIEWW,
        "",
        LVS_REPORT | LVS_SHOWSELALWAYS,
        WS_EX_CLIENTEDGE,
        id::MON_HISTORY,
    ));
    monitor.push(create_child(
        parent,
        edit_class(),
        "",
        MULTILINE | WS_VSCROLL.0 | WS_BORDER.0,
        WS_EX_CLIENTEDGE,
        id::MON_TEXT,
    ));
    for (ctrl, text) in [
        (id::MON_BTN_MIC, "本机测试麦"),
        (id::MON_BTN_WAV, "导入 WAV"),
        (id::MON_BTN_TOGGLE_HIST, "展开历史 (0)"),
        (id::MON_BTN_EXPORT, "导出微调样本"),
        (id::MON_BTN_CLEAR, "清空历史"),
        (id::MON_BTN_COPY, "复制文本"),
        (id::MON_BTN_PLAY, "回放原声"),
        (id::MON_BTN_RERUN, "重跑转写"),
        (id::MON_BTN_SAVE, "保存修正"),
    ] {
        monitor.push(create_child(
            parent,
            button_class(),
            text,
            BS_PUSHBUTTON as u32,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    // ---- models
    models.push(create_child(
        parent,
        WC_LISTVIEWW,
        "",
        LVS_REPORT | LVS_SHOWSELALWAYS,
        WS_EX_CLIENTEDGE,
        id::MOD_LIST,
    ));
    models.push(create_child(
        parent,
        static_class(),
        "",
        0,
        WINDOW_EX_STYLE(0),
        id::MOD_STATUS,
    ));
    models.push(create_child(
        parent,
        edit_class(),
        "",
        WS_BORDER.0,
        WINDOW_EX_STYLE(0),
        id::MOD_NOTE,
    ));
    for (ctrl, text) in [
        (id::MOD_BTN_START, "启动服务"),
        (id::MOD_BTN_STOP, "停止服务"),
        (id::MOD_BTN_RESTART, "重启服务"),
        (id::MOD_BTN_IMPORT, "导入模型…"),
        (id::MOD_BTN_BACKEND, "后端: whisper"),
        (id::MOD_BTN_SAVE_NOTE, "保存备注"),
    ] {
        models.push(create_child(
            parent,
            button_class(),
            text,
            BS_PUSHBUTTON as u32,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    // ---- parameters
    for (i, text) in [
        "语种",
        "温度",
        "best_of",
        "beam_size",
        "线程",
        "静音 RMS",
        "最短语音(s)",
        "最大增益",
    ]
    .iter()
    .enumerate()
    {
        params.push(create_child(
            parent,
            static_class(),
            text,
            0,
            WINDOW_EX_STYLE(0),
            id::PAR_LABEL + i as i32,
        ));
    }
    params.push(create_child(
        parent,
        combo_class(),
        "",
        (CBS_DROPDOWNLIST as u32) | WS_VSCROLL.0,
        WINDOW_EX_STYLE(0),
        id::PAR_LANG,
    ));
    if let Some(h) = ui.child(id::PAR_LANG) {
        for lang in ["zh", "en", "auto"] {
            let w = wide(lang);
            unsafe {
                SendMessageW(h, CB_ADDSTRING, WPARAM(0), LPARAM(w.as_ptr() as isize));
            }
        }
    }
    for (ctrl, text) in [
        (id::PAR_TEMP, "0.0"),
        (id::PAR_BEST_OF, "2"),
        (id::PAR_BEAM, "-1"),
        (id::PAR_THREADS, "6"),
        (id::PAR_RMS, "0.0045"),
        (id::PAR_MINVOICE, "0.40"),
        (id::PAR_MAXGAIN, "8.0"),
    ] {
        params.push(create_child(
            parent,
            edit_class(),
            text,
            WS_BORDER.0,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }
    params.push(create_child(
        parent,
        button_class(),
        "远场归一化",
        BS_AUTOCHECKBOX as u32,
        WINDOW_EX_STYLE(0),
        id::PAR_NORM,
    ));
    params.push(create_child(
        parent,
        button_class(),
        "禁温度回退 -nf",
        BS_AUTOCHECKBOX as u32,
        WINDOW_EX_STYLE(0),
        id::PAR_NF,
    ));
    params.push(create_child(
        parent,
        button_class(),
        "应用术语修正",
        BS_AUTOCHECKBOX as u32,
        WINDOW_EX_STYLE(0),
        id::PAR_CORRECT,
    ));
    params.push(create_child(
        parent,
        static_class(),
        "热词提示（initial_prompt）",
        SINGLE_LINE_STATIC,
        WINDOW_EX_STYLE(0),
        id::PAR_PROMPT_LABEL,
    ));
    params.push(create_child(
        parent,
        edit_class(),
        "",
        MULTILINE | WS_VSCROLL.0 | WS_BORDER.0,
        WS_EX_CLIENTEDGE,
        id::PAR_PROMPT,
    ));
    params.push(create_child(
        parent,
        static_class(),
        "术语修正规则（每行：错词 => 正词）",
        SINGLE_LINE_STATIC,
        WINDOW_EX_STYLE(0),
        id::PAR_TERMS_LABEL,
    ));
    params.push(create_child(
        parent,
        edit_class(),
        "",
        MULTILINE | WS_VSCROLL.0 | WS_BORDER.0,
        WS_EX_CLIENTEDGE,
        id::PAR_TERMS,
    ));
    params.push(create_child(
        parent,
        combo_class(),
        "",
        (CBS_DROPDOWNLIST as u32) | WS_VSCROLL.0,
        WINDOW_EX_STYLE(0),
        id::PAR_PRESET,
    ));
    for (ctrl, text) in [
        (id::PAR_BTN_APPLY, "应用参数"),
        (id::PAR_BTN_SAVE_PRESET, "保存预设"),
        (id::PAR_BTN_RESET, "恢复默认"),
    ] {
        params.push(create_child(
            parent,
            button_class(),
            text,
            BS_PUSHBUTTON as u32,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    // ---- system settings (Tab 4)
    let group_hwnds = [
        create_child(parent, button_class(), "启动与运行", BS_GROUPBOX_STYLE, WINDOW_EX_STYLE(0), id::SYS_GRP_STARTUP),
        create_child(parent, button_class(), "悬浮窗设置", BS_GROUPBOX_STYLE, WINDOW_EX_STYLE(0), id::SYS_GRP_MINI),
        create_child(parent, button_class(), "局域网与接入网关", BS_GROUPBOX_STYLE, WINDOW_EX_STYLE(0), id::SYS_GRP_NET),
        create_child(parent, button_class(), "图片与文本注入", BS_GROUPBOX_STYLE, WINDOW_EX_STYLE(0), id::SYS_GRP_INJECT),
    ];
    for g in group_hwnds {
        if let Some(gb) = g {
            let prev = unsafe {
                SetWindowLongPtrW(gb, GWLP_WNDPROC, groupbox_wndproc as *const () as isize)
            };
            if prev != 0 && ORIG_GROUPBOX_PROC.load(Ordering::Relaxed) == 0 {
                ORIG_GROUPBOX_PROC.store(prev, Ordering::Relaxed);
            }
        }
        sys.push(g);
    }

    for (ctrl, text) in [
        (id::SYS_AUTOSTART, "开机自动启动（静默到托盘）"),
        (id::SYS_AUTO_ENGINE, "启动时自动运行 ASR 引擎"),
        (id::SYS_SAVE_WAV, "保存最后一段音频 (last.wav)"),
        (id::SYS_MINI_ENABLE, "启用常驻迷你悬浮窗"),
        (id::SYS_GW_ENABLE, "启用 HTTP/WS 网关"),
    ] {
        sys.push(create_child(
            parent,
            button_class(),
            text,
            BS_AUTOCHECKBOX as u32,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    for (ctrl, text) in [
        (id::SYS_MINI_MODE_LBL, "默认形态"),
        (id::SYS_MINI_OPACITY_LBL, "不透明度 (100-255)"),
        (id::SYS_TCP_PORT_LBL, "TCP 端口"),
        (id::SYS_GW_PORT_LBL, "网关端口"),
        (id::SYS_TOKEN_LBL, "访问鉴权 Token"),
        (id::SYS_NET_HINT, "说明：留空为局域网开放；端口或网关开关变更需重启生效"),
        (id::SYS_IMG_MODE_LBL, "收图行为"),
        (id::SYS_TRASH_PUNC_LBL, "短句去标点阈值"),
    ] {
        sys.push(create_child(
            parent,
            static_class(),
            text,
            SINGLE_LINE_STATIC,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    sys.push(create_child(
        parent,
        combo_class(),
        "",
        (CBS_DROPDOWNLIST as u32) | WS_VSCROLL.0,
        WINDOW_EX_STYLE(0),
        id::SYS_MINI_MODE,
    ));
    if let Some(h) = ui.child(id::SYS_MINI_MODE) {
        for label in ["胶囊", "悬浮球"] {
            let w = wide(label);
            unsafe {
                SendMessageW(h, CB_ADDSTRING, WPARAM(0), LPARAM(w.as_ptr() as isize));
            }
        }
    }

    sys.push(create_child(
        parent,
        combo_class(),
        "",
        (CBS_DROPDOWNLIST as u32) | WS_VSCROLL.0,
        WINDOW_EX_STYLE(0),
        id::SYS_IMG_MODE,
    ));
    if let Some(h) = ui.child(id::SYS_IMG_MODE) {
        for label in ["智能检测输入区自动粘贴", "仅存入剪贴板", "总是直接粘贴"] {
            let w = wide(label);
            unsafe {
                SendMessageW(h, CB_ADDSTRING, WPARAM(0), LPARAM(w.as_ptr() as isize));
            }
        }
    }

    for (ctrl, extra) in [
        (id::SYS_MINI_OPACITY, 0u32),
        (id::SYS_TCP_PORT, 0),
        (id::SYS_GW_PORT, 0),
        (id::SYS_TOKEN, ES_PASSWORD_STYLE),
        (id::SYS_TRASH_PUNC, 0),
    ] {
        sys.push(create_child(
            parent,
            edit_class(),
            "",
            WS_BORDER.0 | extra,
            WS_EX_CLIENTEDGE,
            ctrl,
        ));
    }

    for (ctrl, text) in [
        (id::SYS_BTN_OPEN_DIR, "打开配置目录"),
        (id::SYS_BTN_OPEN_CFG, "打开 config.toml"),
        (id::SYS_BTN_SAVE, "保存设置"),
    ] {
        sys.push(create_child(
            parent,
            button_class(),
            text,
            BS_PUSHBUTTON as u32,
            WINDOW_EX_STYLE(0),
            ctrl,
        ));
    }

    ui.tab_controls = [
        monitor.into_iter().flatten().collect(),
        models.into_iter().flatten().collect(),
        params.into_iter().flatten().collect(),
        sys.into_iter().flatten().collect(),
    ];

    if let Some(h) = ui.child(id::MON_HISTORY) {
        unsafe {
            SendMessageW(
                h,
                LVM_SETEXTENDEDLISTVIEWSTYLE,
                WPARAM(0),
                LPARAM((LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER) as isize),
            );
        }
        add_columns(h, &HISTORY_COLUMNS);
    }
    if let Some(h) = ui.child(id::MOD_LIST) {
        unsafe {
            SendMessageW(
                h,
                LVM_SETEXTENDEDLISTVIEWSTYLE,
                WPARAM(0),
                LPARAM((LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER) as isize),
            );
        }
        let d = ui.dpi;
        add_columns(
            h,
            &[
                ("模型", scale(290, d)),
                ("大小", scale(76, d)),
                ("备注", scale(130, d)),
            ],
        );
    }

    apply_font(ui);
    show_tab(ui);

    // The tab control is created before every page control and would otherwise
    // sit on top of them in Z order (new children are placed above older
    // siblings). Push it to the bottom so the page contents always paint over
    // its background.
    // Keep groupboxes behind their inner controls, and keep the tab control
    // at the very bottom so page contents always paint over its background.
    for gid in [
        id::SYS_GRP_STARTUP,
        id::SYS_GRP_MINI,
        id::SYS_GRP_NET,
        id::SYS_GRP_INJECT,
    ] {
        if let Some(gb) = ui.child(gid) {
            unsafe {
                let _ = SetWindowPos(
                    gb,
                    HWND_BOTTOM,
                    0,
                    0,
                    0,
                    0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                );
            }
        }
    }
    if let Some(tabs) = ui.child(id::TABS) {
        unsafe {
            let _ = SetWindowPos(
                tabs,
                HWND_BOTTOM,
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
            );
        }
    }
}

fn add_columns(list: HWND, cols: &[(&str, i32)]) {
    for (i, (title, width)) in cols.iter().enumerate() {
        let mut text: Vec<u16> = title.encode_utf16().chain(std::iter::once(0)).collect();
        let col = LVCOLUMNW {
            mask: LVCOLUMNW_MASK(LVCF_TEXT.0 | LVCF_WIDTH.0 | LVCF_FMT.0),
            fmt: LVCFMT_LEFT,
            cx: *width,
            pszText: windows::core::PWSTR(text.as_mut_ptr()),
            ..Default::default()
        };
        unsafe {
            SendMessageW(
                list,
                LVM_INSERTCOLUMNW,
                WPARAM(i),
                LPARAM(&col as *const LVCOLUMNW as isize),
            );
        }
    }
}

fn all_control_ids() -> Vec<i32> {
    let mut v = vec![
        id::STATUS,
        id::BTN_TOGGLE_INJECT,
        id::BTN_TOGGLE_ENTER,
        id::TABS,
        id::MON_DEVICES,
        id::MON_METER,
        id::MON_LAST,
        id::MON_HISTORY,
        id::MON_TEXT,
        id::MON_BTN_COPY,
        id::MON_BTN_PLAY,
        id::MON_BTN_RERUN,
        id::MON_BTN_SAVE,
        id::MON_BTN_EXPORT,
        id::MON_BTN_CLEAR,
        id::MON_BTN_MIC,
        id::MON_BTN_WAV,
        id::MON_BTN_TOGGLE_HIST,
        id::MOD_LIST,
        id::MOD_NOTE,
        id::MOD_BTN_START,
        id::MOD_BTN_STOP,
        id::MOD_BTN_RESTART,
        id::MOD_BTN_IMPORT,
        id::MOD_BTN_BACKEND,
        id::MOD_BTN_SAVE_NOTE,
        id::MOD_STATUS,
        id::PAR_LANG,
        id::PAR_TEMP,
        id::PAR_BEST_OF,
        id::PAR_BEAM,
        id::PAR_THREADS,
        id::PAR_NF,
        id::PAR_RMS,
        id::PAR_MINVOICE,
        id::PAR_NORM,
        id::PAR_MAXGAIN,
        id::PAR_PROMPT,
        id::PAR_TERMS,
        id::PAR_PRESET,
        id::PAR_BTN_APPLY,
        id::PAR_BTN_SAVE_PRESET,
        id::PAR_BTN_RESET,
        id::PAR_CORRECT,
        id::PAR_PROMPT_LABEL,
        id::PAR_TERMS_LABEL,
        id::SYS_GRP_STARTUP,
        id::SYS_AUTOSTART,
        id::SYS_AUTO_ENGINE,
        id::SYS_SAVE_WAV,
        id::SYS_GRP_MINI,
        id::SYS_MINI_ENABLE,
        id::SYS_MINI_MODE_LBL,
        id::SYS_MINI_MODE,
        id::SYS_MINI_OPACITY_LBL,
        id::SYS_MINI_OPACITY,
        id::SYS_GRP_NET,
        id::SYS_TCP_PORT_LBL,
        id::SYS_TCP_PORT,
        id::SYS_GW_ENABLE,
        id::SYS_GW_PORT_LBL,
        id::SYS_GW_PORT,
        id::SYS_TOKEN_LBL,
        id::SYS_TOKEN,
        id::SYS_NET_HINT,
        id::SYS_GRP_INJECT,
        id::SYS_IMG_MODE_LBL,
        id::SYS_IMG_MODE,
        id::SYS_TRASH_PUNC_LBL,
        id::SYS_TRASH_PUNC,
        id::SYS_BTN_OPEN_DIR,
        id::SYS_BTN_OPEN_CFG,
        id::SYS_BTN_SAVE,
    ];
    v.extend((0..8).map(|i| id::PAR_LABEL + i));
    v
}

fn apply_font(ui: &Ui) {
    for ctrl in all_control_ids() {
        if let Some(h) = ui.child(ctrl) {
            let f = if ctrl == id::STATUS {
                ui.font_bold
            } else {
                ui.font
            };
            unsafe {
                SendMessageW(h, WM_SETFONT, WPARAM(f.0 as usize), LPARAM(1));
            }
        }
    }
}

pub fn make_font(dpi: u32) -> windows::Win32::Graphics::Gdi::HFONT {
    let face = wide("Microsoft YaHei UI");
    unsafe {
        CreateFontW(
            -scale(13, dpi),
            0,
            0,
            0,
            windows::Win32::Graphics::Gdi::FW_NORMAL.0 as i32,
            0,
            0,
            0,
            windows::Win32::Graphics::Gdi::DEFAULT_CHARSET.0 as u32,
            windows::Win32::Graphics::Gdi::OUT_DEFAULT_PRECIS.0 as u32,
            windows::Win32::Graphics::Gdi::CLIP_DEFAULT_PRECIS.0 as u32,
            windows::Win32::Graphics::Gdi::CLEARTYPE_QUALITY.0 as u32,
            windows::Win32::Graphics::Gdi::DEFAULT_PITCH.0 as u32,
            pcwstr(&face),
        )
    }
}

pub fn make_font_bold(dpi: u32) -> windows::Win32::Graphics::Gdi::HFONT {
    let face = wide("Microsoft YaHei UI");
    unsafe {
        CreateFontW(
            -scale(13, dpi),
            0,
            0,
            0,
            windows::Win32::Graphics::Gdi::FW_SEMIBOLD.0 as i32,
            0,
            0,
            0,
            windows::Win32::Graphics::Gdi::DEFAULT_CHARSET.0 as u32,
            windows::Win32::Graphics::Gdi::OUT_DEFAULT_PRECIS.0 as u32,
            windows::Win32::Graphics::Gdi::CLIP_DEFAULT_PRECIS.0 as u32,
            windows::Win32::Graphics::Gdi::CLEARTYPE_QUALITY.0 as u32,
            windows::Win32::Graphics::Gdi::DEFAULT_PITCH.0 as u32,
            pcwstr(&face),
        )
    }
}

// ---------------------------------------------------------------- refresh

/// Starts a background probe of the LAN address when the cached value is stale.
/// `lan_address()` enumerates adapters and can stall for seconds on some
/// machines, so the message loop only ever reads `ui.lan_ip`.
fn refresh_lan_async(ui: &mut Ui) {
    if ui.lan_inflight {
        return;
    }
    if let Some(at) = ui.lan_polled {
        if at.elapsed() < LAN_POLL_INTERVAL {
            return;
        }
    }
    ui.lan_inflight = true;
    ui.lan_polled = Some(Instant::now());
    let target = ui.hwnd.0 as usize;
    std::thread::spawn(move || {
        let ip = crate::net::lan_address();
        push_completion(target, Completion::Lan(ip));
    });
}

/// Starts a background `nvidia-smi` probe when the cached VRAM reading is stale.
fn refresh_vram_async(ui: &mut Ui) {
    if ui.vram_inflight {
        return;
    }
    if let Some(at) = ui.vram_polled {
        if at.elapsed() < VRAM_POLL_INTERVAL {
            return;
        }
    }
    ui.vram_inflight = true;
    ui.vram_polled = Some(Instant::now());
    let target = ui.hwnd.0 as usize;
    std::thread::spawn(move || {
        let reading = engine::gpu_memory();
        push_completion(target, Completion::Vram(reading));
    });
}

/// Applies every queued background result addressed to this window. Runs on
/// the UI thread in response to `MSG_UI_DONE`.
fn drain_completions(ui: &mut Ui) {
    let mine = ui.hwnd.0 as usize;
    let queued: Vec<(usize, Completion)> = {
        let mut q = completions().lock().unwrap_or_else(|e| e.into_inner());
        q.drain(..).collect()
    };
    let mut touched = false;
    for (target, completion) in queued {
        if target != mine {
            continue;
        }
        touched = true;
        match completion {
            Completion::Lan(ip) => {
                ui.lan_ip = ip;
                ui.lan_inflight = false;
                ui.lan_polled = Some(Instant::now());
            }
            Completion::Vram(reading) => {
                ui.vram = reading;
                ui.vram_inflight = false;
                ui.vram_polled = Some(Instant::now());
            }
            Completion::Export(result) => match result {
                Ok(report) => ui.state.set_last_inject(format!(
                    "已导出 {} 条样本到 {}",
                    report.samples,
                    report.dir.display()
                )),
                Err(e) => ui.state.set_last_inject(e),
            },
            Completion::ModelImported(result) => {
                match result {
                    Ok(dest) => ui
                        .state
                        .set_last_inject(format!("已导入 {}", dest.display())),
                    Err(e) => ui.state.set_last_inject(e),
                }
                refresh_models(ui);
            }
            Completion::EngineStopped(result) => match result {
                Ok(()) => ui.state.set_last_inject("ASR 服务已停止"),
                Err(e) => ui.state.set_last_inject(e),
            },
        }
    }
    if touched {
        refresh_status(ui);
    }
}

/// Copies the selected history record's transcript into the editor. Called
/// from `WM_NOTIFY` when a list row becomes selected.
fn sync_selected_text(ui: &Ui, lparam: LPARAM) {
    let nm = lparam.0 as *const NMLISTVIEW;
    if nm.is_null() {
        return;
    }
    let nm = unsafe { &*nm };
    let became_selected = (nm.uChanged.0 & LVIF_STATE.0) != 0
        && (nm.uNewState & LVIS_SELECTED.0) != 0
        && (nm.uOldState & LVIS_SELECTED.0) == 0;
    if !became_selected || nm.iItem < 0 {
        return;
    }
    if let Some(text) = ui.state.store.text_at(nm.iItem as usize) {
        ui.set_text(id::MON_TEXT, &text);
    }
}

fn refresh_status(ui: &mut Ui) {
    // The two slow probes run on workers; here we only kick them off when
    // their cached values are stale and then render from the cache.
    refresh_lan_async(ui);
    if ui.tab == 1 {
        refresh_vram_async(ui);
    }

    let st = &ui.state;
    if ui.mic.is_none() {
        st.reconcile_phase();
    }
    let cfg = st.config();
    let engine = st.engine.status();
    let dev = st.device_snapshot();
    let lv = st.level();

    let net_listening = st.is_net_listening();
    let model = if engine.model.is_empty() {
        "未选模型"
    } else {
        short_model_name(&engine.model)
    };
    let phase = if !lv.phase.is_empty() {
        lv.phase.as_str()
    } else if dev.recording > 0 {
        "录音中"
    } else if engine.running {
        "空闲"
    } else {
        ""
    };
    let text = format_top_status_text(
        net_listening,
        engine.running,
        dev.sessions.len(),
        model,
        phase,
        st.config_error().is_some(),
    );
    let hwnd = ui.hwnd;
    set_cached_text(hwnd, id::STATUS, &mut ui.cached_status, &text);
    set_cached_text(
        hwnd,
        id::BTN_TOGGLE_INJECT,
        &mut ui.cached_inject_btn,
        if st.toggles.auto_inject() {
            "自动上屏: 开"
        } else {
            "自动上屏: 关"
        },
    );
    set_cached_text(
        hwnd,
        id::BTN_TOGGLE_ENTER,
        &mut ui.cached_enter_btn,
        if st.toggles.auto_enter() {
            "回车: 开"
        } else {
            "回车: 关"
        },
    );

    let lan = if ui.lan_ip.is_empty() {
        "…".to_string()
    } else {
        ui.lan_ip.clone()
    };
    let listen_label = if cfg.gateway_enabled {
        format!("{lan}:{} / HTTP {}", cfg.listen_port, cfg.gateway_port)
    } else {
        format!("{lan}:{}", cfg.listen_port)
    };
    let idle_listen_label = if cfg.gateway_enabled {
        format!("TCP {} / HTTP {}", cfg.listen_port, cfg.gateway_port)
    } else {
        format!("TCP {}", cfg.listen_port)
    };

    // Monitor tab live text (denoised single-line summaries; full diagnostics
    // live in hover tooltips so nothing gets harshly truncated at default width).
    let device_line = format_device_summary(&dev, &idle_listen_label);
    set_cached_text(hwnd, id::MON_DEVICES, &mut ui.cached_devices, &device_line);

    let meter_mode = if lv.phase == "录音中" || dev.recording > 0 {
        MeterMode::Recording
    } else if lv.phase == "推理中" {
        MeterMode::Processing
    } else {
        MeterMode::Idle
    };
    if let Some(meter) = ui.child(id::MON_METER) {
        update_meter(meter, lv.rms, meter_mode);
    }

    let hist_label = if ui.history_expanded {
        format!("收起历史 ({})", ui.history_count)
    } else {
        format!("展开历史 ({})", ui.history_count)
    };
    set_cached_text(
        hwnd,
        id::MON_BTN_TOGGLE_HIST,
        &mut ui.cached_hist_btn,
        &hist_label,
    );

    let last = st.last_inject();
    let last_detail = st.last_inject_detail();
    let engine_note = if engine.running {
        format!("{} · 端口 {}", engine.backend.label(), engine.port)
    } else if engine.last_error.is_empty() {
        "服务未启动".to_string()
    } else {
        engine.last_error.clone()
    };
    let last_line = if !last.is_empty() {
        format!("最近: {last}")
    } else if !engine.running && !engine.last_error.is_empty() {
        format!("状态: {}", engine.last_error)
    } else {
        "最近: 暂无识别结果".to_string()
    };
    set_cached_text(hwnd, id::MON_LAST, &mut ui.cached_last, &last_line);

    // Hover tooltips carry the full technical diagnostics.
    let status_tip = format!(
        "AgentDeck {}\n后端: {} · 端口 {}\n模型: {}\n监听: {}\n运行: {}",
        if engine.running { "就绪" } else { "已停止" },
        engine.backend.label(),
        engine.port,
        if engine.model.is_empty() {
            "未选模型"
        } else {
            &engine.model
        },
        listen_label,
        crate::state::uptime_label(st.started_at),
    );
    let dev_tip = format!(
        "监听: {}\n{}",
        listen_label,
        crate::net::device_lines(st).join("\n")
    );
    let last_tip = if last_detail.is_empty() {
        format!("监听: {listen_label}\n{engine_note}")
    } else {
        format!("{last_detail}\n监听: {listen_label}\n{engine_note}")
    };
    set_control_tooltip(
        ui.tooltip,
        ui.hwnd,
        ui.child(id::STATUS),
        &mut ui.tip_status,
        &status_tip,
    );
    set_control_tooltip(
        ui.tooltip,
        ui.hwnd,
        ui.child(id::MON_DEVICES),
        &mut ui.tip_devices,
        &dev_tip,
    );
    set_control_tooltip(
        ui.tooltip,
        ui.hwnd,
        ui.child(id::MON_LAST),
        &mut ui.tip_last,
        &last_tip,
    );

    // Persistent mini window vs legacy transient overlay (never stack both).
    let ev = st.last_inject_event();
    let (key_pulse_seq, key_pulse_at) = st.last_key_pulse();
    if let Some(mini) = ui.mini.as_mut() {
        let mini_tip = format_mini_tooltip(
            net_listening,
            engine.running,
            &dev,
            &lv.phase,
            &listen_label,
            model,
            &last,
        );
        mini.update(super::mini_window::MiniUpdateInput {
            enabled: cfg.mini_window_enabled,
            mode: cfg.mini_window_mode,
            opacity: cfg.mini_window_opacity,
            net_listening,
            engine_running: engine.running,
            device_count: dev.sessions.len(),
            recording: dev.recording > 0,
            phase: &lv.phase,
            level: lv.rms,
            event_seq: ev.seq,
            event_ok: ev.ok,
            event_is_error: ev.is_error,
            event_short: &ev.short,
            event_preview: &ev.preview,
            event_flash_ms: ev.flash_ms,
            key_pulse_seq,
            key_pulse_at,
            auto_inject: st.toggles.auto_inject(),
            auto_enter: st.toggles.auto_enter(),
            tooltip: &mini_tip,
        });
    }
    if let Some(overlay) = ui.overlay.as_mut() {
        let show_legacy = cfg.overlay_enabled && !cfg.mini_window_enabled;
        overlay.update_from_status(show_legacy, &lv.phase, lv.rms, &last);
    }

    // Model tab status: 4 crisp non-clipping lines.
    if ui.tab == 1 {
        let vram = if let Some((used_mib, total_mib, gpu)) = ui.vram.clone() {
            let short_gpu = compact_gpu_name(&gpu);
            format!(
                "{:.1} / {:.1} GB ({short_gpu})",
                used_mib as f64 / 1024.0,
                total_mib as f64 / 1024.0
            )
        } else if ui.vram_inflight {
            "查询中…".to_string()
        } else {
            "不可用".to_string()
        };
        let tail = st.engine.log_tail();
        let tail_line = tail
            .iter()
            .rev()
            .find(|l| !l.trim().is_empty())
            .map(|l| truncate_chars(l.trim(), 58))
            .unwrap_or_else(|| "暂无日志".to_string());
        let backend_label = match st.config().asr_backend {
            crate::config::AsrBackend::Whisper => "后端: whisper",
            crate::config::AsrBackend::Llama => "后端: llama",
        };
        ui.set_text(id::MOD_BTN_BACKEND, backend_label);
        let model_label = if engine.model.is_empty() {
            "未选模型"
        } else {
            short_model_name(&engine.model)
        };
        ui.set_text(
            id::MOD_STATUS,
            &format!(
                "服务: {} · {}\n端口: {} · 模型: {}\n显存: {}\n日志: {}",
                if engine.running { "运行中" } else { "已停止" },
                engine.backend.label(),
                engine.port,
                model_label,
                vram,
                tail_line,
            ),
        );
    }
}

fn refresh_history(ui: &mut Ui) {
    let records = ui.state.store.list_summaries();
    ui.history_count = records.len();
    let Some(list) = ui.child(id::MON_HISTORY) else {
        return;
    };
    // Redraw once after the bulk delete/insert instead of after every row.
    unsafe {
        SendMessageW(list, WM_SETREDRAW, WPARAM(0), LPARAM(0));
        SendMessageW(list, LVM_DELETEALLITEMS, WPARAM(0), LPARAM(0));
    }
    for (i, rec) in records.iter().enumerate() {
        let cells = [
            rec.time_label(),
            rec.origin.clone(),
            crate::audio::format_duration(rec.audio_ms),
            format!("{}ms", rec.elapsed_ms),
            if rec.err.is_empty() {
                rec.text.replace(['\r', '\n'], " ")
            } else {
                format!("[失败] {}", rec.err.replace(['\r', '\n'], " "))
            },
        ];
        insert_row(list, i, &cells, rec.id);
    }
    unsafe {
        SendMessageW(list, WM_SETREDRAW, WPARAM(1), LPARAM(0));
        let _ = InvalidateRect(list, None, true);
    }
    size_history_columns(ui, scale(BASE_W - 40, ui.dpi), ui.dpi);
}

fn insert_row(list: HWND, index: usize, cells: &[String], record_id: u64) {
    let mut first: Vec<u16> = cells[0].encode_utf16().chain(std::iter::once(0)).collect();
    let item = LVITEMW {
        // LVIF_PARAM is required for `lParam` to be stored; without it the row
        // id was silently dropped by the list view.
        mask: LVIF_TEXT | LVIF_PARAM,
        iItem: index as i32,
        iSubItem: 0,
        pszText: windows::core::PWSTR(first.as_mut_ptr()),
        lParam: LPARAM(record_id as isize),
        ..Default::default()
    };
    let row = unsafe {
        SendMessageW(
            list,
            LVM_INSERTITEMW,
            WPARAM(0),
            LPARAM(&item as *const LVITEMW as isize),
        )
        .0
    };
    if row < 0 {
        return;
    }
    for (sub, text) in cells.iter().enumerate().skip(1) {
        let mut buf: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
        let sub_item = LVITEMW {
            iSubItem: sub as i32,
            pszText: windows::core::PWSTR(buf.as_mut_ptr()),
            ..Default::default()
        };
        unsafe {
            SendMessageW(
                list,
                LVM_SETITEMTEXTW,
                WPARAM(row as usize),
                LPARAM(&sub_item as *const LVITEMW as isize),
            );
        }
    }
}

fn refresh_models(ui: &mut Ui) {
    let cfg = ui.state.config();
    let dir = std::path::PathBuf::from(&cfg.model_dir);
    let mut models = engine::scan_models(&dir).unwrap_or_default();
    // Notes live in the config so they survive a restart.
    for m in models.iter_mut() {
        if let Some(n) = cfg
            .presets
            .iter()
            .find(|p| p.name == format!("note:{}", m.name))
        {
            m.note = n.initial_prompt.clone();
        }
    }
    ui.models = models;

    let Some(list) = ui.child(id::MOD_LIST) else {
        return;
    };
    unsafe {
        SendMessageW(list, WM_SETREDRAW, WPARAM(0), LPARAM(0));
        SendMessageW(list, LVM_DELETEALLITEMS, WPARAM(0), LPARAM(0));
    }
    for (i, m) in ui.models.iter().enumerate() {
        insert_row(
            list,
            i,
            &[m.name.clone(), m.size_label(), m.note.clone()],
            i as u64,
        );
    }
    unsafe {
        SendMessageW(list, WM_SETREDRAW, WPARAM(1), LPARAM(0));
        let _ = InvalidateRect(list, None, true);
    }
    size_model_columns(ui, scale(BASE_W - 40, ui.dpi), ui.dpi);
}

fn selected_model_index(ui: &Ui) -> Option<usize> {
    let list = ui.child(id::MOD_LIST)?;
    let sel = unsafe {
        SendMessageW(
            list,
            windows::Win32::UI::Controls::LVM_GETNEXTITEM,
            WPARAM(usize::MAX),
            LPARAM(windows::Win32::UI::Controls::LVNI_SELECTED as isize),
        )
        .0
    };
    if sel < 0 {
        None
    } else {
        Some(sel as usize)
    }
}

fn selected_record_id(ui: &Ui) -> Option<u64> {
    let list = ui.child(id::MON_HISTORY)?;
    let sel = unsafe {
        SendMessageW(
            list,
            windows::Win32::UI::Controls::LVM_GETNEXTITEM,
            WPARAM(usize::MAX),
            LPARAM(windows::Win32::UI::Controls::LVNI_SELECTED as isize),
        )
        .0
    };
    if sel < 0 {
        return None;
    }
    ui.state.store.id_at(sel as usize)
}

fn load_config_into_controls(ui: &mut Ui) {
    let cfg = ui.state.config();
    let lang_index = match cfg.asr.language.as_str() {
        "en" => 1,
        "auto" => 2,
        _ => 0,
    };
    ui.combo_set(id::PAR_LANG, lang_index);
    ui.set_text(id::PAR_TEMP, &format!("{:.2}", cfg.asr.temperature));
    ui.set_text(id::PAR_BEST_OF, &cfg.asr.best_of.to_string());
    ui.set_text(id::PAR_BEAM, &cfg.asr.beam_size.to_string());
    ui.set_text(id::PAR_THREADS, &cfg.asr.threads.to_string());
    ui.set_text(id::PAR_RMS, &format!("{:.4}", cfg.asr.silence_rms));
    ui.set_text(
        id::PAR_MINVOICE,
        &format!("{:.2}", cfg.asr.min_voice_seconds),
    );
    ui.set_text(id::PAR_MAXGAIN, &format!("{:.1}", cfg.asr.max_gain));
    ui.set_checked(id::PAR_NORM, cfg.asr.normalize);
    ui.set_checked(id::PAR_NF, cfg.asr.no_fallback);
    ui.set_checked(id::PAR_CORRECT, cfg.asr.apply_corrections);
    ui.set_text(id::PAR_PROMPT, &cfg.asr.initial_prompt);
    ui.set_text(id::PAR_TERMS, &correct::format_rules(&cfg.corrections));

    if let Some(h) = ui.child(id::PAR_PRESET) {
        // Rebuild from scratch: the combo still holds the entries from the
        // previous load, and appending again duplicated the whole list on every
        // save/reset. Model notes share `presets` but are not decode presets, so
        // remember which config index each visible row maps to.
        unsafe {
            SendMessageW(h, CB_RESETCONTENT, WPARAM(0), LPARAM(0));
        }
        ui.preset_indices.clear();
        for (index, p) in cfg.presets.iter().enumerate() {
            if p.name.starts_with("note:") {
                continue;
            }
            let w = wide(&p.name);
            unsafe {
                SendMessageW(h, CB_ADDSTRING, WPARAM(0), LPARAM(w.as_ptr() as isize));
            }
            ui.preset_indices.push(index);
        }
        let sel = if ui.preset_indices.is_empty() {
            usize::MAX
        } else {
            0
        };
        unsafe {
            SendMessageW(h, CB_SETCURSEL, WPARAM(sel), LPARAM(0));
        }
    }
}

// ---------------------------------------------------------------- commands

fn on_command(ui: &mut Ui, ctrl: i32, code: u32) {
    // Buttons report BN_CLICKED; combo boxes also send focus, dropdown and
    // closeup notifications under the same control id. Filter on the
    // notification code so those never re-run an action (e.g. reloading the
    // preset every time the list closes).
    let clicked = code == BN_CLICKED;
    let selection_changed = code == CBN_SELCHANGE;
    match ctrl {
        id::BTN_TOGGLE_INJECT if clicked => {
            let next = !ui.state.toggles.auto_inject();
            ui.state.toggles.set_auto_inject(next);
            let _ = ui.state.mutate_config(|c| c.auto_inject = next);
            ui.state.notify_state_changed();
            refresh_status(ui);
        }
        id::BTN_TOGGLE_ENTER if clicked => {
            let next = !ui.state.toggles.auto_enter();
            ui.state.toggles.set_auto_enter(next);
            let _ = ui.state.mutate_config(|c| c.auto_enter = next);
            ui.state.notify_state_changed();
            refresh_status(ui);
        }
        id::MON_BTN_MIC if clicked => toggle_mic(ui),
        id::MON_BTN_WAV if clicked => import_wav(ui),
        id::MON_BTN_TOGGLE_HIST if clicked => {
            ui.history_expanded = !ui.history_expanded;
            show_tab(ui);
            resize_for_current_view(ui);
            relayout(ui);
            refresh_status(ui);
        }
        id::MON_BTN_EXPORT if clicked => export_samples(ui),
        id::MON_BTN_CLEAR if clicked => {
            ui.state.store.clear();
            ui.set_text(id::MON_TEXT, "");
            refresh_history(ui);
        }
        id::MON_BTN_COPY if clicked => copy_selected(ui),
        id::MON_BTN_PLAY if clicked => play_selected(ui),
        id::MON_BTN_RERUN if clicked => rerun_selected(ui),
        id::MON_BTN_SAVE if clicked => save_correction(ui),
        id::MOD_BTN_START if clicked => start_engine(ui),
        id::MOD_BTN_STOP if clicked => stop_engine(ui),
        id::MOD_BTN_RESTART if clicked => restart_engine(ui),
        id::MOD_BTN_IMPORT if clicked => import_model(ui),
        id::MOD_BTN_BACKEND if clicked => toggle_backend(ui),
        id::MOD_BTN_SAVE_NOTE if clicked => save_note(ui),
        id::PAR_BTN_APPLY if clicked => apply_params(ui),
        id::PAR_BTN_SAVE_PRESET if clicked => save_preset(ui),
        id::PAR_BTN_RESET if clicked => {
            let cfg = crate::config::Config::default();
            let _ = ui.state.set_config(cfg);
            load_config_into_controls(ui);
            load_system_settings_into_controls(ui);
        }
        id::PAR_PRESET if selection_changed => load_preset(ui),
        id::SYS_BTN_OPEN_DIR if clicked => {
            let dir = crate::config::Config::base_dir();
            open_shell_target(&dir);
        }
        id::SYS_BTN_OPEN_CFG if clicked => {
            let cfg_path = crate::config::Config::config_path();
            if !cfg_path.exists() {
                let _ = ui.state.config().save(&cfg_path);
            }
            open_shell_target(&cfg_path);
        }
        id::SYS_BTN_SAVE if clicked => save_system_settings(ui),
        _ => {}
    }
}

fn compact_gpu_name(gpu: &str) -> String {
    let mut s = gpu.trim().to_string();
    for prefix in ["NVIDIA GeForce ", "NVIDIA ", "AMD Radeon "] {
        if let Some(rest) = s.strip_prefix(prefix) {
            s = rest.to_string();
            break;
        }
    }
    s = s.replace(" Laptop GPU", "").replace(" GPU", "");
    truncate_chars(&s, 22)
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    let clean = s.replace(['\r', '\n'], " ");
    let trimmed = clean.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let head: String = trimmed.chars().take(max_chars).collect();
        format!("{head}…")
    }
}

fn open_shell_target(path: &std::path::Path) {
    #[link(name = "shell32")]
    extern "system" {
        fn ShellExecuteW(
            hwnd: HWND,
            operation: *const u16,
            file: *const u16,
            parameters: *const u16,
            directory: *const u16,
            show_cmd: i32,
        ) -> isize;
    }
    let op = wide("open");
    let target = wide(&path.to_string_lossy());
    unsafe {
        ShellExecuteW(
            HWND::default(),
            op.as_ptr(),
            target.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            1,
        );
    }
}

fn load_system_settings_into_controls(ui: &mut Ui) {
    let cfg = ui.state.config();
    // Reflect the real Windows registry state whenever the System tab loads.
    let reg_autostart = crate::win::autostart::is_enabled();
    ui.set_checked(id::SYS_AUTOSTART, reg_autostart);
    ui.set_checked(id::SYS_AUTO_ENGINE, cfg.autostart_engine);
    ui.set_checked(id::SYS_SAVE_WAV, cfg.save_last_wav);
    ui.set_checked(id::SYS_MINI_ENABLE, cfg.mini_window_enabled);
    let mode_idx = match cfg.mini_window_mode {
        crate::config::MiniWindowMode::Pill => 0,
        crate::config::MiniWindowMode::Ball => 1,
    };
    ui.combo_set(id::SYS_MINI_MODE, mode_idx);
    ui.set_text(id::SYS_MINI_OPACITY, &cfg.mini_window_opacity.to_string());
    ui.set_text(id::SYS_TCP_PORT, &cfg.listen_port.to_string());
    ui.set_checked(id::SYS_GW_ENABLE, cfg.gateway_enabled);
    ui.set_text(id::SYS_GW_PORT, &cfg.gateway_port.to_string());
    ui.set_text(id::SYS_TOKEN, &cfg.auth_token);
    let img_idx = match cfg.image_paste_mode.as_str() {
        "clipboard_only" => 1,
        "always_paste" => 2,
        _ => 0,
    };
    ui.combo_set(id::SYS_IMG_MODE, img_idx);
    ui.set_text(id::SYS_TRASH_PUNC, &cfg.trash_punc_thresh.to_string());
}

fn save_system_settings(ui: &mut Ui) {
    let prev = ui.state.config();
    let autostart = ui.checked(id::SYS_AUTOSTART);
    let autostart_engine = ui.checked(id::SYS_AUTO_ENGINE);
    let save_last_wav = ui.checked(id::SYS_SAVE_WAV);
    let mini_enabled = ui.checked(id::SYS_MINI_ENABLE);
    let mini_mode = match ui.combo_index(id::SYS_MINI_MODE) {
        1 => crate::config::MiniWindowMode::Ball,
        _ => crate::config::MiniWindowMode::Pill,
    };
    let opacity = ui
        .text(id::SYS_MINI_OPACITY)
        .trim()
        .parse::<u8>()
        .unwrap_or(prev.mini_window_opacity)
        .clamp(100, 255);
    let listen_port = ui
        .text(id::SYS_TCP_PORT)
        .trim()
        .parse::<u16>()
        .ok()
        .filter(|&p| p > 0)
        .unwrap_or(prev.listen_port);
    let gateway_enabled = ui.checked(id::SYS_GW_ENABLE);
    let gateway_port = ui
        .text(id::SYS_GW_PORT)
        .trim()
        .parse::<u16>()
        .ok()
        .filter(|&p| p > 0)
        .unwrap_or(prev.gateway_port);
    let auth_token = ui.text(id::SYS_TOKEN).trim().to_string();
    let image_paste_mode = match ui.combo_index(id::SYS_IMG_MODE) {
        1 => "clipboard_only".to_string(),
        2 => "always_paste".to_string(),
        _ => "auto".to_string(),
    };
    let trash_punc_thresh = ui
        .text(id::SYS_TRASH_PUNC)
        .trim()
        .parse::<usize>()
        .unwrap_or(prev.trash_punc_thresh)
        .min(64);

    let restart_needed = listen_port != prev.listen_port
        || gateway_enabled != prev.gateway_enabled
        || gateway_port != prev.gateway_port;

    let mut reg_err = None;
    if let Err(e) = crate::win::autostart::set_enabled(autostart) {
        reg_err = Some(e);
    }

    let save_res = ui.state.mutate_config(|c| {
        c.launch_at_startup = autostart;
        c.autostart_engine = autostart_engine;
        c.save_last_wav = save_last_wav;
        c.mini_window_enabled = mini_enabled;
        c.mini_window_mode = mini_mode;
        c.mini_window_opacity = opacity;
        c.listen_port = listen_port;
        c.gateway_enabled = gateway_enabled;
        c.gateway_port = gateway_port;
        c.auth_token = auth_token;
        c.image_paste_mode = image_paste_mode;
        c.trash_punc_thresh = trash_punc_thresh;
    });

    match (save_res, reg_err) {
        (Err(e), _) => ui.state.set_last_inject(format!("保存系统设置失败: {e}")),
        (Ok(()), Some(e)) => ui
            .state
            .set_last_inject(format!("设置已保存，但开机自启更新失败: {e}")),
        (Ok(()), None) => {
            if restart_needed {
                ui.state.set_last_inject("系统设置已保存（端口或网关变更重启后生效）");
                let title = wide("系统设置");
                let body = wide("设置已保存。\n\nTCP 端口、网关开关或网关端口已变更，重启 AgentDeck 后生效。");
                unsafe {
                    windows::Win32::UI::WindowsAndMessaging::MessageBoxW(
                        ui.hwnd,
                        pcwstr(&body),
                        pcwstr(&title),
                        windows::Win32::UI::WindowsAndMessaging::MB_OK
                            | windows::Win32::UI::WindowsAndMessaging::MB_ICONINFORMATION,
                    );
                }
            } else {
                ui.state.set_last_inject("系统设置已保存并生效");
            }
        }
    }
    load_system_settings_into_controls(ui);
    ui.state.notify_state_changed();
    refresh_status(ui);
}

/// Applies the selected preset's decode settings to the parameter fields.
/// Nothing is persisted until "应用参数" is pressed, so browsing presets never
/// silently rewrites config.toml.
fn load_preset(ui: &mut Ui) {
    let Some(h) = ui.child(id::PAR_PRESET) else {
        return;
    };
    let sel = unsafe { SendMessageW(h, CB_GETCURSEL, WPARAM(0), LPARAM(0)).0 };
    if sel < 0 {
        return;
    }
    let cfg = ui.state.config();
    // The visible rows skip `note:` entries, so map the row back to its config
    // index instead of using the row number directly.
    let Some(&index) = ui.preset_indices.get(sel as usize) else {
        return;
    };
    let Some(preset) = cfg.presets.get(index) else {
        return;
    };
    if preset.name.starts_with("note:") {
        // Model notes share the preset table but are not decode settings.
        return;
    }
    let lang_index = match preset.language.as_str() {
        "en" => 1,
        "auto" => 2,
        _ => 0,
    };
    ui.combo_set(id::PAR_LANG, lang_index);
    ui.set_text(id::PAR_TEMP, &format!("{:.2}", preset.temperature));
    ui.set_text(id::PAR_BEST_OF, &preset.best_of.to_string());
    ui.set_text(id::PAR_BEAM, &preset.beam_size.to_string());
    ui.set_checked(id::PAR_NF, preset.no_fallback);
    ui.set_text(id::PAR_PROMPT, &preset.initial_prompt);
    ui.state
        .set_last_inject(format!("已载入预设「{}」，按「应用参数」生效", preset.name));
}

fn toggle_mic(ui: &mut Ui) {
    if ui.mic.is_some() {
        let pcm = ui.mic.as_mut().map(|m| m.end()).unwrap_or_default();
        ui.mic = None;
        ui.set_text(id::MON_BTN_MIC, "本机测试麦");
        if pcm.is_empty() {
            ui.state.set_last_inject("本机录音为空");
            return;
        }
        let state = ui.state.clone();
        std::thread::spawn(move || {
            let pipe = crate::pipeline::Pipeline::new(state.clone());
            pipe.run(
                &pcm,
                crate::win::mic::SAMPLE_RATE,
                crate::win::mic::CHANNELS,
                "mic",
                "本机麦克风",
            );
            state.notify(Notify::History);
        });
        return;
    }

    if !crate::win::mic::mic_available() {
        ui.state
            .set_last_inject("系统没有可用的录音设备（本机测试麦不可用，可改用「导入 WAV」）");
        return;
    }

    match crate::win::mic::MicCapture::start() {
        Ok(mut cap) => match cap.begin() {
            Ok(_) => {
                ui.mic = Some(cap);
                ui.set_text(id::MON_BTN_MIC, "停止录音");
                ui.state.set_last_inject("本机录音中…再点一次结束");
            }
            Err(e) => ui.state.set_last_inject(e),
        },
        Err(e) => ui.state.set_last_inject(e),
    }
}

fn import_wav(ui: &mut Ui) {
    let Some(path) = crate::win::dialog::pick_wav(ui.hwnd) else {
        return;
    };
    let state = ui.state.clone();
    std::thread::spawn(move || {
        let pipe = crate::pipeline::Pipeline::new(state.clone());
        match pipe.run_wav_file(std::path::Path::new(&path)) {
            Ok(out) if out.skipped => state.set_last_inject(out.reason),
            Ok(_) => {}
            Err(e) => state.set_last_inject(e),
        }
        state.notify(Notify::History);
    });
}

fn export_samples(ui: &mut Ui) {
    let cfg = ui.state.config();
    let dir = cfg.export_dir();
    // Writing every WAV and both metadata files can take a while; run it on a
    // worker and report back through the completion queue.
    let state = ui.state.clone();
    let target = ui.hwnd.0 as usize;
    ui.state.set_last_inject("正在导出微调样本…");
    std::thread::spawn(move || {
        let records = state.store.list();
        let result = crate::store::export_samples(&dir, &records);
        push_completion(target, Completion::Export(result));
    });
    refresh_status(ui);
}

fn copy_selected(ui: &mut Ui) {
    let Some(id) = selected_record_id(ui) else {
        ui.state.set_last_inject("先在历史里选一条记录");
        return;
    };
    let Some(rec) = ui.state.store.get(id) else {
        return;
    };
    if crate::win::inject::write_text(ui.hwnd, &rec.text) {
        ui.state.set_last_inject("已复制到剪贴板");
    } else {
        ui.state.set_last_inject("复制失败：剪贴板被占用");
    }
}

fn play_selected(ui: &mut Ui) {
    let Some(id) = selected_record_id(ui) else {
        ui.state.set_last_inject("先在历史里选一条记录");
        return;
    };
    let Some(rec) = ui.state.store.get(id) else {
        return;
    };
    let pcm = rec.pcm.clone();
    std::thread::spawn(move || {
        let _ = crate::win::mic::play_pcm(&pcm, rec.rate, rec.channels);
    });
}

fn rerun_selected(ui: &mut Ui) {
    let Some(id) = selected_record_id(ui) else {
        ui.state.set_last_inject("先在历史里选一条记录");
        return;
    };
    let state = ui.state.clone();
    std::thread::spawn(move || {
        let pipe = crate::pipeline::Pipeline::new(state.clone());
        match pipe.rerun(id) {
            Ok(rec) => state.set_last_inject(format!("重跑: {}", rec.text)),
            Err(e) => state.set_last_inject(e),
        }
        state.notify(Notify::History);
    });
}

fn save_correction(ui: &mut Ui) {
    let Some(id) = selected_record_id(ui) else {
        ui.state.set_last_inject("先在历史里选一条记录");
        return;
    };
    let text = ui.text(id::MON_TEXT);
    if ui.state.store.set_text(id, &text) {
        ui.state.set_last_inject("修正已保存，可导出为微调样本");
        refresh_history(ui);
    }
}

fn toggle_backend(ui: &mut Ui) {
    use crate::config::AsrBackend;
    let next = match ui.state.config().asr_backend {
        AsrBackend::Whisper => AsrBackend::Llama,
        AsrBackend::Llama => AsrBackend::Whisper,
    };
    let _ = ui.state.mutate_config(|c| c.asr_backend = next);
    ui.state.set_last_inject(format!(
        "默认后端已切为 {}，选中模型后点「重启服务」生效",
        next.label()
    ));
    refresh_status(ui);
}

fn start_engine(ui: &mut Ui) {
    let cfg = ui.state.config();
    let Some(idx) = selected_model_index(ui) else {
        ui.state.set_last_inject("先在列表里选一个模型");
        return;
    };
    let Some(model) = ui.models.get(idx).cloned() else {
        return;
    };
    let backend = crate::config::AsrBackend::for_model_name(&model.name);
    let _ = ui.state.mutate_config(|c| {
        c.asr_backend = backend;
        c.asr.model = model.name.clone();
    });
    let exe = cfg.server_exe_for(backend);
    let settings = cfg.asr.clone();
    let engine = ui.state.engine.clone();
    let state = ui.state.clone();

    std::thread::spawn(move || {
        match engine.start_with_backend(backend, &exe, &model, &settings) {
            Ok(()) => {
                state.set_last_inject(format!("正在加载 {} ({}) …", model.name, backend.label()));
                let ready = engine.wait_ready(std::time::Duration::from_secs(120));
                state.set_last_inject(if ready {
                    format!("ASR 服务就绪: {} ({})", model.name, backend.label())
                } else {
                    "ASR 服务启动超时".into()
                });
            }
            Err(e) => state.set_last_inject(e),
        }
        state.notify(Notify::Status);
    });
    ui.state
        .set_last_inject(format!("正在启动 {}…", backend.label()));
}

fn restart_engine(ui: &mut Ui) {
    let cfg = ui.state.config();
    let Some(idx) = selected_model_index(ui) else {
        ui.state.set_last_inject("先在列表里选一个模型");
        return;
    };
    let Some(model) = ui.models.get(idx).cloned() else {
        return;
    };
    let backend = crate::config::AsrBackend::for_model_name(&model.name);
    let _ = ui.state.mutate_config(|c| {
        c.asr_backend = backend;
        c.asr.model = model.name.clone();
    });
    let exe = cfg.server_exe_for(backend);
    let settings = cfg.asr.clone();
    let engine = ui.state.engine.clone();
    let state = ui.state.clone();
    std::thread::spawn(move || {
        match engine.restart_with_backend(backend, &exe, &model, &settings) {
            Ok(()) => {
                let ready = engine.wait_ready(std::time::Duration::from_secs(120));
                state.set_last_inject(if ready {
                    format!("ASR 服务已重启 ({})", backend.label())
                } else {
                    "重启超时".to_string()
                });
            }
            Err(e) => state.set_last_inject(e),
        }
        state.notify(Notify::Status);
    });
}

fn import_model(ui: &mut Ui) {
    let Some(src) = crate::win::dialog::pick_model(ui.hwnd) else {
        return;
    };
    let cfg = ui.state.config();
    let dir = std::path::PathBuf::from(&cfg.model_dir);
    // Copying a multi-gigabyte model file must not run on the UI thread. The
    // worker only carries owned strings/paths and the numeric window handle.
    let target = ui.hwnd.0 as usize;
    ui.state.set_last_inject("正在导入模型…");
    std::thread::spawn(move || {
        let result = engine::import_model(std::path::Path::new(&src), &dir);
        push_completion(target, Completion::ModelImported(result));
    });
    refresh_status(ui);
}

fn save_note(ui: &mut Ui) {
    let Some(idx) = selected_model_index(ui) else {
        ui.state.set_last_inject("先在列表里选一个模型");
        return;
    };
    let Some(model) = ui.models.get(idx).cloned() else {
        return;
    };
    let note = ui.text(id::MOD_NOTE);
    let key = format!("note:{}", model.name);
    let result = ui.state.mutate_config(|c| {
        if let Some(p) = c.presets.iter_mut().find(|p| p.name == key) {
            p.initial_prompt = note.clone();
        } else {
            c.presets.push(crate::config::Preset {
                name: key,
                initial_prompt: note.clone(),
                ..Default::default()
            });
        }
    });
    match result {
        Ok(()) => {
            ui.state.set_last_inject("备注已保存");
            refresh_models(ui);
        }
        Err(e) => ui.state.set_last_inject(e),
    }
}

fn parse_f32(text: &str, fallback: f32) -> f32 {
    text.trim().parse::<f32>().unwrap_or(fallback)
}

fn parse_i32(text: &str, fallback: i32) -> i32 {
    text.trim().parse::<i32>().unwrap_or(fallback)
}

fn parse_u32(text: &str, fallback: u32) -> u32 {
    text.trim().parse::<u32>().unwrap_or(fallback)
}

fn apply_params(ui: &mut Ui) {
    let lang = match ui.combo_index(id::PAR_LANG) {
        1 => "en",
        2 => "auto",
        _ => "zh",
    }
    .to_string();
    let temperature = parse_f32(&ui.text(id::PAR_TEMP), 0.0);
    let best_of = parse_u32(&ui.text(id::PAR_BEST_OF), 2);
    let beam_size = parse_i32(&ui.text(id::PAR_BEAM), -1);
    let threads = parse_u32(&ui.text(id::PAR_THREADS), 6);
    let rms = parse_f32(&ui.text(id::PAR_RMS), crate::audio::SILENCE_RMS);
    let min_voice = parse_f32(&ui.text(id::PAR_MINVOICE), crate::audio::MIN_VOICE_SECONDS);
    let max_gain = parse_f32(&ui.text(id::PAR_MAXGAIN), crate::audio::MAX_GAIN);
    let normalize = ui.checked(id::PAR_NORM);
    let no_fallback = ui.checked(id::PAR_NF);
    let apply_corrections = ui.checked(id::PAR_CORRECT);
    let prompt = ui.text(id::PAR_PROMPT);
    let terms = correct::parse_rules(&ui.text(id::PAR_TERMS));

    let result = ui.state.mutate_config(|c| {
        c.asr.language = lang;
        c.asr.temperature = temperature;
        c.asr.best_of = best_of;
        c.asr.beam_size = beam_size;
        c.asr.threads = threads;
        c.asr.silence_rms = rms;
        c.asr.min_voice_seconds = min_voice;
        c.asr.max_gain = max_gain;
        c.asr.normalize = normalize;
        c.asr.no_fallback = no_fallback;
        c.asr.apply_corrections = apply_corrections;
        c.asr.initial_prompt = prompt;
        // Always write the parsed rules, including an empty list: clearing the
        // terms box is how the user removes every correction rule.
        c.corrections = terms;
    });
    match result {
        Ok(()) => {
            let cfg = ui.state.config();
            ui.state.engine.set_port(cfg.whisper_port);
            ui.state.set_last_inject(
                "参数已保存到 config.toml；语种/-nf 等启动参数在「重启服务」后生效".to_string(),
            );
            refresh_status(ui);
        }
        Err(e) => ui.state.set_last_inject(e),
    }
}

fn save_preset(ui: &mut Ui) {
    let name = format!("预设 {}", ui.state.config().presets.len() + 1);
    let result = ui.state.mutate_config(|c| {
        let preset = c.asr.to_preset(&name);
        c.presets.push(preset);
    });
    match result {
        Ok(()) => {
            ui.state.set_last_inject(format!("已保存预设「{name}」"));
            load_config_into_controls(ui);
        }
        Err(e) => ui.state.set_last_inject(e),
    }
}

/// Stops the ASR server on a worker thread. `EngineManager::stop` waits for the
/// process to exit while holding its lock, which froze the message loop when
/// called from the button or tray handler.
fn stop_engine(ui: &mut Ui) {
    let engine = ui.state.engine.clone();
    let target = ui.hwnd.0 as usize;
    ui.state.set_last_inject("正在停止 ASR 服务…");
    std::thread::spawn(move || {
        let result = engine.stop();
        push_completion(target, Completion::EngineStopped(result));
    });
    refresh_status(ui);
}

fn on_tray_menu(ui: &mut Ui) {
    let Some(tray) = ui.tray.as_ref() else {
        return;
    };
    let mini_enabled = ui.state.config().mini_window_enabled;
    let cmd = tray.popup_menu(
        ui.state.toggles.auto_inject(),
        ui.state.engine.status().running,
        mini_enabled,
    );
    match cmd {
        id::TRAY_OPEN => show_main_window(ui),
        id::TRAY_TOGGLE_INJECT => {
            let next = !ui.state.toggles.auto_inject();
            ui.state.toggles.set_auto_inject(next);
            let _ = ui.state.mutate_config(|c| c.auto_inject = next);
            ui.state.notify_state_changed();
            refresh_status(ui);
        }
        id::TRAY_TOGGLE_MINI => {
            let _ = ui
                .state
                .mutate_config(|c| c.mini_window_enabled = !c.mini_window_enabled);
            refresh_status(ui);
        }
        id::TRAY_TOGGLE_ENGINE => {
            if ui.state.engine.status().running {
                stop_engine(ui);
            } else {
                start_engine(ui);
                refresh_status(ui);
            }
        }
        id::TRAY_QUIT => unsafe {
            let _ = DestroyWindow(ui.hwnd);
        },
        _ => {}
    }
}

fn on_mini_command(ui: &mut Ui, cmd: i32) {
    match cmd {
        id::MINI_OPEN => show_main_window(ui),
        id::MINI_TOGGLE_MAIN => toggle_main_window(ui),
        id::MINI_TOGGLE_MODE => {
            let _ = ui
                .state
                .mutate_config(|c| c.mini_window_mode = c.mini_window_mode.toggled());
            refresh_status(ui);
        }
        id::MINI_TOGGLE_INJECT => {
            let next = !ui.state.toggles.auto_inject();
            ui.state.toggles.set_auto_inject(next);
            let _ = ui.state.mutate_config(|c| c.auto_inject = next);
            ui.state.notify_state_changed();
            refresh_status(ui);
        }
        id::MINI_TOGGLE_ENTER => {
            let next = !ui.state.toggles.auto_enter();
            ui.state.toggles.set_auto_enter(next);
            let _ = ui.state.mutate_config(|c| c.auto_enter = next);
            ui.state.notify_state_changed();
            refresh_status(ui);
        }
        id::MINI_HIDE => {
            let _ = ui.state.mutate_config(|c| c.mini_window_enabled = false);
            refresh_status(ui);
        }
        id::MINI_QUIT => unsafe {
            let _ = DestroyWindow(ui.hwnd);
        },
        _ => {}
    }
}

fn format_top_status_text(
    net_listening: bool,
    engine_running: bool,
    device_count: usize,
    model: &str,
    phase: &str,
    config_error: bool,
) -> String {
    let cfg_warn = if config_error { " · 配置有误" } else { "" };
    if net_listening && !engine_running && device_count > 0 {
        return format!("●接收就绪 · 端侧直输（本地模型未启）{cfg_warn}");
    }
    let dot = if engine_running {
        "●就绪"
    } else {
        "○停止"
    };
    if phase.is_empty() {
        format!("{dot} · {model}{cfg_warn}")
    } else {
        format!("{dot} · {phase} · {model}{cfg_warn}")
    }
}

fn format_mini_tooltip(
    net_listening: bool,
    engine_running: bool,
    dev: &crate::state::DeviceSnapshot,
    phase: &str,
    listen_label: &str,
    model: &str,
    last: &str,
) -> String {
    let mut lines = Vec::with_capacity(4);
    if phase == "录音中" || dev.recording > 0 {
        lines.push("AgentDeck · 录音中".to_string());
    } else if phase == "推理中" {
        lines.push("AgentDeck · 推理中".to_string());
    } else if !net_listening {
        lines.push("AgentDeck · 已停止（网络服务未监听）".to_string());
    } else if dev.sessions.is_empty() {
        let model_note = if engine_running {
            format!("本地模型运行中 ({model})")
        } else {
            "本地模型已停".to_string()
        };
        lines.push(format!("AgentDeck · 未连接 · {model_note}"));
    } else if !engine_running {
        let dev_name = if dev.sessions.len() == 1 {
            dev.sessions[0].display()
        } else {
            format!("{} 台设备", dev.sessions.len())
        };
        lines.push(format!(
            "已连接 {dev_name} · 本地模型已停，支持端侧语音/文本/按键/传图"
        ));
    } else {
        let mini_dev = if dev.sessions.len() == 1 {
            let first = &dev.sessions[0];
            format!("{} ({})", first.display(), first.remote)
        } else {
            format!("{} 台已连接", dev.sessions.len())
        };
        lines.push(format!("AgentDeck · 待命 · {mini_dev}"));
    }
    lines.push(format!("监听: {listen_label}"));
    if engine_running || !net_listening {
        lines.push(format!("模型: {model}"));
    }
    if !last.is_empty() {
        lines.push(format!("最近: {last}"));
    }
    lines.join("\n")
}

fn format_device_summary(dev: &crate::state::DeviceSnapshot, listen_label: &str) -> String {
    match dev.sessions.len() {
        0 => format!("未连接 · {listen_label}"),
        1 => {
            let d = &dev.sessions[0];
            let state = if d.recording { "录音中" } else { "待命" };
            format!("已连接 · {} ({}) · {state}", d.display(), d.remote)
        }
        n => {
            if let Some(rec) = dev.sessions.iter().find(|d| d.recording) {
                format!("已连接 {n} 台 · {} 录音中", rec.display())
            } else {
                format!("已连接 {n} 台 · {} 等", dev.sessions[0].display())
            }
        }
    }
}

// ---------------------------------------------------------------- message loop

pub fn run_message_loop() {
    let mut msg = MSG::default();
    loop {
        let ret = unsafe { GetMessageW(&mut msg, None, 0, 0) };
        if ret.0 <= 0 {
            break;
        }
        unsafe {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

pub fn attach_tray(ui: &mut Ui) {
    let tray = crate::win::tray::Tray::add(ui.hwnd, app_icon_sm(), "AgentDeck");
    ui.tray = Some(tray);
}

/// Engine manager used before the window exists.
pub fn make_engine(port: u16) -> Arc<EngineManager> {
    EngineManager::new(port)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_model_name_trims_ggml_prefix_and_bin_suffix() {
        assert_eq!(
            short_model_name("ggml-large-v3-turbo-q5_0.bin"),
            "large-v3-turbo-q5_0"
        );
        assert_eq!(short_model_name("custom.bin"), "custom");
        assert_eq!(short_model_name("未选模型"), "未选模型");
    }

    #[test]
    fn device_summary_is_concise_without_protocol_noise() {
        use crate::state::{ConnectionId, DeviceSession, DeviceSnapshot};
        let empty = DeviceSnapshot::default();
        assert_eq!(
            format_device_summary(&empty, "TCP 7801 / HTTP 7802"),
            "未连接 · TCP 7801 / HTTP 7802"
        );

        let now = Instant::now();
        let make = |id: &str, name: &str, rec: bool| DeviceSession {
            connection_id: ConnectionId(1),
            device_id: id.into(),
            device_name: name.into(),
            device_type: "ios".into(),
            platform: "ios6".into(),
            trigger_mode: "hold".into(),
            capabilities: Vec::new(),
            transport: "tcp".into(),
            remote: "192.168.1.101".into(),
            connected_at: now,
            last_seen: now,
            handshaked: true,
            recording: rec,
            detail: "proto2 16000Hz/1ch".into(),
            utterances: 0,
        };
        let one = DeviceSnapshot {
            sessions: vec![make("a", "iPhone 4s", false)],
            active: 1,
            recording: 0,
        };
        let s = format_device_summary(&one, "192.168.1.100:7801");
        assert_eq!(s, "已连接 · iPhone 4s (192.168.1.101) · 待命");
        assert!(!s.contains("proto2"));
        assert!(!s.contains("16000Hz"));

        let two = DeviceSnapshot {
            sessions: vec![make("a", "iPhone 4s", false), make("b", "iPad", true)],
            active: 2,
            recording: 1,
        };
        assert_eq!(
            format_device_summary(&two, "192.168.1.100:7801"),
            "已连接 2 台 · iPad 录音中"
        );
    }

    #[test]
    fn top_status_and_mini_tooltip_reflect_relay_mode() {
        use crate::state::{ConnectionId, DeviceSession, DeviceSnapshot};
        assert_eq!(
            format_top_status_text(true, false, 1, "未选模型", "空闲", false),
            "●接收就绪 · 端侧直输（本地模型未启）"
        );
        assert_eq!(
            format_top_status_text(false, false, 0, "未选模型", "", false),
            "○停止 · 未选模型"
        );
        assert_eq!(
            format_top_status_text(true, true, 1, "large-v3", "空闲", false),
            "●就绪 · 空闲 · large-v3"
        );

        let now = Instant::now();
        let one = DeviceSnapshot {
            sessions: vec![DeviceSession {
                connection_id: ConnectionId(1),
                device_id: "ios-1".into(),
                device_name: "iPhone 15".into(),
                device_type: "ios".into(),
                platform: "ios17".into(),
                trigger_mode: "hold".into(),
                capabilities: Vec::new(),
                transport: "tcp".into(),
                remote: "192.168.1.102".into(),
                connected_at: now,
                last_seen: now,
                handshaked: true,
                recording: false,
                detail: String::new(),
                utterances: 0,
            }],
            active: 1,
            recording: 0,
        };
        let tip = format_mini_tooltip(
            true,
            false,
            &one,
            "空闲",
            "192.168.1.100:7801 / HTTP 7802",
            "未选模型",
            "",
        );
        assert!(tip.contains("已连接 iPhone 15 · 本地模型已停，支持端侧语音/文本/按键/传图"));

        let empty = DeviceSnapshot::default();
        let wait_tip = format_mini_tooltip(
            true,
            false,
            &empty,
            "空闲",
            "192.168.1.100:7801 / HTTP 7802",
            "未选模型",
            "",
        );
        assert!(wait_tip.contains("未连接 · 本地模型已停"));
        assert!(wait_tip.contains("7801 / HTTP 7802"));
    }
}
