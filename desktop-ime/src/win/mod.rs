//! Windows-specific surfaces: window plumbing, tray, clipboard injection,
//! microphone capture, file dialogs.

pub mod autostart;
pub mod dialog;
pub mod image;
pub mod inject;
pub mod job;
pub mod log;
pub mod mem;
pub mod mic;
pub mod tray;

use windows::core::PCWSTR;

pub use crate::state::{Notify, MSG_NOTIFY};

/// UTF-16 with a terminating NUL, for the `*W` APIs.
pub fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

pub fn pcwstr(buf: &[u16]) -> PCWSTR {
    PCWSTR(buf.as_ptr())
}

/// Reads a `&str` out of a UTF-16 buffer returned by a `*W` call.
pub fn from_wide(buf: &[u16]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..end])
}

/// Posts a UI notification. Safe from any thread; a zero handle (window not
/// created yet) is silently ignored. Returns whether the message was queued.
pub fn post_notify(hwnd: *mut std::ffi::c_void, tag: Notify) -> bool {
    if hwnd.is_null() {
        return false;
    }
    use windows::Win32::Foundation::{HWND, LPARAM, WPARAM};
    use windows::Win32::UI::WindowsAndMessaging::PostMessageW;
    unsafe { PostMessageW(HWND(hwnd), MSG_NOTIFY, WPARAM(tag as usize), LPARAM(0)).is_ok() }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wide_appends_a_nul() {
        assert_eq!(wide("ab"), vec![97, 98, 0]);
        assert_eq!(wide(""), vec![0]);
    }

    #[test]
    fn from_wide_stops_at_the_terminator() {
        assert_eq!(from_wide(&[97, 98, 0, 99]), "ab");
        assert_eq!(from_wide(&[97, 98]), "ab");
        assert_eq!(from_wide(&[]), "");
    }

    #[test]
    fn posting_before_the_window_exists_is_a_no_op() {
        post_notify(std::ptr::null_mut(), Notify::Status);
    }
}
