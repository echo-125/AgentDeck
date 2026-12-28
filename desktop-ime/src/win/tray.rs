//! System tray icon and its context menu.

use windows::Win32::Foundation::{HWND, LPARAM, POINT, WPARAM};
use windows::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_INFO, NIM_ADD, NIM_DELETE,
    NIM_MODIFY, NOTIFYICONDATAW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, DestroyMenu, GetCursorPos, PostMessageW, SetForegroundWindow,
    TrackPopupMenu, HICON, MF_CHECKED, MF_SEPARATOR, MF_STRING, MF_UNCHECKED, TPM_LEFTALIGN,
    TPM_RETURNCMD, TPM_RIGHTBUTTON, WM_LBUTTONDBLCLK, WM_LBUTTONUP, WM_NULL, WM_RBUTTONUP,
};

use crate::ui::layout::id;
use crate::win::{pcwstr, wide};

/// Callback message the tray icon posts to the main window.
pub const TRAY_CALLBACK: u32 = windows::Win32::UI::WindowsAndMessaging::WM_APP + 20;

pub struct Tray {
    hwnd: HWND,
    added: bool,
}

impl Tray {
    pub fn add(hwnd: HWND, icon: HICON, tip: &str) -> Tray {
        let mut data = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
            uCallbackMessage: TRAY_CALLBACK,
            hIcon: icon,
            ..Default::default()
        };
        let t = wide(tip);
        let n = t.len().min(data.szTip.len());
        data.szTip[..n].copy_from_slice(&t[..n]);

        let added = unsafe { Shell_NotifyIconW(NIM_ADD, &data).as_bool() };
        Tray { hwnd, added }
    }

    /// Shows the context menu and returns the chosen command id, or 0.
    pub fn popup_menu(&self, auto_inject: bool, engine_running: bool, mini_enabled: bool) -> i32 {
        unsafe {
            let Ok(menu) = CreatePopupMenu() else {
                return 0;
            };
            let open = wide("打开主窗口");
            let toggle = wide("自动上屏");
            let mini = wide("显示迷你悬浮窗");
            let engine = wide(if engine_running {
                "停止 ASR 服务"
            } else {
                "启动 ASR 服务"
            });
            let quit = wide("退出");

            let _ = AppendMenuW(menu, MF_STRING, id::TRAY_OPEN as usize, pcwstr(&open));
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, pcwstr(&wide("")));
            let _ = AppendMenuW(
                menu,
                // Off is simply unchecked, not greyed out: a greyed item cannot
                // be clicked, which made the toggle one-way.
                MF_STRING
                    | if auto_inject {
                        MF_CHECKED
                    } else {
                        MF_UNCHECKED
                    },
                id::TRAY_TOGGLE_INJECT as usize,
                pcwstr(&toggle),
            );
            let _ = AppendMenuW(
                menu,
                MF_STRING
                    | if mini_enabled {
                        MF_CHECKED
                    } else {
                        MF_UNCHECKED
                    },
                id::TRAY_TOGGLE_MINI as usize,
                pcwstr(&mini),
            );
            let _ = AppendMenuW(
                menu,
                MF_STRING,
                id::TRAY_TOGGLE_ENGINE as usize,
                pcwstr(&engine),
            );
            let _ = AppendMenuW(menu, MF_SEPARATOR, 0, pcwstr(&wide("")));
            let _ = AppendMenuW(menu, MF_STRING, id::TRAY_QUIT as usize, pcwstr(&quit));

            let mut pt = POINT::default();
            let _ = GetCursorPos(&mut pt);
            // Required so the menu closes when the user clicks elsewhere.
            let _ = SetForegroundWindow(self.hwnd);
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
            let _ = DestroyMenu(menu);
            // Required by the shell so the menu dismisses on an outside click.
            let _ = PostMessageW(self.hwnd, WM_NULL, WPARAM(0), LPARAM(0));
            cmd
        }
    }

    /// Displays a system tray balloon notification (`NIF_INFO`).
    pub fn show_balloon(&self, title: &str, text: &str) {
        if !self.added {
            return;
        }
        let mut data = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.hwnd,
            uID: 1,
            uFlags: NIF_INFO,
            dwInfoFlags: NIIF_INFO,
            ..Default::default()
        };
        let t = wide(title);
        let tn = t.len().min(data.szInfoTitle.len());
        data.szInfoTitle[..tn].copy_from_slice(&t[..tn]);
        let b = wide(text);
        let bn = b.len().min(data.szInfo.len());
        data.szInfo[..bn].copy_from_slice(&b[..bn]);
        unsafe {
            let _ = Shell_NotifyIconW(NIM_MODIFY, &data);
        }
    }

    /// True when the click that arrived is a right click on the icon.
    pub fn is_right_click(lparam: isize) -> bool {
        (lparam as u32 & 0xFFFF) == WM_RBUTTONUP
    }

    /// True when the tray notification is a left click / double click on the
    /// icon. Everything else (notably `WM_MOUSEMOVE`, which the shell posts as
    /// the pointer passes over the icon) must be ignored.
    pub fn is_left_click(lparam: isize) -> bool {
        let event = lparam as u32 & 0xFFFF;
        event == WM_LBUTTONUP || event == WM_LBUTTONDBLCLK
    }
}

impl Drop for Tray {
    fn drop(&mut self) {
        if self.added {
            let data = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: self.hwnd,
                uID: 1,
                ..Default::default()
            };
            unsafe {
                let _ = Shell_NotifyIconW(NIM_DELETE, &data);
            }
            self.added = false;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn right_click_detection_matches_the_low_word() {
        assert!(Tray::is_right_click(WM_RBUTTONUP as isize));
        assert!(!Tray::is_right_click(
            windows::Win32::UI::WindowsAndMessaging::WM_LBUTTONUP as isize
        ));
    }

    #[test]
    fn hover_moves_are_not_clicks() {
        use windows::Win32::UI::WindowsAndMessaging::WM_MOUSEMOVE;
        assert!(!Tray::is_right_click(WM_MOUSEMOVE as isize));
        assert!(!Tray::is_left_click(WM_MOUSEMOVE as isize));
        assert!(Tray::is_left_click(WM_LBUTTONUP as isize));
        assert!(Tray::is_left_click(WM_LBUTTONDBLCLK as isize));
        assert!(!Tray::is_left_click(WM_RBUTTONUP as isize));
    }

    #[test]
    fn tray_callback_is_in_the_app_range() {
        const _: () = assert!(TRAY_CALLBACK >= windows::Win32::UI::WindowsAndMessaging::WM_APP);
    }
}
