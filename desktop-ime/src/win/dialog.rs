//! Native file pickers.

use windows::core::PCWSTR;
use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Controls::Dialogs::{
    GetOpenFileNameW, OPENFILENAMEW, OFN_FILEMUSTEXIST, OFN_NOCHANGEDIR, OFN_PATHMUSTEXIST,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;

use crate::win::{pcwstr, wide};

fn pick(hwnd: HWND, filter: &str, title: &str, default_ext: &str) -> Option<String> {
    let mut buf = vec![0u16; 1024];
    let filter = wide(filter);
    let title_w = wide(title);
    let ext = wide(default_ext);
    let mut ofn = OPENFILENAMEW {
        lStructSize: std::mem::size_of::<OPENFILENAMEW>() as u32,
        hwndOwner: hwnd,
        hInstance: windows::Win32::Foundation::HINSTANCE(unsafe { GetModuleHandleW(None) }.map(|m| m.0).unwrap_or(std::ptr::null_mut())),
        lpstrFilter: pcwstr(&filter),
        lpstrFile: windows::core::PWSTR(buf.as_mut_ptr()),
        nMaxFile: buf.len() as u32,
        lpstrTitle: pcwstr(&title_w),
        Flags: OFN_FILEMUSTEXIST | OFN_PATHMUSTEXIST | OFN_NOCHANGEDIR,
        lpstrDefExt: pcwstr(&ext),
        ..Default::default()
    };
    let ok = unsafe { GetOpenFileNameW(&mut ofn) };
    if !ok.as_bool() {
        return None;
    }
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    Some(String::from_utf16_lossy(&buf[..len]))
}

pub fn pick_wav(hwnd: HWND) -> Option<String> {
    pick(hwnd, "WAV 音频\0*.wav\0所有文件\0*.*\0", "选择要转写的 WAV", "wav")
}

pub fn pick_model(hwnd: HWND) -> Option<String> {
    pick(
        hwnd,
        "ASR 模型\0*.bin;*.gguf;*.onnx\0所有文件\0*.*\0",
        "导入 ASR 模型",
        "bin",
    )
}

#[allow(dead_code)]
fn _unused(_: PCWSTR) {}
