//! Zero-dependency image decoding (JPEG / PNG / BMP) to standard 24-bit BGR
//! bottom-up `CF_DIB` bytes via the OS-bundled `gdiplus.dll`.
//!
//! Every GDI+, `IStream`, and `HGLOBAL` handle is wrapped in RAII guards so no
//! resource leaks on any error path.

use std::ffi::c_void;
use std::sync::OnceLock;

use windows::Win32::Foundation::GlobalFree;
use windows::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
use windows::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};

use crate::win::wide;

/// Maximum encoded image payload accepted over TCP (`0x0E`) or HTTP.
pub const MAX_IMAGE_BYTES: usize = 12 * 1024 * 1024;
/// Guard against decompression bombs.
const MAX_IMAGE_DIM: u32 = 16_384;
const MAX_IMAGE_PIXELS: u64 = 64_000_000;

/// GDI+ constants.
const PIXEL_FORMAT_24BPP_RGB: i32 = 0x0002_1808; // BGR byte order in memory
const IMAGE_LOCK_MODE_READ: u32 = 0x0001;

#[repr(C)]
struct GdiplusStartupInput {
    gdiplus_version: u32,
    debug_event_callback: usize,
    suppress_background_thread: i32,
    suppress_external_codecs: i32,
}

#[repr(C)]
struct GpRect {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
}

#[repr(C)]
struct BitmapData {
    width: u32,
    height: u32,
    stride: i32,
    pixel_format: i32,
    scan0: *mut c_void,
    reserved: usize,
}

type FnStartup = unsafe extern "system" fn(
    *mut usize,
    *const GdiplusStartupInput,
    *mut c_void,
) -> i32;
type FnShutdown = unsafe extern "system" fn(usize);
type FnCreateBitmapFromStream =
    unsafe extern "system" fn(*mut c_void, *mut *mut c_void) -> i32;
type FnDisposeImage = unsafe extern "system" fn(*mut c_void) -> i32;
type FnGetImageWidth = unsafe extern "system" fn(*mut c_void, *mut u32) -> i32;
type FnGetImageHeight = unsafe extern "system" fn(*mut c_void, *mut u32) -> i32;
type FnBitmapLockBits = unsafe extern "system" fn(
    *mut c_void,
    *const GpRect,
    u32,
    i32,
    *mut BitmapData,
) -> i32;
type FnBitmapUnlockBits = unsafe extern "system" fn(*mut c_void, *mut BitmapData) -> i32;

struct GdiplusApi {
    startup: FnStartup,
    shutdown: FnShutdown,
    create_bitmap_from_stream: FnCreateBitmapFromStream,
    dispose_image: FnDisposeImage,
    get_width: FnGetImageWidth,
    get_height: FnGetImageHeight,
    lock_bits: FnBitmapLockBits,
    unlock_bits: FnBitmapUnlockBits,
}

// Function pointers from a loaded OS DLL are process-lifetime and Send+Sync.
unsafe impl Send for GdiplusApi {}
unsafe impl Sync for GdiplusApi {}

fn gdiplus() -> Result<&'static GdiplusApi, String> {
    static API: OnceLock<Result<GdiplusApi, String>> = OnceLock::new();
    API.get_or_init(|| unsafe {
        let name = wide("gdiplus.dll");
        let hmod = LoadLibraryW(crate::win::pcwstr(&name))
            .map_err(|e| format!("加载 gdiplus.dll 失败: {e}"))?;
        macro_rules! sym {
            ($s:literal, $ty:ty) => {{
                let ptr = GetProcAddress(hmod, windows::core::PCSTR(concat!($s, "\0").as_ptr()))
                    .ok_or_else(|| format!("gdiplus.dll 缺少符号 {}", $s))?;
                std::mem::transmute::<unsafe extern "system" fn() -> isize, $ty>(ptr)
            }};
        }
        Ok(GdiplusApi {
            startup: sym!("GdiplusStartup", FnStartup),
            shutdown: sym!("GdiplusShutdown", FnShutdown),
            create_bitmap_from_stream: sym!(
                "GdipCreateBitmapFromStream",
                FnCreateBitmapFromStream
            ),
            dispose_image: sym!("GdipDisposeImage", FnDisposeImage),
            get_width: sym!("GdipGetImageWidth", FnGetImageWidth),
            get_height: sym!("GdipGetImageHeight", FnGetImageHeight),
            lock_bits: sym!("GdipBitmapLockBits", FnBitmapLockBits),
            unlock_bits: sym!("GdipBitmapUnlockBits", FnBitmapUnlockBits),
        })
    })
    .as_ref()
    .map_err(Clone::clone)
}

#[link(name = "ole32")]
extern "system" {
    fn CreateStreamOnHGlobal(
        hglobal: *mut c_void,
        f_delete_on_release: i32,
        ppstm: *mut *mut c_void,
    ) -> i32;
}

/// Calls `IUnknown::Release` (vtable slot 2) on a raw COM pointer.
struct ComStreamGuard(*mut c_void);

impl Drop for ComStreamGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                let vtbl = *(self.0 as *const *const usize);
                let release: unsafe extern "system" fn(*mut c_void) -> u32 =
                    std::mem::transmute(*vtbl.add(2));
                let _ = release(self.0);
            }
        }
    }
}

struct GdiplusTokenGuard {
    api: &'static GdiplusApi,
    token: usize,
}

impl Drop for GdiplusTokenGuard {
    fn drop(&mut self) {
        if self.token != 0 {
            unsafe {
                (self.api.shutdown)(self.token);
            }
        }
    }
}

struct GpBitmapGuard {
    api: &'static GdiplusApi,
    ptr: *mut c_void,
}

impl Drop for GpBitmapGuard {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe {
                let _ = (self.api.dispose_image)(self.ptr);
            }
        }
    }
}

struct GpLockGuard<'a> {
    api: &'static GdiplusApi,
    bitmap: *mut c_void,
    data: &'a mut BitmapData,
    locked: bool,
}

impl Drop for GpLockGuard<'_> {
    fn drop(&mut self) {
        if self.locked {
            unsafe {
                let _ = (self.api.unlock_bits)(self.bitmap, self.data);
            }
        }
    }
}

/// Decoded image formatted as a clipboard-ready 24-bit BGR bottom-up `CF_DIB`
/// (40-byte `BITMAPINFOHEADER` + 4-byte aligned pixel rows).
#[derive(Debug, Clone)]
pub struct DibImage {
    pub dib_bytes: Vec<u8>,
    pub width: u32,
    pub height: u32,
}

pub fn is_supported_image_mime(mime: &str) -> bool {
    let m = mime
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    matches!(
        m.as_str(),
        "image/jpeg" | "image/jpg" | "image/png" | "image/bmp" | "image/x-ms-bmp"
    )
}

/// Decodes raw JPEG / PNG / BMP bytes into a 24-bit BGR bottom-up `CF_DIB`.
pub fn decode_to_cf_dib(bytes: &[u8]) -> Result<DibImage, String> {
    if bytes.is_empty() {
        return Err("图片数据为空".into());
    }
    if bytes.len() > MAX_IMAGE_BYTES {
        return Err(format!("图片数据超过 {} MiB 上限", MAX_IMAGE_BYTES / (1024 * 1024)));
    }

    let api = gdiplus()?;
    let input = GdiplusStartupInput {
        gdiplus_version: 1,
        debug_event_callback: 0,
        suppress_background_thread: 0,
        suppress_external_codecs: 0,
    };
    let mut token: usize = 0;
    let status = unsafe { (api.startup)(&mut token, &input, std::ptr::null_mut()) };
    if status != 0 {
        return Err(format!("GdiplusStartup 失败 (status {status})"));
    }
    let _token_guard = GdiplusTokenGuard { api, token };

    // Copy encoded bytes into a moveable HGLOBAL for CreateStreamOnHGlobal.
    let hglobal = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len()) }
        .map_err(|e| format!("分配图片内存失败: {e}"))?;
    unsafe {
        let ptr = GlobalLock(hglobal);
        if ptr.is_null() {
            let _ = GlobalFree(hglobal);
            return Err("锁定图片内存失败".into());
        }
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), ptr as *mut u8, bytes.len());
        let _ = GlobalUnlock(hglobal);
    }

    let mut stream_ptr: *mut c_void = std::ptr::null_mut();
    // fDeleteOnRelease = 1: CreateStreamOnHGlobal owns `hglobal` on success.
    let hr = unsafe { CreateStreamOnHGlobal(hglobal.0, 1, &mut stream_ptr) };
    if hr != 0 || stream_ptr.is_null() {
        unsafe {
            let _ = GlobalFree(hglobal);
        }
        return Err(format!("创建内存流失败 (hr 0x{hr:08X})"));
    }
    let _stream_guard = ComStreamGuard(stream_ptr);

    let mut bmp_ptr: *mut c_void = std::ptr::null_mut();
    let st = unsafe { (api.create_bitmap_from_stream)(stream_ptr, &mut bmp_ptr) };
    if st != 0 || bmp_ptr.is_null() {
        return Err("无法解码图片（仅支持有效 JPEG/PNG/BMP）".into());
    }
    let _bmp_guard = GpBitmapGuard { api, ptr: bmp_ptr };

    let mut width: u32 = 0;
    let mut height: u32 = 0;
    let sw = unsafe { (api.get_width)(bmp_ptr, &mut width) };
    let sh = unsafe { (api.get_height)(bmp_ptr, &mut height) };
    if sw != 0 || sh != 0 || width == 0 || height == 0 {
        return Err("读取图片尺寸失败".into());
    }
    if width > MAX_IMAGE_DIM
        || height > MAX_IMAGE_DIM
        || (width as u64) * (height as u64) > MAX_IMAGE_PIXELS
    {
        return Err(format!("图片分辨率过大 ({width}x{height})"));
    }

    let rect = GpRect {
        x: 0,
        y: 0,
        width: width as i32,
        height: height as i32,
    };
    let mut bmp_data = BitmapData {
        width: 0,
        height: 0,
        stride: 0,
        pixel_format: 0,
        scan0: std::ptr::null_mut(),
        reserved: 0,
    };
    let lock_st = unsafe {
        (api.lock_bits)(
            bmp_ptr,
            &rect,
            IMAGE_LOCK_MODE_READ,
            PIXEL_FORMAT_24BPP_RGB,
            &mut bmp_data,
        )
    };
    if lock_st != 0 || bmp_data.scan0.is_null() {
        return Err(format!("锁定图片像素失败 (status {lock_st})"));
    }
    let _lock_guard = GpLockGuard {
        api,
        bitmap: bmp_ptr,
        data: &mut bmp_data,
        locked: true,
    };

    let row_bytes = (width as usize) * 3;
    let dst_stride = (row_bytes + 3) & !3;
    let image_size = dst_stride
        .checked_mul(height as usize)
        .ok_or_else(|| "图片像素数据溢出".to_string())?;
    let mut dib = vec![0u8; 40 + image_size];

    // 40-byte BITMAPINFOHEADER (positive height => bottom-up DIB).
    dib[0..4].copy_from_slice(&40u32.to_le_bytes());
    dib[4..8].copy_from_slice(&(width as i32).to_le_bytes());
    dib[8..12].copy_from_slice(&(height as i32).to_le_bytes());
    dib[12..14].copy_from_slice(&1u16.to_le_bytes()); // biPlanes
    dib[14..16].copy_from_slice(&24u16.to_le_bytes()); // biBitCount
    dib[16..20].copy_from_slice(&0u32.to_le_bytes()); // BI_RGB
    dib[20..24].copy_from_slice(&(image_size as u32).to_le_bytes());

    let src_stride = _lock_guard.data.stride as isize;
    let base = _lock_guard.data.scan0 as *const u8;
    for y in 0..(height as usize) {
        // Flip vertically: GDI+ row `y` (top-down) -> DIB row `height - 1 - y` (bottom-up).
        let src_row = unsafe { base.offset(y as isize * src_stride) };
        let dst_off = 40 + (height as usize - 1 - y) * dst_stride;
        unsafe {
            std::ptr::copy_nonoverlapping(src_row, dib.as_mut_ptr().add(dst_off), row_bytes);
        }
    }

    Ok(DibImage {
        dib_bytes: dib,
        width,
        height,
    })
}

/// Builds a tiny valid 24-bit BGR BMP in memory (used by unit & E2E tests).
pub fn make_test_bmp(width: u32, height: u32, b: u8, g: u8, r: u8) -> Vec<u8> {
    let row_bytes = (width as usize) * 3;
    let stride = (row_bytes + 3) & !3;
    let img_size = stride * height as usize;
    let file_size = 54 + img_size;
    let mut out = vec![0u8; file_size];
    out[0..2].copy_from_slice(b"BM");
    out[2..6].copy_from_slice(&(file_size as u32).to_le_bytes());
    out[10..14].copy_from_slice(&54u32.to_le_bytes());
    out[14..18].copy_from_slice(&40u32.to_le_bytes());
    out[18..22].copy_from_slice(&(width as i32).to_le_bytes());
    out[22..26].copy_from_slice(&(height as i32).to_le_bytes());
    out[26..28].copy_from_slice(&1u16.to_le_bytes());
    out[28..30].copy_from_slice(&24u16.to_le_bytes());
    out[34..38].copy_from_slice(&(img_size as u32).to_le_bytes());
    for y in 0..height as usize {
        for x in 0..width as usize {
            let o = 54 + y * stride + x * 3;
            out[o] = b;
            out[o + 1] = g;
            out[o + 2] = r;
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_valid_bmp_produces_aligned_24bit_bottom_up_cf_dib() {
        // 3x2 image tests 4-byte row padding (3 * 3 = 9 -> stride 12).
        let bmp = make_test_bmp(3, 2, 0x10, 0x80, 0xF0);
        let dib = decode_to_cf_dib(&bmp).expect("valid BMP should decode");
        assert_eq!(dib.width, 3);
        assert_eq!(dib.height, 2);
        assert_eq!(dib.dib_bytes.len(), 40 + 12 * 2);
        assert_eq!(u32::from_le_bytes(dib.dib_bytes[0..4].try_into().unwrap()), 40);
        assert_eq!(i32::from_le_bytes(dib.dib_bytes[4..8].try_into().unwrap()), 3);
        assert_eq!(i32::from_le_bytes(dib.dib_bytes[8..12].try_into().unwrap()), 2);
        assert_eq!(u16::from_le_bytes(dib.dib_bytes[14..16].try_into().unwrap()), 24);
        assert_eq!(&dib.dib_bytes[40..43], &[0x10, 0x80, 0xF0]);
    }

    #[test]
    fn decode_rejects_empty_corrupt_and_oversized_images() {
        assert!(decode_to_cf_dib(&[]).is_err());
        assert!(decode_to_cf_dib(b"not an image at all").is_err());
        let oversized = vec![0u8; MAX_IMAGE_BYTES + 1];
        assert!(decode_to_cf_dib(&oversized).is_err());
    }

    #[test]
    fn mime_filter_accepts_jpeg_png_bmp() {
        assert!(is_supported_image_mime("image/jpeg"));
        assert!(is_supported_image_mime("image/png; charset=binary"));
        assert!(is_supported_image_mime("IMAGE/BMP"));
        assert!(!is_supported_image_mime("image/svg+xml"));
        assert!(!is_supported_image_mime("text/plain"));
    }
}
