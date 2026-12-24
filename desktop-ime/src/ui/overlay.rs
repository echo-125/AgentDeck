//! Minimal click-through native Win32 floating status pill.
//!
//! Zero external crates, no extra thread, no GPU context: paints on demand with
//! standard GDI double buffering and lives on the main window's message pump.
//! Positioned near the bottom-center of the monitor that holds the cursor.

use std::sync::Once;
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{COLORREF, HWND, POINT, RECT, SIZE};
use windows::Win32::Graphics::Gdi::{
    BeginPaint, CreateFontW, CreateSolidBrush, DeleteObject, DrawTextW, EndPaint, FillRect,
    GetMonitorInfoW, InvalidateRect, MonitorFromPoint, RoundRect, SelectObject, SetBkMode,
    SetTextColor, CLEARTYPE_QUALITY, DEFAULT_CHARSET, DT_LEFT, DT_NOPREFIX, DT_SINGLELINE,
    DT_VCENTER, FW_SEMIBOLD, HFONT, MONITORINFO, MONITOR_DEFAULTTONEAREST, PAINTSTRUCT,
    TRANSPARENT,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GetCursorPos, RegisterClassExW,
    SetLayeredWindowAttributes, SetWindowPos, ShowWindow, HWND_TOPMOST, LWA_ALPHA, SWP_NOACTIVATE,
    SW_HIDE, SW_SHOWNOACTIVATE, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
    WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};

use crate::win::{pcwstr, wide};

const OVERLAY_CLASS: &str = "AgentDeckIMEOverlay";
const ERROR_DURATION: Duration = Duration::from_millis(1500);
const PILL_W: i32 = 220;
const PILL_H: i32 = 38;
const BOTTOM_MARGIN: i32 = 72;

#[derive(Debug, Clone, PartialEq)]
pub enum OverlayView {
    Hidden,
    Recording { level: f32 },
    Processing,
    Error(String),
}

pub struct Overlay {
    hwnd: HWND,
    font: HFONT,
    dpi: u32,
    view: OverlayView,
    error_until: Option<Instant>,
    last_error_text: String,
}

impl Overlay {
    pub fn create(dpi: u32) -> Option<Overlay> {
        static REGISTER: Once = Once::new();
        REGISTER.call_once(|| unsafe {
            let class = wide(OVERLAY_CLASS);
            let hinst = GetModuleHandleW(None).unwrap_or_default();
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(overlay_wndproc),
                hInstance: hinst.into(),
                lpszClassName: pcwstr(&class),
                ..Default::default()
            };
            RegisterClassExW(&wc);
        });

        let class = wide(OVERLAY_CLASS);
        let hinst = unsafe { GetModuleHandleW(None).ok()? };
        let w = scale(PILL_W, dpi);
        let h = scale(PILL_H, dpi);
        let hwnd = unsafe {
            CreateWindowExW(
                WS_EX_LAYERED
                    | WS_EX_TRANSPARENT
                    | WS_EX_TOPMOST
                    | WS_EX_TOOLWINDOW
                    | WS_EX_NOACTIVATE,
                pcwstr(&class),
                pcwstr(&wide("")),
                WS_POPUP,
                0,
                0,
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
        unsafe {
            let _ = SetLayeredWindowAttributes(hwnd, COLORREF(0), 232, LWA_ALPHA);
        }
        let font = make_font(dpi);
        let ov = Overlay {
            hwnd,
            font,
            dpi: dpi.max(96),
            view: OverlayView::Hidden,
            error_until: None,
            last_error_text: String::new(),
        };
        unsafe {
            let state_ptr = Box::into_raw(Box::new(PaintState {
                font,
                view: OverlayView::Hidden,
            }));
            windows::Win32::UI::WindowsAndMessaging::SetWindowLongPtrW(
                hwnd,
                windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
                state_ptr as isize,
            );
        }
        Some(ov)
    }

    pub fn update_from_status(&mut self, enabled: bool, phase: &str, level: f32, err_text: &str) {
        if !enabled {
            self.set_view(OverlayView::Hidden);
            return;
        }
        let now = Instant::now();
        let next = match phase {
            "录音中" => {
                self.error_until = None;
                OverlayView::Recording {
                    level: level.clamp(0.0, 1.0),
                }
            }
            "推理中" => {
                self.error_until = None;
                OverlayView::Processing
            }
            "出错" => {
                let msg = short_error(err_text);
                if msg != self.last_error_text || self.error_until.is_none() {
                    self.last_error_text = msg.clone();
                    self.error_until = Some(now + ERROR_DURATION);
                }
                if self.error_until.is_some_and(|until| now < until) {
                    OverlayView::Error(msg)
                } else {
                    OverlayView::Hidden
                }
            }
            _ => {
                if self.error_until.is_some_and(|until| now < until) {
                    OverlayView::Error(self.last_error_text.clone())
                } else {
                    self.error_until = None;
                    self.last_error_text.clear();
                    OverlayView::Hidden
                }
            }
        };
        self.set_view(next);
    }

    fn set_view(&mut self, next: OverlayView) {
        let changed = self.view != next;
        let was_hidden = matches!(self.view, OverlayView::Hidden);
        let now_hidden = matches!(next, OverlayView::Hidden);
        self.view = next.clone();

        unsafe {
            let ptr = windows::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                self.hwnd,
                windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
            ) as *mut PaintState;
            if !ptr.is_null() {
                (*ptr).view = next;
            }
        }

        if now_hidden {
            if !was_hidden {
                unsafe {
                    let _ = ShowWindow(self.hwnd, SW_HIDE);
                }
            }
            return;
        }
        if was_hidden {
            self.reposition_near_cursor();
            unsafe {
                let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            }
        }
        if changed {
            unsafe {
                let _ = InvalidateRect(self.hwnd, None, false);
            }
        }
    }

    fn reposition_near_cursor(&self) {
        let w = scale(PILL_W, self.dpi);
        let h = scale(PILL_H, self.dpi);
        let margin = scale(BOTTOM_MARGIN, self.dpi);
        let mut pt = POINT::default();
        let rc = unsafe {
            let _ = GetCursorPos(&mut pt);
            let mon = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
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
        let x = rc.left + (rc.right - rc.left - w) / 2;
        let y = (rc.bottom - margin - h).max(rc.top + 8);
        unsafe {
            let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
        }
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        if !self.hwnd.is_invalid() {
            unsafe {
                let ptr = windows::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(
                    self.hwnd,
                    windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
                ) as *mut PaintState;
                windows::Win32::UI::WindowsAndMessaging::SetWindowLongPtrW(
                    self.hwnd,
                    windows::Win32::UI::WindowsAndMessaging::GWLP_USERDATA,
                    0,
                );
                if !ptr.is_null() {
                    drop(Box::from_raw(ptr));
                }
                let _ = DestroyWindow(self.hwnd);
            }
            self.hwnd = HWND::default();
        }
        if !self.font.0.is_null() {
            unsafe {
                let _ = DeleteObject(self.font);
            }
            self.font = HFONT::default();
        }
    }
}

struct PaintState {
    font: HFONT,
    view: OverlayView,
}

fn scale(px: i32, dpi: u32) -> i32 {
    (px as i64 * dpi as i64 / 96) as i32
}

fn make_font(dpi: u32) -> HFONT {
    let name = wide("Microsoft YaHei UI");
    let height = -scale(14, dpi);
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
            CLEARTYPE_QUALITY.0 as u32,
            0,
            pcwstr(&name),
        )
    }
}

fn short_error(msg: &str) -> String {
    let trimmed = msg.trim();
    if trimmed.is_empty() {
        return "识别出错".into();
    }
    let s: String = trimmed.chars().take(18).collect();
    if trimmed.chars().count() > 18 {
        format!("{s}…")
    } else {
        s
    }
}

unsafe extern "system" fn overlay_wndproc(
    hwnd: HWND,
    msg: u32,
    wparam: windows::Win32::Foundation::WPARAM,
    lparam: windows::Win32::Foundation::LPARAM,
) -> windows::Win32::Foundation::LRESULT {
    use windows::Win32::Foundation::LRESULT;
    use windows::Win32::UI::WindowsAndMessaging::{GetClientRect, GWLP_USERDATA, WM_PAINT};

    if msg == WM_PAINT {
        let mut ps = PAINTSTRUCT::default();
        let hdc = BeginPaint(hwnd, &mut ps);
        let ptr = windows::Win32::UI::WindowsAndMessaging::GetWindowLongPtrW(hwnd, GWLP_USERDATA)
            as *const PaintState;
        if !ptr.is_null() {
            let st = &*ptr;
            let mut rc = RECT::default();
            let _ = GetClientRect(hwnd, &mut rc);
            let (bg, fg, label, bar) = match &st.view {
                OverlayView::Recording { level } => (
                    COLORREF(0x002B241E),
                    COLORREF(0x00F5F5F5),
                    "录音中".to_string(),
                    Some((*level, COLORREF(0x0066D15A))),
                ),
                OverlayView::Processing => (
                    COLORREF(0x0033291E),
                    COLORREF(0x00FFDCA8),
                    "识别中…".to_string(),
                    None,
                ),
                OverlayView::Error(msg) => (
                    COLORREF(0x002B26B8),
                    COLORREF(0x00FFFFFF),
                    msg.clone(),
                    None,
                ),
                OverlayView::Hidden => (
                    COLORREF(0x002B241E),
                    COLORREF(0x00FFFFFF),
                    String::new(),
                    None,
                ),
            };
            let bg_brush = CreateSolidBrush(bg);
            let old_brush = SelectObject(hdc, bg_brush);
            let null_pen = windows::Win32::Graphics::Gdi::GetStockObject(
                windows::Win32::Graphics::Gdi::NULL_PEN,
            );
            let old_pen = SelectObject(hdc, null_pen);
            let _ = FillRect(hdc, &rc, bg_brush);
            let _ = RoundRect(hdc, rc.left, rc.top, rc.right, rc.bottom, 14, 14);
            SelectObject(hdc, old_pen);
            SelectObject(hdc, old_brush);
            let _ = DeleteObject(bg_brush);

            let old_font = SelectObject(hdc, st.font);
            let _ = SetBkMode(hdc, TRANSPARENT);
            let _ = SetTextColor(hdc, fg);
            let mut text_rc = RECT {
                left: rc.left + 16,
                top: rc.top,
                right: if bar.is_some() {
                    rc.left + 84
                } else {
                    rc.right - 12
                },
                bottom: rc.bottom,
            };
            let mut w = wide(&label);
            let len = w.len().saturating_sub(1) as i32;
            DrawTextW(
                hdc,
                &mut w[..len as usize],
                &mut text_rc,
                DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX,
            );
            SelectObject(hdc, old_font);

            if let Some((lvl, color)) = bar {
                let track = RECT {
                    left: rc.left + 86,
                    top: rc.top + (rc.bottom - rc.top) / 2 - 4,
                    right: rc.right - 16,
                    bottom: rc.top + (rc.bottom - rc.top) / 2 + 4,
                };
                let track_brush = CreateSolidBrush(COLORREF(0x004A443D));
                let _ = FillRect(hdc, &track, track_brush);
                let _ = DeleteObject(track_brush);

                let visual = lvl.sqrt().clamp(0.08, 1.0);
                let filled_w = ((track.right - track.left) as f32 * visual) as i32;
                let fill = RECT {
                    left: track.left,
                    top: track.top,
                    right: (track.left + filled_w).min(track.right),
                    bottom: track.bottom,
                };
                let fill_brush = CreateSolidBrush(color);
                let _ = FillRect(hdc, &fill, fill_brush);
                let _ = DeleteObject(fill_brush);
            }
        }
        let _ = EndPaint(hwnd, &ps);
        let _ = SIZE::default();
        return LRESULT(0);
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn short_error_truncates_long_messages() {
        assert_eq!(short_error(""), "识别出错");
        assert_eq!(short_error("超时"), "超时");
        let long = "这是一段非常非常非常非常非常长的错误提示信息";
        let out = short_error(long);
        assert!(out.ends_with('…'));
        assert!(out.chars().count() <= 19);
    }
}
