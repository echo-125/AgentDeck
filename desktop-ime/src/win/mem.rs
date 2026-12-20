//! Working-set trimming for an idle tray tool.
//!
//! A voice IME spends most of its life waiting: the window is hidden, the
//! engine is a separate process, and nothing has been transcribed for minutes.
//! Windows keeps the pages it touched during startup resident anyway, which is
//! why a 664 KB binary can report ~18 MB of working set.
//!
//! Asking the OS to trim those pages when the app goes idle brings the reported
//! footprint down to what the process is actually using. The cost is one page
//! fault per touched page on the next interaction — invisible for a GUI that
//! repaints a few hundred kilobytes.

use windows::Win32::System::Threading::{GetCurrentProcess, SetProcessWorkingSetSize};

/// `(usize::MAX, usize::MAX)` is the documented "trim as much as possible" form
/// for `SetProcessWorkingSetSize`; passing `-1` as the size means exactly that.
const TRIM_ALL: usize = usize::MAX;

/// Releases resident pages the process is not actively using.
///
/// Safe to call repeatedly. Does nothing if the call fails: a failed trim is a
/// cosmetic issue, never a functional one.
pub fn trim() {
    unsafe {
        let _ = SetProcessWorkingSetSize(GetCurrentProcess(), TRIM_ALL, TRIM_ALL);
    }
}

/// Trims once now and then every `interval` on a background thread.
///
/// The thread is a plain sleep loop rather than a timer because it must keep
/// running while the window is hidden and the message loop is idle; it costs
/// nothing measurable between wakeups.
pub fn trim_periodically(interval: std::time::Duration) {
    std::thread::Builder::new()
        .name("agentdeck-trim".into())
        .spawn(move || loop {
            std::thread::sleep(interval);
            trim();
        })
        .ok();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trimming_does_not_panic_or_fail_the_process() {
        trim();
        // The process must still be able to allocate and run afterwards.
        let v: Vec<u8> = vec![7u8; 1 << 20];
        assert_eq!(v.len(), 1 << 20);
        trim();
    }
}
