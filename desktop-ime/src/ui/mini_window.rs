//! Persistent always-on-top, non-activating, draggable mini status window.
//!
//! Rendered with a 32-bit premultiplied ARGB DIB section and
//! `UpdateLayeredWindow` for anti-aliased rounded pill and circular ball
//! geometry without WebView, GDI+, or GPU overhead.
//!
//! Focus rule: `WS_EX_NOACTIVATE` + `WM_MOUSEACTIVATE -> MA_NOACTIVATE`, and
//! neither dragging nor the right-click menu ever calls `SetForegroundWindow`.

use std::sync::Once;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM};
use windows::Win32::Graphics::Gdi::{
    CreateCompatibleDC, CreateDIBSection, CreateFontW, DeleteDC, DeleteObject, DrawTextW, GetDC,
    GetMonitorInfoW, MonitorFromPoint, MonitorFromRect, ReleaseDC, SelectObject, SetBkMode,
    SetTextColor, AC_SRC_ALPHA, AC_SRC_OVER, ANTIALIASED_QUALITY, BITMAPINFO, BITMAPINFOHEADER,
    BI_RGB, BLENDFUNCTION, DEFAULT_CHARSET, DIB_RGB_COLORS, DT_END_ELLIPSIS, DT_LEFT, DT_NOPREFIX,
    DT_SINGLELINE, DT_VCENTER, FW_SEMIBOLD, HBITMAP, HDC, HFONT, HGDIOBJ, MONITORINFO,
    MONITOR_DEFAULTTONEAREST, TRANSPARENT,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Controls::{
    TOOLTIPS_CLASSW, TTF_IDISHWND, TTF_SUBCLASS, TTM_ADDTOOLW, TTM_SETMAXTIPWIDTH,
    TTM_UPDATETIPTEXTW, TTS_ALWAYSTIP, TTS_NOPREFIX, TTTOOLINFOW,
};
use windows::Win32::UI::HiDpi::GetDpiForMonitor;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    GetAsyncKeyState, ReleaseCapture, SetCapture, VK_LBUTTON, VK_RBUTTON,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
    EndMenu, GetClassNameW, GetCursorPos, GetSystemMetrics, GetWindowLongPtrW, GetWindowRect,
    KillTimer, PostMessageW, RegisterClassExW, SendMessageW, SetTimer, SetWindowLongPtrW,
    SetWindowPos, ShowWindow, TrackPopupMenu, UpdateLayeredWindow, CS_DBLCLKS, GWLP_USERDATA,
    HWND_TOPMOST, MA_NOACTIVATE, MF_CHECKED, MF_SEPARATOR, MF_STRING, MF_UNCHECKED, SM_CXDRAG,
    SM_CYDRAG, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE, SW_HIDE, SW_SHOWNOACTIVATE, TPM_LEFTALIGN,
    TPM_RETURNCMD, TPM_RIGHTBUTTON, ULW_ALPHA, WM_CAPTURECHANGED,
    WM_LBUTTONDBLCLK, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEACTIVATE, WM_MOUSEMOVE, WM_NCDESTROY,
    WM_NULL, WM_RBUTTONUP, WM_TIMER, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE,
    WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
};

use crate::config::MiniWindowMode;
use crate::ui::layout::id;
use crate::win::{pcwstr, wide};

const MINI_CLASS: &str = "AgentDeckIMEMiniWindow";
const ANIM_TIMER_ID: usize = 11;
const MENU_TIMER_ID: usize = 12;

/// Posted to the main window when the user clicks a mini-window menu item or
/// double-clicks the mini window. `wparam` carries one of `layout::id::MINI_*`.
pub const MSG_MINI_CMD: u32 = 0x8000 + 4;
/// Posted after a drag or mode resize finishes so the main window persists the
/// updated coordinates to `config.toml` (throttled: never per pixel).
pub const MSG_MINI_POS: u32 = 0x8000 + 5;

const PILL_W: i32 = 164;
const PILL_H: i32 = 34;
const BALL_SIZE: i32 = 44;
const DEFAULT_MARGIN: i32 = 24;
const SNAP_THRESHOLD: i32 = 14;
const SNAP_MARGIN: i32 = 8;
const DELIVERED_DURATION: Duration = Duration::from_millis(1500);
const ERROR_DURATION: Duration = Duration::from_millis(2000);
const ANIM_TICK_FAST_MS: u32 = 55;
const ANIM_TICK_BREATH_MS: u32 = 90;
const MENU_WATCH_MS: u32 = 75;

#[derive(Debug, Clone, PartialEq)]
pub enum MiniStatus {
    Stopped,
    Disconnected,
    Idle,
    Recording { level: f32 },
    Processing,
    Delivered { preview: String },
    Error { message: String },
}

pub struct MiniUpdateInput<'a> {
    pub enabled: bool,
    pub mode: MiniWindowMode,
    pub opacity: u8,
    pub engine_running: bool,
    pub device_count: usize,
    pub recording: bool,
    pub phase: &'a str,
    pub level: f32,
    pub event_seq: u64,
    pub event_ok: bool,
    pub event_is_error: bool,
    pub event_short: &'a str,
    pub event_preview: &'a str,
    pub event_flash_ms: u64,
    pub auto_inject: bool,
    pub auto_enter: bool,
    pub tooltip: &'a str,
}

/// Owned 32-bit top-down premultiplied ARGB DIB section. Guarantees reverse-order
/// cleanup of `old_bmp` / `HBITMAP` / `HDC` on drop or recreation.
struct DibSurface {
    hdc: HDC,
    hbmp: HBITMAP,
    old_bmp: HGDIOBJ,
    bits: *mut u32,
    width: i32,
    height: i32,
}

impl DibSurface {
    fn create(width: i32, height: i32) -> Option<Self> {
        let w = width.max(1);
        let h = height.max(1);
        unsafe {
            let screen = GetDC(HWND::default());
            if screen.is_invalid() {
                return None;
            }
            let hdc = CreateCompatibleDC(screen);
            let _ = ReleaseDC(HWND::default(), screen);
            if hdc.is_invalid() {
                return None;
            }
            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: w,
                    biHeight: -h, // top-down
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let mut raw_bits: *mut core::ffi::c_void = std::ptr::null_mut();
            let hbmp = match CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut raw_bits, None, 0) {
                Ok(bmp) if !bmp.is_invalid() && !raw_bits.is_null() => bmp,
                _ => {
                    let _ = DeleteDC(hdc);
                    return None;
                }
            };
            let old_bmp = SelectObject(hdc, hbmp);
            Some(DibSurface {
                hdc,
                hbmp,
                old_bmp,
                bits: raw_bits as *mut u32,
                width: w,
                height: h,
            })
        }
    }

    fn pixels_mut(&mut self) -> &mut [u32] {
        let len = (self.width * self.height) as usize;
        unsafe { std::slice::from_raw_parts_mut(self.bits, len) }
    }

    fn pixels(&self) -> &[u32] {
        let len = (self.width * self.height) as usize;
        unsafe { std::slice::from_raw_parts(self.bits, len) }
    }

    fn clear(&mut self) {
        self.pixels_mut().fill(0);
    }
}

impl Drop for DibSurface {
    fn drop(&mut self) {
        unsafe {
            if !self.hdc.is_invalid() {
                if !self.old_bmp.is_invalid() {
                    SelectObject(self.hdc, self.old_bmp);
                }
                if !self.hbmp.is_invalid() {
                    let _ = DeleteObject(self.hbmp);
                }
                let _ = DeleteDC(self.hdc);
            }
        }
    }
}

struct MiniInner {
    hwnd: HWND,
    owner: HWND,
    tooltip: HWND,
    tooltip_text: String,
    dpi: u32,
    mode: MiniWindowMode,
    opacity: u8,
    visible: bool,
    auto_inject: bool,
    auto_enter: bool,
    status: MiniStatus,
    base_status: MiniStatus,
    flash_until: Option<Instant>,
    started_at: Instant,
    last_event_seq: u64,
    anim_interval_ms: u32,
    menu_open: bool,

    // Cached GDI resources (all cleaned up in Drop).
    surface: Option<DibSurface>,
    text_surface: Option<DibSurface>,
    font: HFONT,
    font_dpi: u32,

    // Drag state.
    dragging: bool,
    drag_moved: bool,
    just_dblclicked: bool,
    drag_cursor_start: POINT,
    drag_win_start: POINT,
}

impl MiniInner {
    fn size_px(&self) -> (i32, i32) {
        window_size(self.mode, self.dpi)
    }

    fn ensure_surfaces(&mut self, w: i32, h: i32) -> bool {
        let need_main = self
            .surface
            .as_ref()
            .map_or(true, |s| s.width != w || s.height != h);
        if need_main {
            self.surface = DibSurface::create(w, h);
        }
        let need_text = self
            .text_surface
            .as_ref()
            .map_or(true, |s| s.width != w || s.height != h);
        if need_text {
            self.text_surface = DibSurface::create(w, h);
        }
        if self.font.0.is_null() || self.font_dpi != self.dpi {
            if !self.font.0.is_null() {
                unsafe {
                    let _ = DeleteObject(self.font);
                }
            }
            self.font = make_font(self.dpi);
            self.font_dpi = self.dpi;
        }
        self.surface.is_some() && self.text_surface.is_some()
    }

    fn update_tooltip(&mut self, text: &str) {
        if self.tooltip.is_invalid() || self.tooltip_text == text {
            return;
        }
        self.tooltip_text = text.to_string();
        let mut w = wide(text);
        let ti = TTTOOLINFOW {
            cbSize: std::mem::size_of::<TTTOOLINFOW>() as u32,
            hwnd: self.hwnd,
            uId: self.hwnd.0 as usize,
            lpszText: windows::core::PWSTR(w.as_mut_ptr()),
            ..Default::default()
        };
        unsafe {
            SendMessageW(
                self.tooltip,
                TTM_UPDATETIPTEXTW,
                WPARAM(0),
                LPARAM(&ti as *const TTTOOLINFOW as isize),
            );
        }
    }

    fn refresh_effective_status(&mut self) {
        let now = Instant::now();
        if let Some(until) = self.flash_until {
            if now >= until {
                self.flash_until = None;
                self.status = self.base_status.clone();
            }
        } else {
            self.status = self.base_status.clone();
        }
    }

    fn sync_anim_timer(&mut self) {
        let wanted = if !self.visible {
            0
        } else {
            match self.status {
                MiniStatus::Recording { .. } | MiniStatus::Processing => ANIM_TICK_FAST_MS,
                MiniStatus::Stopped | MiniStatus::Disconnected => ANIM_TICK_BREATH_MS,
                MiniStatus::Delivered { .. } | MiniStatus::Error { .. } => ANIM_TICK_FAST_MS,
                MiniStatus::Idle => 0,
            }
        };
        if wanted == self.anim_interval_ms {
            return;
        }
        unsafe {
            if self.anim_interval_ms > 0 {
                let _ = KillTimer(self.hwnd, ANIM_TIMER_ID);
            }
            if wanted > 0 {
                SetTimer(self.hwnd, ANIM_TIMER_ID, wanted, None);
            }
        }
        self.anim_interval_ms = wanted;
    }

    fn render(&mut self) {
        if !self.visible {
            return;
        }
        let (w, h) = self.size_px();
        if !self.ensure_surfaces(w, h) {
            return;
        }
        let elapsed = self.started_at.elapsed().as_secs_f32();
        let status = self.status.clone();
        let dpi = self.dpi;
        let mode = self.mode;
        let opacity = self.opacity;
        let font = self.font;

        let (Some(surface), Some(text_surface)) =
            (self.surface.as_mut(), self.text_surface.as_mut())
        else {
            return;
        };

        surface.clear();
        match mode {
            MiniWindowMode::Pill => {
                render_pill(surface, text_surface, font, dpi, &status, elapsed);
            }
            MiniWindowMode::Ball => {
                render_ball(surface, dpi, &status, elapsed);
            }
        }

        let pt_src = POINT { x: 0, y: 0 };
        let sz = SIZE { cx: w, cy: h };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: opacity,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        unsafe {
            let _ = UpdateLayeredWindow(
                self.hwnd,
                None,
                None,
                Some(&sz),
                surface.hdc,
                Some(&pt_src),
                COLORREF(0),
                Some(&blend),
                ULW_ALPHA,
            );
        }
    }

    fn apply_position(&mut self, x: i32, y: i32, snap: bool) -> (i32, i32) {
        let (w, h) = self.size_px();
        let rect = RECT {
            left: x,
            top: y,
            right: x + w,
            bottom: y + h,
        };
        let work = work_area_for_rect(rect);
        let dpi = monitor_dpi_for_rect(rect).unwrap_or(self.dpi);
        if dpi != self.dpi {
            self.dpi = dpi;
        }
        let (w, h) = self.size_px();
        let snap_px = if snap { scale(SNAP_THRESHOLD, self.dpi) } else { 0 };
        let snap_margin = scale(SNAP_MARGIN, self.dpi);
        let (cx, cy) = clamp_and_snap(x, y, w, h, work, snap_px, snap_margin);
        unsafe {
            let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, cx, cy, w, h, SWP_NOACTIVATE);
        }
        (cx, cy)
    }

    fn current_rect(&self) -> RECT {
        let mut rc = RECT::default();
        unsafe {
            let _ = GetWindowRect(self.hwnd, &mut rc);
        }
        rc
    }

    fn post_cmd(&self, cmd: i32) {
        if !self.owner.is_invalid() {
            unsafe {
                let _ = PostMessageW(self.owner, MSG_MINI_CMD, WPARAM(cmd as usize), LPARAM(0));
            }
        }
    }

    fn post_pos(&self, x: i32, y: i32) {
        if !self.owner.is_invalid() {
            unsafe {
                let _ = PostMessageW(
                    self.owner,
                    MSG_MINI_POS,
                    WPARAM(x as u32 as usize),
                    LPARAM(y as isize),
                );
            }
        }
    }

    fn show_context_menu(&mut self) {
        unsafe {
            let Ok(menu) = CreatePopupMenu() else {
                return;
            };
            let open = wide("打开主窗口");
            let switch_mode = wide(match self.mode {
                MiniWindowMode::Pill => "切换为悬浮球",
                MiniWindowMode::Ball => "切换为胶囊",
            });
            let inject = wide("自动上屏");
            let enter = wide("上屏回车");
            let hide = wide("隐藏迷你窗");
            let quit = wide("退出");

            let _ = AppendMenuW(menu, MF_STRING, id::MINI_OPEN as usize, pcwstr(&open));
            let _ = AppendMenuW(
                menu,
                MF_STRING,
                id::MINI_TOGGLE_MODE as usize,
                pcwstr(&switch_mode),
            );
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, pcwstr(&wide("")));
            let _ = AppendMenuW(
                menu,
                MF_STRING
                    | if self.auto_inject {
                        MF_CHECKED
                    } else {
                        MF_UNCHECKED
                    },
                id::MINI_TOGGLE_INJECT as usize,
                pcwstr(&inject),
            );
            let _ = AppendMenuW(
                menu,
                MF_STRING
                    | if self.auto_enter {
                        MF_CHECKED
                    } else {
                        MF_UNCHECKED
                    },
                id::MINI_TOGGLE_ENTER as usize,
                pcwstr(&enter),
            );
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, pcwstr(&wide("")));
            let _ = AppendMenuW(menu, MF_STRING, id::MINI_HIDE as usize, pcwstr(&hide));
            let _ = AppendMenuW(menu, MF_STRING, id::MINI_QUIT as usize, pcwstr(&quit));

            let mut pt = POINT::default();
            let _ = GetCursorPos(&mut pt);

            // Deliberately do NOT call SetForegroundWindow(self.hwnd): that would
            // steal focus from the user's IDE/chat window. Instead, watch for
            // clicks outside `#32768` menu windows via MENU_TIMER_ID and call
            // EndMenu() when the user clicks elsewhere.
            self.menu_open = true;
            SetTimer(self.hwnd, MENU_TIMER_ID, MENU_WATCH_MS, None);
            let cmd = TrackPopupMenu(
                menu,
                TPM_LEFTALIGN | TPM_RIGHTBUTTON | TPM_RETURNCMD,
                pt.x,
                pt.y,
                0,
                self.hwnd,
                None,
            )
            .0 as i32;
            let _ = KillTimer(self.hwnd, MENU_TIMER_ID);
            self.menu_open = false;
            let _ = DestroyMenu(menu);
            let _ = PostMessageW(self.hwnd, WM_NULL, WPARAM(0), LPARAM(0));

            if cmd != 0 {
                self.post_cmd(cmd);
            }
        }
    }
}

impl Drop for MiniInner {
    fn drop(&mut self) {
        unsafe {
            if self.anim_interval_ms > 0 {
                let _ = KillTimer(self.hwnd, ANIM_TIMER_ID);
                self.anim_interval_ms = 0;
            }
            if self.menu_open {
                let _ = KillTimer(self.hwnd, MENU_TIMER_ID);
                self.menu_open = false;
            }
        }
        self.surface = None;
        self.text_surface = None;
        if !self.font.0.is_null() {
            unsafe {
                let _ = DeleteObject(self.font);
            }
            self.font = HFONT::default();
        }
        if !self.tooltip.is_invalid() {
            unsafe {
                let _ = DestroyWindow(self.tooltip);
            }
            self.tooltip = HWND::default();
        }
    }
}

pub struct MiniWindow {
    hwnd: HWND,
}

impl MiniWindow {
    pub fn create(
        owner: HWND,
        dpi: u32,
        mode: MiniWindowMode,
        opacity: u8,
        saved_x: Option<i32>,
        saved_y: Option<i32>,
    ) -> Option<MiniWindow> {
        static REGISTER: Once = Once::new();
        REGISTER.call_once(|| unsafe {
            let class = wide(MINI_CLASS);
            let hinst = GetModuleHandleW(None).unwrap_or_default();
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                style: CS_DBLCLKS,
                lpfnWndProc: Some(mini_wndproc),
                hInstance: hinst.into(),
                lpszClassName: pcwstr(&class),
                ..Default::default()
            };
            RegisterClassExW(&wc);
        });

        let dpi = dpi.max(96);
        let (w, h) = window_size(mode, dpi);
        let (x, y) = resolve_initial_position(saved_x, saved_y, w, h, dpi);

        let class = wide(MINI_CLASS);
        let hinst = unsafe { GetModuleHandleW(None).ok()? };
        let hwnd = unsafe {
            CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
                pcwstr(&class),
                pcwstr(&wide("AgentDeck Mini")),
                WS_POPUP,
                x,
                y,
                w,
                h,
                None,
                None,
                hinst,
                None,
            )
            .ok()?
        };
        if hwnd.is_invalid() {
            return None;
        }

        let tooltip = create_tooltip(hwnd, hinst);
        let inner = Box::new(MiniInner {
            hwnd,
            owner,
            tooltip,
            tooltip_text: String::new(),
            dpi,
            mode,
            opacity: opacity.clamp(100, 255),
            visible: false,
            auto_inject: true,
            auto_enter: false,
            status: MiniStatus::Stopped,
            base_status: MiniStatus::Stopped,
            flash_until: None,
            started_at: Instant::now(),
            last_event_seq: 0,
            anim_interval_ms: 0,
            menu_open: false,
            surface: None,
            text_surface: None,
            font: HFONT::default(),
            font_dpi: 0,
            dragging: false,
            drag_moved: false,
            just_dblclicked: false,
            drag_cursor_start: POINT::default(),
            drag_win_start: POINT::default(),
        });

        unsafe {
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, Box::into_raw(inner) as isize);
        }
        Some(MiniWindow { hwnd })
    }

    pub fn update(&mut self, input: MiniUpdateInput<'_>) {
        let Some(st) = self.inner_mut() else {
            return;
        };
        st.auto_inject = input.auto_inject;
        st.auto_enter = input.auto_enter;
        st.opacity = input.opacity.clamp(100, 255);

        let mode_changed = st.mode != input.mode;
        if mode_changed {
            let old = st.current_rect();
            let old_work = work_area_for_rect(old);
            let old_w = old.right - old.left;
            let old_h = old.bottom - old.top;
            let anchor_right = (old.left + old_w / 2) >= (old_work.left + old_work.right) / 2;
            st.mode = input.mode;
            let (new_w, new_h) = st.size_px();
            let next_x = if anchor_right {
                old.right - new_w
            } else {
                old.left
            };
            let next_y = old.top + (old_h - new_h) / 2;
            let (cx, cy) = st.apply_position(next_x, next_y, false);
            st.post_pos(cx, cy);
        }

        st.base_status = if input.recording || input.phase == "录音中" {
            MiniStatus::Recording {
                level: input.level.clamp(0.0, 1.0),
            }
        } else if input.phase == "推理中" {
            MiniStatus::Processing
        } else if !input.engine_running {
            MiniStatus::Stopped
        } else if input.device_count == 0 {
            MiniStatus::Disconnected
        } else {
            MiniStatus::Idle
        };

        let active_audio = matches!(
            st.base_status,
            MiniStatus::Recording { .. } | MiniStatus::Processing
        );
        if active_audio {
            st.flash_until = None;
            st.last_event_seq = input.event_seq;
        } else if input.event_seq > st.last_event_seq {
            st.last_event_seq = input.event_seq;
            if input.event_is_error {
                st.status = MiniStatus::Error {
                    message: short_mini_error(input.event_short),
                };
                st.flash_until = Some(Instant::now() + ERROR_DURATION);
            } else if input.event_ok {
                let preview = if input.event_preview.trim().is_empty() {
                    "已上屏".to_string()
                } else {
                    format_delivered_preview(input.event_preview)
                };
                let dur = if input.event_flash_ms > 0 {
                    Duration::from_millis(input.event_flash_ms)
                } else {
                    DELIVERED_DURATION
                };
                st.status = MiniStatus::Delivered { preview };
                st.flash_until = Some(Instant::now() + dur);
            }
        }

        st.refresh_effective_status();
        st.update_tooltip(input.tooltip);

        if input.enabled {
            let was_visible = st.visible;
            st.visible = true;
            st.sync_anim_timer();
            st.render();
            if !was_visible {
                let rc = st.current_rect();
                st.apply_position(rc.left, rc.top, false);
                unsafe {
                    let _ = ShowWindow(st.hwnd, SW_SHOWNOACTIVATE);
                }
            }
        } else if st.visible {
            st.visible = false;
            st.sync_anim_timer();
            unsafe {
                let _ = ShowWindow(st.hwnd, SW_HIDE);
            }
        }
    }

    /// Re-clamps the mini window into a live monitor's work area after monitor
    /// layout or resolution changes.
    pub fn ensure_on_screen(&mut self) {
        let Some(st) = self.inner_mut() else {
            return;
        };
        let rc = st.current_rect();
        let (cx, cy) = st.apply_position(rc.left, rc.top, false);
        if cx != rc.left || cy != rc.top {
            st.post_pos(cx, cy);
        }
        if st.visible {
            st.render();
        }
    }

    fn inner_mut(&mut self) -> Option<&mut MiniInner> {
        if self.hwnd.is_invalid() {
            return None;
        }
        let ptr = unsafe { GetWindowLongPtrW(self.hwnd, GWLP_USERDATA) } as *mut MiniInner;
        if ptr.is_null() {
            None
        } else {
            Some(unsafe { &mut *ptr })
        }
    }
}

impl Drop for MiniWindow {
    fn drop(&mut self) {
        if !self.hwnd.is_invalid() {
            unsafe {
                let _ = DestroyWindow(self.hwnd);
            }
            self.hwnd = HWND::default();
        }
    }
}

fn create_tooltip(hwnd: HWND, hinst: windows::Win32::Foundation::HMODULE) -> HWND {
    let tip = unsafe {
        CreateWindowExW(
            WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
            TOOLTIPS_CLASSW,
            pcwstr(&wide("")),
            WS_POPUP | windows::Win32::UI::WindowsAndMessaging::WINDOW_STYLE(TTS_ALWAYSTIP | TTS_NOPREFIX),
            0,
            0,
            0,
            0,
            hwnd,
            None,
            hinst,
            None,
        )
        .unwrap_or_default()
    };
    if tip.is_invalid() {
        return tip;
    }
    let mut empty = wide("");
    let ti = TTTOOLINFOW {
        cbSize: std::mem::size_of::<TTTOOLINFOW>() as u32,
        uFlags: TTF_IDISHWND | TTF_SUBCLASS,
        hwnd,
        uId: hwnd.0 as usize,
        lpszText: windows::core::PWSTR(empty.as_mut_ptr()),
        ..Default::default()
    };
    unsafe {
        let _ = SetWindowPos(
            tip,
            HWND_TOPMOST,
            0,
            0,
            0,
            0,
            SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
        );
        SendMessageW(tip, TTM_SETMAXTIPWIDTH, WPARAM(0), LPARAM(340));
        SendMessageW(
            tip,
            TTM_ADDTOOLW,
            WPARAM(0),
            LPARAM(&ti as *const TTTOOLINFOW as isize),
        );
    }
    tip
}

unsafe extern "system" fn mini_wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| unsafe {
        mini_wndproc_inner(hwnd, msg, wparam, lparam)
    })) {
        Ok(res) => res,
        Err(_) => LRESULT(0),
    }
}

unsafe fn mini_wndproc_inner(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if msg == WM_MOUSEACTIVATE {
        return LRESULT(MA_NOACTIVATE as isize);
    }

    let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut MiniInner;
    if raw.is_null() {
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    if msg == WM_NCDESTROY {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        let inner = Box::from_raw(raw);
        drop(inner);
        return DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    let st = &mut *raw;
    match msg {
        WM_LBUTTONDOWN => {
            st.just_dblclicked = false;
            st.dragging = true;
            st.drag_moved = false;
            let _ = GetCursorPos(&mut st.drag_cursor_start);
            let rc = st.current_rect();
            st.drag_win_start = POINT {
                x: rc.left,
                y: rc.top,
            };
            SetCapture(hwnd);
            LRESULT(0)
        }
        WM_MOUSEMOVE => {
            if st.dragging {
                let mut cur = POINT::default();
                let _ = GetCursorPos(&mut cur);
                let dx = cur.x - st.drag_cursor_start.x;
                let dy = cur.y - st.drag_cursor_start.y;
                let thresh_x = GetSystemMetrics(SM_CXDRAG).max(4);
                let thresh_y = GetSystemMetrics(SM_CYDRAG).max(4);
                if !st.drag_moved && (dx.abs() > thresh_x || dy.abs() > thresh_y) {
                    st.drag_moved = true;
                }
                if st.drag_moved {
                    let prev_dpi = st.dpi;
                    st.apply_position(st.drag_win_start.x + dx, st.drag_win_start.y + dy, false);
                    if st.dpi != prev_dpi {
                        st.render();
                    }
                }
            }
            LRESULT(0)
        }
        WM_LBUTTONUP => {
            if st.dragging {
                let moved = st.drag_moved;
                st.dragging = false;
                st.drag_moved = false;
                let _ = ReleaseCapture();
                if moved && !st.just_dblclicked {
                    let rc = st.current_rect();
                    let (cx, cy) = st.apply_position(rc.left, rc.top, true);
                    st.render();
                    st.post_pos(cx, cy);
                }
                st.just_dblclicked = false;
            }
            LRESULT(0)
        }
        WM_CAPTURECHANGED => {
            st.dragging = false;
            st.drag_moved = false;
            LRESULT(0)
        }
        WM_LBUTTONDBLCLK => {
            st.just_dblclicked = true;
            st.dragging = false;
            st.drag_moved = false;
            let _ = ReleaseCapture();
            st.post_cmd(id::MINI_TOGGLE_MAIN);
            LRESULT(0)
        }
        WM_RBUTTONUP => {
            st.show_context_menu();
            LRESULT(0)
        }
        WM_TIMER => {
            if wparam.0 == ANIM_TIMER_ID {
                st.refresh_effective_status();
                st.sync_anim_timer();
                st.render();
                return LRESULT(0);
            }
            if wparam.0 == MENU_TIMER_ID && st.menu_open {
                let l_down = GetAsyncKeyState(VK_LBUTTON.0 as i32) < 0;
                let r_down = GetAsyncKeyState(VK_RBUTTON.0 as i32) < 0;
                if l_down || r_down {
                    let mut pt = POINT::default();
                    if GetCursorPos(&mut pt).is_ok() {
                        let under =
                            windows::Win32::UI::WindowsAndMessaging::WindowFromPoint(pt);
                        let mut cls = [0u16; 32];
                        let n = GetClassNameW(under, &mut cls);
                        let is_menu = n > 0
                            && String::from_utf16_lossy(&cls[..n as usize]) == "#32768";
                        if !is_menu {
                            let _ = EndMenu();
                        }
                    }
                }
                return LRESULT(0);
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

// ---------------------------------------------------------------- geometry

fn scale(px: i32, dpi: u32) -> i32 {
    (px as i64 * dpi as i64 / 96).max(1) as i32
}

pub fn window_size(mode: MiniWindowMode, dpi: u32) -> (i32, i32) {
    match mode {
        MiniWindowMode::Pill => (scale(PILL_W, dpi), scale(PILL_H, dpi)),
        MiniWindowMode::Ball => (scale(BALL_SIZE, dpi), scale(BALL_SIZE, dpi)),
    }
}

/// Clamps `(x, y)` inside `work` and optionally snaps close edges to the
/// left/right sides of `work`. Pure function so multi-monitor edge cases are
/// unit-testable without creating any windows.
pub fn clamp_and_snap(
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    work: RECT,
    snap_threshold: i32,
    snap_margin: i32,
) -> (i32, i32) {
    let mut cx = x;
    if snap_threshold > 0 {
        let dist_left = (cx - work.left).abs();
        let dist_right = (work.right - (cx + w)).abs();
        if dist_left <= snap_threshold && dist_left <= dist_right {
            cx = work.left + snap_margin;
        } else if dist_right <= snap_threshold {
            cx = work.right - w - snap_margin;
        }
    }
    let max_x = (work.right - w).max(work.left);
    let max_y = (work.bottom - h).max(work.top);
    (cx.clamp(work.left, max_x), y.clamp(work.top, max_y))
}

fn work_area_for_rect(rect: RECT) -> RECT {
    unsafe {
        let mon = MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
        let mut mi = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(mon, &mut mi).as_bool() {
            mi.rcWork
        } else {
            RECT {
                left: 0,
                top: 0,
                right: 1920,
                bottom: 1080,
            }
        }
    }
}

fn monitor_dpi_for_rect(rect: RECT) -> Option<u32> {
    unsafe {
        let mon = MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
        let mut x = 0u32;
        let mut y = 0u32;
        if GetDpiForMonitor(mon, windows::Win32::UI::HiDpi::MDT_EFFECTIVE_DPI, &mut x, &mut y)
            .is_ok()
            && x > 0
        {
            Some(x)
        } else {
            None
        }
    }
}

fn resolve_initial_position(
    saved_x: Option<i32>,
    saved_y: Option<i32>,
    w: i32,
    h: i32,
    dpi: u32,
) -> (i32, i32) {
    if let (Some(x), Some(y)) = (saved_x, saved_y) {
        let rc = RECT {
            left: x,
            top: y,
            right: x + w,
            bottom: y + h,
        };
        let work = work_area_for_rect(rc);
        return clamp_and_snap(x, y, w, h, work, 0, 0);
    }
    let work = unsafe {
        let mon = MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTONEAREST);
        let mut mi = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(mon, &mut mi).as_bool() {
            mi.rcWork
        } else {
            RECT {
                left: 0,
                top: 0,
                right: 1920,
                bottom: 1080,
            }
        }
    };
    let margin = scale(DEFAULT_MARGIN, dpi);
    clamp_and_snap(
        work.right - w - margin,
        work.bottom - h - margin,
        w,
        h,
        work,
        0,
        0,
    )
}

fn make_font(dpi: u32) -> HFONT {
    let name = wide("Microsoft YaHei UI");
    let height = -scale(12, dpi);
    unsafe {
        CreateFontW(
            height,
            0,
            0,
            0,
            FW_SEMIBOLD.0 as i32,
            0,
            0,
            0,
            DEFAULT_CHARSET.0 as u32,
            0,
            0,
            ANTIALIASED_QUALITY.0 as u32,
            0,
            pcwstr(&name),
        )
    }
}

pub fn format_delivered_preview(text: &str) -> String {
    let single = text
        .replace(['\r', '\n'], " ")
        .trim()
        .to_string();
    let count = single.chars().count();
    if count == 0 {
        return "已上屏".into();
    }
    if count <= 8 {
        single
    } else {
        let head: String = single.chars().take(8).collect();
        format!("{head}…")
    }
}

pub fn short_mini_error(msg: &str) -> String {
    let trimmed = msg.trim();
    if trimmed.is_empty() {
        return "识别失败".into();
    }
    if trimmed.contains("拦截") || trimmed.contains("本工具") || trimmed.contains("全屏") || trimmed.contains("桌面") || trimmed.contains("管理员") {
        return "前台已拦截".into();
    }
    if trimmed.contains("超时") {
        return "识别超时".into();
    }
    if trimmed.chars().count() > 7 {
        let head: String = trimmed.chars().take(7).collect();
        format!("{head}…")
    } else {
        trimmed.to_string()
    }
}

// ---------------------------------------------------------------- ARGB drawing

#[inline]
fn pack_premul(r: f32, g: f32, b: f32, a: f32) -> u32 {
    let ca = a.clamp(0.0, 1.0);
    let ai = (ca * 255.0 + 0.5) as u32;
    let ri = (r.clamp(0.0, 1.0) * ca * 255.0 + 0.5) as u32;
    let gi = (g.clamp(0.0, 1.0) * ca * 255.0 + 0.5) as u32;
    let bi = (b.clamp(0.0, 1.0) * ca * 255.0 + 0.5) as u32;
    (ai << 24) | (ri << 16) | (gi << 8) | bi
}

#[inline]
fn blend_over(dst: u32, r: f32, g: f32, b: f32, src_a: f32) -> u32 {
    let sa = src_a.clamp(0.0, 1.0);
    if sa <= 0.001 {
        return dst;
    }
    let da = ((dst >> 24) & 0xFF) as f32 / 255.0;
    let dr = ((dst >> 16) & 0xFF) as f32 / 255.0;
    let dg = ((dst >> 8) & 0xFF) as f32 / 255.0;
    let db = (dst & 0xFF) as f32 / 255.0;

    let inv = 1.0 - sa;
    let oa = sa + da * inv;
    let or = r.clamp(0.0, 1.0) * sa + dr * inv;
    let og = g.clamp(0.0, 1.0) * sa + dg * inv;
    let ob = b.clamp(0.0, 1.0) * sa + db * inv;

    let ai = (oa.clamp(0.0, 1.0) * 255.0 + 0.5) as u32;
    let ri = (or.clamp(0.0, oa) * 255.0 + 0.5) as u32;
    let gi = (og.clamp(0.0, oa) * 255.0 + 0.5) as u32;
    let bi = (ob.clamp(0.0, oa) * 255.0 + 0.5) as u32;
    (ai << 24) | (ri << 16) | (gi << 8) | bi
}

#[inline]
fn sd_round_rect(px: f32, py: f32, cx: f32, cy: f32, hw: f32, hh: f32, r: f32) -> f32 {
    let qx = (px - cx).abs() - (hw - r);
    let qy = (py - cy).abs() - (hh - r);
    let ox = qx.max(0.0);
    let oy = qy.max(0.0);
    (ox * ox + oy * oy).sqrt() + qx.max(qy).min(0.0) - r
}

#[inline]
fn sd_segment(px: f32, py: f32, ax: f32, ay: f32, bx: f32, by: f32) -> f32 {
    let pax = px - ax;
    let pay = py - ay;
    let bax = bx - ax;
    let bay = by - ay;
    let denom = (bax * bax + bay * bay).max(1e-6);
    let h = ((pax * bax + pay * bay) / denom).clamp(0.0, 1.0);
    let dx = pax - bax * h;
    let dy = pay - bay * h;
    (dx * dx + dy * dy).sqrt()
}

type Rgb = (f32, f32, f32);

struct Palette {
    bg: Rgb,
    border: Rgb,
    accent: Rgb,
}

struct PaintBuf<'a> {
    pixels: &'a mut [u32],
    w: i32,
    h: i32,
}

impl PaintBuf<'_> {
    fn fill_circle(&mut self, cx: f32, cy: f32, r: f32, rgb: Rgb, alpha: f32) {
        let min_x = (cx - r - 1.5).floor().max(0.0) as i32;
        let max_x = (cx + r + 1.5).ceil().min(self.w as f32) as i32;
        let min_y = (cy - r - 1.5).floor().max(0.0) as i32;
        let max_y = (cy + r + 1.5).ceil().min(self.h as f32) as i32;
        for y in min_y..max_y {
            for x in min_x..max_x {
                let dx = x as f32 + 0.5 - cx;
                let dy = y as f32 + 0.5 - cy;
                let d = (dx * dx + dy * dy).sqrt() - r;
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.0 {
                    let idx = (y * self.w + x) as usize;
                    self.pixels[idx] =
                        blend_over(self.pixels[idx], rgb.0, rgb.1, rgb.2, alpha * cov);
                }
            }
        }
    }

    fn draw_stroke_seg(
        &mut self,
        p0: (f32, f32),
        p1: (f32, f32),
        half_w: f32,
        rgb: Rgb,
        alpha: f32,
    ) {
        let (ax, ay) = p0;
        let (bx, by) = p1;
        let min_x = (ax.min(bx) - half_w - 1.5).floor().max(0.0) as i32;
        let max_x = (ax.max(bx) + half_w + 1.5).ceil().min(self.w as f32) as i32;
        let min_y = (ay.min(by) - half_w - 1.5).floor().max(0.0) as i32;
        let max_y = (ay.max(by) + half_w + 1.5).ceil().min(self.h as f32) as i32;
        for y in min_y..max_y {
            for x in min_x..max_x {
                let d = sd_segment(x as f32 + 0.5, y as f32 + 0.5, ax, ay, bx, by) - half_w;
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.0 {
                    let idx = (y * self.w + x) as usize;
                    self.pixels[idx] =
                        blend_over(self.pixels[idx], rgb.0, rgb.1, rgb.2, alpha * cov);
                }
            }
        }
    }

    fn draw_mic_icon(&mut self, cx: f32, cy: f32, s: f32, rgb: Rgb, alpha: f32) {
        // Capsule mic head.
        self.fill_round_bar(cx, cy - 2.6 * s, 5.4 * s, 9.2 * s, rgb, alpha);

        // Semicircular U-cradle beneath the capsule.
        let cradle_cx = cx;
        let cradle_cy = cy - 1.0 * s;
        let cradle_r = 5.0 * s;
        let half_w = 0.85 * s;
        let min_x = (cradle_cx - cradle_r - half_w - 1.5).floor().max(0.0) as i32;
        let max_x = (cradle_cx + cradle_r + half_w + 1.5)
            .ceil()
            .min(self.w as f32) as i32;
        let min_y = (cradle_cy - half_w - 1.5).floor().max(0.0) as i32;
        let max_y = (cradle_cy + cradle_r + half_w + 1.5)
            .ceil()
            .min(self.h as f32) as i32;
        for y in min_y..max_y {
            let py = y as f32 + 0.5;
            if py < cradle_cy - 0.6 * s {
                continue;
            }
            for x in min_x..max_x {
                let px = x as f32 + 0.5;
                let dx = px - cradle_cx;
                let dy = py - cradle_cy;
                let d = ((dx * dx + dy * dy).sqrt() - cradle_r).abs() - half_w;
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.0 {
                    let idx = (y * self.w + x) as usize;
                    self.pixels[idx] =
                        blend_over(self.pixels[idx], rgb.0, rgb.1, rgb.2, alpha * cov);
                }
            }
        }
        // Short upper tips of U-cradle so endpoints look crisp.
        self.fill_circle(cradle_cx - cradle_r, cradle_cy, half_w, rgb, alpha);
        self.fill_circle(cradle_cx + cradle_r, cradle_cy, half_w, rgb, alpha);

        // Stand stem and base.
        self.draw_stroke_seg(
            (cx, cradle_cy + cradle_r),
            (cx, cy + 7.2 * s),
            0.85 * s,
            rgb,
            alpha,
        );
        self.draw_stroke_seg(
            (cx - 3.2 * s, cy + 7.2 * s),
            (cx + 3.2 * s, cy + 7.2 * s),
            0.85 * s,
            rgb,
            alpha,
        );
    }

    fn fill_round_bar(
        &mut self,
        cx: f32,
        cy: f32,
        bw: f32,
        bh: f32,
        rgb: Rgb,
        alpha: f32,
    ) {
        let hw = bw * 0.5;
        let hh = bh * 0.5;
        let r = hw.min(hh);
        let min_x = (cx - hw - 1.5).floor().max(0.0) as i32;
        let max_x = (cx + hw + 1.5).ceil().min(self.w as f32) as i32;
        let min_y = (cy - hh - 1.5).floor().max(0.0) as i32;
        let max_y = (cy + hh + 1.5).ceil().min(self.h as f32) as i32;
        for y in min_y..max_y {
            for x in min_x..max_x {
                let d = sd_round_rect(x as f32 + 0.5, y as f32 + 0.5, cx, cy, hw, hh, r);
                let cov = (0.5 - d).clamp(0.0, 1.0);
                if cov > 0.0 {
                    let idx = (y * self.w + x) as usize;
                    self.pixels[idx] =
                        blend_over(self.pixels[idx], rgb.0, rgb.1, rgb.2, alpha * cov);
                }
            }
        }
    }
}

fn composite_text(
    dst: &mut DibSurface,
    text_surface: &mut DibSurface,
    font: HFONT,
    text: &str,
    rc: RECT,
    rgb: (f32, f32, f32),
    alpha: f32,
) {
    if text.is_empty() || font.0.is_null() {
        return;
    }
    text_surface.clear();
    let mut wtext = wide(text);
    let len = wtext.len().saturating_sub(1);
    let mut trc = rc;
    unsafe {
        let old = SelectObject(text_surface.hdc, font);
        let _ = SetBkMode(text_surface.hdc, TRANSPARENT);
        let _ = SetTextColor(text_surface.hdc, COLORREF(0x00FF_FFFF));
        DrawTextW(
            text_surface.hdc,
            &mut wtext[..len],
            &mut trc,
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS,
        );
        SelectObject(text_surface.hdc, old);
    }
    let w = dst.width;
    let h = dst.height;
    let src_px = text_surface.pixels();
    let dst_px = dst.pixels_mut();
    let y0 = rc.top.max(0);
    let y1 = rc.bottom.min(h);
    let x0 = rc.left.max(0);
    let x1 = rc.right.min(w);
    for y in y0..y1 {
        let row = (y * w) as usize;
        for x in x0..x1 {
            let sp = src_px[row + x as usize];
            let r = (sp >> 16) & 0xFF;
            let g = (sp >> 8) & 0xFF;
            let b = sp & 0xFF;
            let lum = r.max(g).max(b);
            if lum > 0 {
                let cov = lum as f32 / 255.0;
                let idx = row + x as usize;
                dst_px[idx] = blend_over(dst_px[idx], rgb.0, rgb.1, rgb.2, alpha * cov);
            }
        }
    }
}

fn palette(status: &MiniStatus) -> Palette {
    match status {
        MiniStatus::Stopped | MiniStatus::Disconnected => Palette {
            bg: (0.11, 0.12, 0.15),
            border: (0.32, 0.35, 0.41),
            accent: (0.56, 0.60, 0.67),
        },
        MiniStatus::Idle => Palette {
            bg: (0.10, 0.12, 0.14),
            border: (0.24, 0.56, 0.36),
            accent: (0.23, 0.80, 0.45),
        },
        MiniStatus::Recording { .. } => Palette {
            bg: (0.17, 0.09, 0.10),
            border: (0.84, 0.28, 0.28),
            accent: (0.95, 0.30, 0.28),
        },
        MiniStatus::Processing => Palette {
            bg: (0.16, 0.13, 0.08),
            border: (0.86, 0.60, 0.18),
            accent: (0.96, 0.71, 0.24),
        },
        MiniStatus::Delivered { .. } => Palette {
            bg: (0.08, 0.18, 0.12),
            border: (0.28, 0.82, 0.48),
            accent: (0.36, 0.90, 0.54),
        },
        MiniStatus::Error { .. } => Palette {
            bg: (0.62, 0.14, 0.14),
            border: (0.95, 0.42, 0.40),
            accent: (1.0, 0.92, 0.90),
        },
    }
}

fn render_pill(
    surface: &mut DibSurface,
    text_surface: &mut DibSurface,
    font: HFONT,
    dpi: u32,
    status: &MiniStatus,
    elapsed: f32,
) {
    let w = surface.width;
    let h = surface.height;
    let s = dpi as f32 / 96.0;
    let pad = 2.0 * s;
    let cx = w as f32 * 0.5;
    let cy = h as f32 * 0.5;
    let hw = (w as f32 * 0.5 - pad).max(4.0);
    let hh = (h as f32 * 0.5 - pad).max(4.0);
    let r = hh;
    let border_w = (1.1 * s).max(1.0);

    let pal = palette(status);
    let (bg, border, accent) = (pal.bg, pal.border, pal.accent);
    let pixels = surface.pixels_mut();
    for y in 0..h {
        let py = y as f32 + 0.5;
        let row = (y * w) as usize;
        for x in 0..w {
            let px = x as f32 + 0.5;
            let d = sd_round_rect(px, py, cx, cy, hw, hh, r);
            if d > pad + 1.0 {
                continue;
            }
            // Subtle outer shadow ring for contrast on light backgrounds.
            let mut out = if d > -0.5 {
                let sh = (1.0 - (d / (pad + 0.5)).clamp(0.0, 1.0)).powf(1.8) * 0.24;
                pack_premul(0.0, 0.0, 0.0, sh)
            } else {
                0
            };
            let fill_cov = (0.5 - d).clamp(0.0, 1.0);
            if fill_cov > 0.0 {
                let bg_alpha = if matches!(status, MiniStatus::Error { .. }) {
                    0.94
                } else {
                    0.92
                };
                out = blend_over(out, bg.0, bg.1, bg.2, bg_alpha * fill_cov);
                // Crisp subtle border around the inner rim.
                if d > -border_w - 0.8 {
                    let b_cov = fill_cov * ((d + border_w + 0.6).clamp(0.0, 1.0));
                    let b_alpha = if matches!(
                        status,
                        MiniStatus::Recording { .. } | MiniStatus::Delivered { .. }
                    ) {
                        0.85
                    } else {
                        0.55
                    };
                    out = blend_over(out, border.0, border.1, border.2, b_alpha * b_cov);
                }
            }
            pixels[row + x as usize] = out;
        }
    }

    let mut pb = PaintBuf { pixels, w, h };

    // Status dot on the left.
    let dot_x = pad + 13.0 * s;
    let dot_r = 4.0 * s;
    let show_dot = !matches!(status, MiniStatus::Error { .. });
    if show_dot {
        match status {
            MiniStatus::Stopped | MiniStatus::Disconnected => {
                let pulse = 0.5 + 0.5 * (elapsed * 2.2).sin();
                pb.fill_circle(
                    dot_x,
                    cy,
                    dot_r * (0.9 + 0.1 * pulse),
                    accent,
                    0.55 + 0.35 * pulse,
                );
            }
            MiniStatus::Recording { level } => {
                let pulse = 0.5 + 0.5 * (elapsed * 8.0).sin();
                let halo_r = dot_r + (2.5 + 2.5 * pulse + level * 2.0) * s;
                pb.fill_circle(dot_x, cy, halo_r, accent, 0.28 + 0.22 * pulse);
                pb.fill_circle(dot_x, cy, dot_r, accent, 1.0);
            }
            MiniStatus::Delivered { .. } => {
                pb.fill_circle(dot_x, cy, dot_r + 2.5 * s, accent, 0.26);
                pb.fill_circle(dot_x, cy, dot_r, accent, 1.0);
            }
            MiniStatus::Processing => {
                let pulse = 0.5 + 0.5 * (elapsed * 6.0).sin();
                pb.fill_circle(dot_x, cy, dot_r + 2.0 * s, accent, 0.22 + 0.18 * pulse);
                pb.fill_circle(dot_x, cy, dot_r, accent, 0.95);
            }
            MiniStatus::Idle => {
                pb.fill_circle(dot_x, cy, dot_r + 2.0 * s, accent, 0.20);
                pb.fill_circle(dot_x, cy, dot_r, accent, 1.0);
            }
            MiniStatus::Error { .. } => {}
        }
    }

    // Right-side indicator (live waveform during recording, flowing dots during ASR).
    let mut text_right = w - scale(10, dpi);
    match status {
        MiniStatus::Recording { level } => {
            let bars = 5;
            let bar_w = 2.6 * s;
            let bar_gap = 2.4 * s;
            let total_w = bars as f32 * bar_w + (bars - 1) as f32 * bar_gap;
            let start_x = w as f32 - pad - 11.0 * s - total_w;
            let visual = level.sqrt().clamp(0.18, 1.0);
            for i in 0..bars {
                let wave = 0.55 + 0.45 * ((elapsed * 11.0 + i as f32 * 1.15).sin()).abs();
                let bh = (4.5 + 11.5 * visual * wave) * s;
                let bx = start_x + i as f32 * (bar_w + bar_gap) + bar_w * 0.5;
                let color = if *level > 0.72 && (i == 2 || i == 3) {
                    (0.96, 0.58, 0.20)
                } else {
                    (0.98, 0.45, 0.40)
                };
                pb.fill_round_bar(bx, cy, bar_w, bh, color, 0.95);
            }
            text_right = (start_x - 6.0 * s) as i32;
        }
        MiniStatus::Processing => {
            let dots = 3;
            let dr = 2.2 * s;
            let gap = 6.2 * s;
            let start_x = w as f32 - pad - 13.0 * s - (dots - 1) as f32 * gap;
            let phase = elapsed * 5.2;
            for i in 0..dots {
                let wave = 0.5 + 0.5 * (phase - i as f32 * 0.9).sin();
                let dx = start_x + i as f32 * gap;
                pb.fill_circle(
                    dx,
                    cy,
                    dr * (0.75 + 0.35 * wave),
                    accent,
                    0.35 + 0.65 * wave,
                );
            }
            text_right = (start_x - 8.0 * s) as i32;
        }
        _ => {}
    }

    let (label, text_rgb) = match status {
        MiniStatus::Stopped => ("已停止", (0.80, 0.83, 0.87)),
        MiniStatus::Disconnected => ("未连接", (0.80, 0.83, 0.87)),
        MiniStatus::Idle => ("待命", (0.93, 0.96, 0.95)),
        MiniStatus::Recording { .. } => ("接收中", (1.0, 0.92, 0.92)),
        MiniStatus::Processing => ("识别中…", (1.0, 0.91, 0.72)),
        MiniStatus::Delivered { preview } => {
            return {
                let msg = format!("✓ {preview}");
                let trc = RECT {
                    left: (dot_x + 9.0 * s) as i32,
                    top: 0,
                    right: w - scale(9, dpi),
                    bottom: h,
                };
                composite_text(surface, text_surface, font, &msg, trc, (0.86, 1.0, 0.90), 1.0);
            };
        }
        MiniStatus::Error { message } => {
            let trc = RECT {
                left: scale(12, dpi),
                top: 0,
                right: w - scale(12, dpi),
                bottom: h,
            };
            composite_text(surface, text_surface, font, message, trc, (1.0, 0.96, 0.95), 1.0);
            return;
        }
    };

    let trc = RECT {
        left: (dot_x + 9.0 * s) as i32,
        top: 0,
        right: text_right.max((dot_x + 28.0 * s) as i32),
        bottom: h,
    };
    composite_text(surface, text_surface, font, label, trc, text_rgb, 0.98);
}

fn render_ball(surface: &mut DibSurface, dpi: u32, status: &MiniStatus, elapsed: f32) {
    let w = surface.width;
    let h = surface.height;
    let s = dpi as f32 / 96.0;
    let cx = w as f32 * 0.5;
    let cy = h as f32 * 0.5;
    let r = (w.min(h) as f32 * 0.5 - 2.6 * s).max(8.0);
    let border_w = (2.0 * s).max(1.4);
    let pal = palette(status);
    let (bg, border, accent) = (pal.bg, pal.border, pal.accent);

    let pixels = surface.pixels_mut();
    for y in 0..h {
        let py = y as f32 + 0.5;
        let row = (y * w) as usize;
        for x in 0..w {
            let px = x as f32 + 0.5;
            let dx = px - cx;
            let dy = py - cy;
            let d = (dx * dx + dy * dy).sqrt() - r;
            if d > 3.2 * s {
                continue;
            }
            // Crisp outer shadow + subtle dark halo so the ball reads clearly
            // on both bright white desktops and dark IDEs.
            let mut out = if d > -0.5 {
                let sh = (1.0 - (d / (2.8 * s)).clamp(0.0, 1.0)).powf(1.6) * 0.36;
                pack_premul(0.0, 0.0, 0.0, sh)
            } else {
                0
            };
            let fill_cov = (0.5 - d).clamp(0.0, 1.0);
            if fill_cov > 0.0 {
                let bg_alpha = if matches!(status, MiniStatus::Error { .. }) {
                    0.96
                } else {
                    0.94
                };
                out = blend_over(out, bg.0, bg.1, bg.2, bg_alpha * fill_cov);
                // Crisp outer light contrast hairline on the rim for dark IDEs.
                if d > -0.95 * s {
                    let rim_cov = fill_cov * ((d + 0.95 * s).clamp(0.0, 1.0));
                    out = blend_over(out, 1.0, 1.0, 1.0, 0.16 * rim_cov);
                }
                if d > -border_w - 0.8 {
                    let b_cov = fill_cov * (d + border_w + 0.6).clamp(0.0, 1.0);
                    let pulse = match status {
                        MiniStatus::Recording { .. } => 0.78 + 0.22 * (elapsed * 8.0).sin().abs(),
                        MiniStatus::Stopped | MiniStatus::Disconnected => {
                            0.58 + 0.28 * (elapsed * 2.2).sin()
                        }
                        _ => 0.94,
                    };
                    out = blend_over(out, border.0, border.1, border.2, pulse * b_cov);
                }
                // Subtle top inner specular crescent for spherical clarity.
                if d < -border_w - 0.5 && dy < -r * 0.18 {
                    let top_t = ((-dy - r * 0.18) / (r * 0.78)).clamp(0.0, 1.0);
                    out = blend_over(out, 1.0, 1.0, 1.0, 0.07 * top_t * fill_cov);
                }
            }
            pixels[row + x as usize] = out;
        }
    }

    let mut pb = PaintBuf { pixels, w, h };

    match status {
        MiniStatus::Stopped | MiniStatus::Disconnected => {
            let pulse = 0.5 + 0.5 * (elapsed * 2.2).sin();
            pb.draw_mic_icon(cx, cy + 0.4 * s, s * 0.98, accent, 0.68 + 0.22 * pulse);
            pb.fill_circle(
                cx + 9.2 * s,
                cy + 8.6 * s,
                2.5 * s,
                accent,
                0.70 + 0.25 * pulse,
            );
        }
        MiniStatus::Idle => {
            pb.fill_circle(cx, cy, 11.8 * s, accent, 0.14);
            pb.draw_mic_icon(cx, cy + 0.2 * s, s * 1.02, (0.92, 1.0, 0.95), 0.98);
            // Crisp emerald ready dot at bottom-right shoulder.
            pb.fill_circle(cx + 9.2 * s, cy + 8.6 * s, 3.3 * s, bg, 1.0);
            pb.fill_circle(cx + 9.2 * s, cy + 8.6 * s, 2.4 * s, accent, 1.0);
        }
        MiniStatus::Recording { level } => {
            let bars = 5;
            let bar_w = 2.6 * s;
            let bar_gap = 2.0 * s;
            let total_w = bars as f32 * bar_w + (bars - 1) as f32 * bar_gap;
            let start_x = cx - total_w * 0.5;
            let visual = level.sqrt().clamp(0.22, 1.0);
            for i in 0..bars {
                let wave = 0.5 + 0.5 * ((elapsed * 11.0 + i as f32 * 1.1).sin()).abs();
                let bh = (5.0 + 13.5 * visual * wave) * s;
                let bx = start_x + i as f32 * (bar_w + bar_gap) + bar_w * 0.5;
                let color = if *level > 0.72 && (i == 2 || i == 3) {
                    (0.98, 0.62, 0.22)
                } else {
                    (1.0, 0.45, 0.42)
                };
                pb.fill_round_bar(bx, cy, bar_w, bh, color, 0.96);
            }
        }
        MiniStatus::Processing => {
            let orbit_r = 8.5 * s;
            let base_angle = elapsed * 4.5;
            for i in 0..4 {
                let a = base_angle + i as f32 * (std::f32::consts::TAU / 4.0);
                let dx = cx + a.cos() * orbit_r;
                let dy = cy + a.sin() * orbit_r;
                let fade = 0.35 + 0.65 * ((i + 1) as f32 / 4.0);
                pb.fill_circle(dx, dy, 2.3 * s, accent, fade);
            }
        }
        MiniStatus::Delivered { .. } => {
            // Crisp vector checkmark.
            let ax = cx - 7.5 * s;
            let ay = cy + 0.2 * s;
            let bx = cx - 2.0 * s;
            let by = cy + 5.6 * s;
            let cx2 = cx + 8.0 * s;
            let cy2 = cy - 5.4 * s;
            let thick = 1.6 * s;
            for y in 0..h {
                for x in 0..w {
                    let px = x as f32 + 0.5;
                    let py = y as f32 + 0.5;
                    let d = sd_segment(px, py, ax, ay, bx, by)
                        .min(sd_segment(px, py, bx, by, cx2, cy2));
                    let cov = (thick - d + 0.5).clamp(0.0, 1.0);
                    if cov > 0.0 {
                        let idx = (y * w + x) as usize;
                        pb.pixels[idx] =
                            blend_over(pb.pixels[idx], accent.0, accent.1, accent.2, cov);
                    }
                }
            }
        }
        MiniStatus::Error { .. } => {
            pb.fill_round_bar(cx, cy - 3.2 * s, 3.0 * s, 10.5 * s, accent, 0.98);
            pb.fill_circle(cx, cy + 6.2 * s, 1.8 * s, accent, 0.98);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clamp_and_snap_keeps_window_inside_work_area() {
        let work = RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1040,
        };
        assert_eq!(clamp_and_snap(-50, -20, 148, 34, work, 0, 0), (0, 0));
        assert_eq!(
            clamp_and_snap(2500, 1200, 148, 34, work, 0, 0),
            (1920 - 148, 1040 - 34)
        );
    }

    #[test]
    fn clamp_and_snap_snaps_to_nearest_horizontal_edge() {
        let work = RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1040,
        };
        assert_eq!(clamp_and_snap(6, 200, 148, 34, work, 14, 8), (8, 200));
        assert_eq!(
            clamp_and_snap(1920 - 148 - 5, 200, 148, 34, work, 14, 8),
            (1920 - 148 - 8, 200)
        );
        // Far from edges: stays put.
        assert_eq!(clamp_and_snap(500, 200, 148, 34, work, 14, 8), (500, 200));
    }

    #[test]
    fn delivered_preview_and_short_error_truncate_cleanly() {
        assert_eq!(format_delivered_preview(""), "已上屏");
        assert_eq!(format_delivered_preview("，"), "，");
        assert_eq!(format_delivered_preview("你好世界"), "你好世界");
        let long = format_delivered_preview("一二三四五六七八九十");
        assert_eq!(long, "一二三四五六七八…");

        assert_eq!(short_mini_error("焦点在本工具自己的窗口上"), "前台已拦截");
        assert_eq!(short_mini_error("识别超时"), "识别超时");
        assert_eq!(short_mini_error(""), "识别失败");
    }

    #[test]
    fn window_size_scales_with_dpi() {
        assert_eq!(window_size(MiniWindowMode::Pill, 96), (164, 34));
        assert_eq!(window_size(MiniWindowMode::Ball, 96), (44, 44));
        assert_eq!(window_size(MiniWindowMode::Pill, 144), (246, 51));
        assert_eq!(window_size(MiniWindowMode::Ball, 144), (66, 66));
    }
}
