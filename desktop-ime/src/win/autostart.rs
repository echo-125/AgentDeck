//! Windows per-user auto-start helper (`HKCU\...\Run\AgentDeckIME`).
//!
//! Uses `advapi32.dll` directly so we add zero Cargo dependencies or feature
//! flags and require no administrator privileges.

use std::path::Path;

use crate::win::{from_wide, wide};

pub const RUN_SUBKEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
pub const VALUE_NAME: &str = "AgentDeckIME";

const HKEY_CURRENT_USER: isize = -2147483647; // 0x80000001u32 as i32 as isize
const KEY_READ: u32 = 0x0002_0019;
const KEY_WRITE: u32 = 0x0002_0006;
const REG_SZ: u32 = 1;
const ERROR_SUCCESS: i32 = 0;
const ERROR_FILE_NOT_FOUND: i32 = 2;

#[link(name = "advapi32")]
extern "system" {
    fn RegOpenKeyExW(
        hkey: isize,
        sub_key: *const u16,
        options: u32,
        sam_desired: u32,
        result: *mut isize,
    ) -> i32;
    fn RegCloseKey(hkey: isize) -> i32;
    fn RegQueryValueExW(
        hkey: isize,
        value_name: *const u16,
        reserved: *mut u32,
        value_type: *mut u32,
        data: *mut u8,
        data_len: *mut u32,
    ) -> i32;
    fn RegSetValueExW(
        hkey: isize,
        value_name: *const u16,
        reserved: u32,
        value_type: u32,
        data: *const u8,
        data_len: u32,
    ) -> i32;
    fn RegDeleteValueW(hkey: isize, value_name: *const u16) -> i32;
}

struct RegKey(isize);

impl Drop for RegKey {
    fn drop(&mut self) {
        if self.0 != 0 {
            unsafe {
                RegCloseKey(self.0);
            }
        }
    }
}

/// Formats the canonical auto-start command line stored in `HKCU\...\Run`.
pub fn format_command_line(exe_path: &Path) -> String {
    format!("\"{}\" --minimized", exe_path.display())
}

/// Reads the currently registered command line, if any.
pub fn read_command_line() -> Option<String> {
    let subkey = wide(RUN_SUBKEY);
    let val = wide(VALUE_NAME);
    let mut hkey: isize = 0;
    let rc = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_READ, &mut hkey) };
    if rc != ERROR_SUCCESS || hkey == 0 {
        return None;
    }
    let _guard = RegKey(hkey);
    let mut ty: u32 = 0;
    let mut byte_len: u32 = 0;
    let rc = unsafe {
        RegQueryValueExW(
            hkey,
            val.as_ptr(),
            std::ptr::null_mut(),
            &mut ty,
            std::ptr::null_mut(),
            &mut byte_len,
        )
    };
    if rc != ERROR_SUCCESS || ty != REG_SZ || !(2..=32 * 1024).contains(&byte_len) {
        return None;
    }
    let mut buf = vec![0u16; (byte_len as usize).div_ceil(2)];
    let rc = unsafe {
        RegQueryValueExW(
            hkey,
            val.as_ptr(),
            std::ptr::null_mut(),
            &mut ty,
            buf.as_mut_ptr() as *mut u8,
            &mut byte_len,
        )
    };
    if rc != ERROR_SUCCESS {
        return None;
    }
    let s = from_wide(&buf).trim().to_string();
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

/// True when `HKCU\...\Run\AgentDeckIME` currently exists.
pub fn is_enabled() -> bool {
    read_command_line().is_some()
}

/// Enables or disables per-user auto-start for the current executable.
pub fn set_enabled(enabled: bool) -> Result<(), String> {
    let subkey = wide(RUN_SUBKEY);
    let val = wide(VALUE_NAME);
    let mut hkey: isize = 0;
    let rc = unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_WRITE, &mut hkey) };
    if rc != ERROR_SUCCESS || hkey == 0 {
        return Err(format!("打开开机自启注册表失败 (code {rc})"));
    }
    let _guard = RegKey(hkey);

    if enabled {
        let exe = std::env::current_exe().map_err(|e| format!("获取当前程序路径失败: {e}"))?;
        let cmd = format_command_line(&exe);
        let cmd_w = wide(&cmd);
        let bytes = (cmd_w.len() * 2) as u32;
        let rc = unsafe {
            RegSetValueExW(
                hkey,
                val.as_ptr(),
                0,
                REG_SZ,
                cmd_w.as_ptr() as *const u8,
                bytes,
            )
        };
        if rc != ERROR_SUCCESS {
            return Err(format!("写入开机自启注册表失败 (code {rc})"));
        }
    } else {
        let rc = unsafe { RegDeleteValueW(hkey, val.as_ptr()) };
        if rc != ERROR_SUCCESS && rc != ERROR_FILE_NOT_FOUND {
            return Err(format!("移除开机自启注册表失败 (code {rc})"));
        }
    }
    Ok(())
}

/// Returns true when the command-line slice includes `--minimized`.
pub fn has_minimized_arg(args: impl IntoIterator<Item = String>) -> bool {
    args.into_iter()
        .any(|a| a.eq_ignore_ascii_case("--minimized"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_command_line_quotes_exe_and_appends_minimized() {
        let path = Path::new(r"C:\Program Files\AgentDeck\AgentDeck.exe");
        assert_eq!(
            format_command_line(path),
            r#""C:\Program Files\AgentDeck\AgentDeck.exe" --minimized"#
        );
    }

    #[test]
    fn has_minimized_arg_matches_case_insensitively() {
        assert!(has_minimized_arg(vec!["app.exe".into(), "--minimized".into()]));
        assert!(has_minimized_arg(vec!["app.exe".into(), "--MINIMIZED".into()]));
        assert!(!has_minimized_arg(vec!["app.exe".into(), "--other".into()]));
        assert!(!has_minimized_arg(Vec::<String>::new()));
    }
}
