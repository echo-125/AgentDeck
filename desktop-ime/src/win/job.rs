//! Keeps `whisper-server` from outliving this process.
//!
//! `Child::kill` only fires on a clean shutdown. If the app is force-killed, the
//! console closes, or it panics, the ASR server keeps running and holding its
//! VRAM — and a restart spawns a second one on the same port. A job object with
//! `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` makes Windows terminate every assigned
//! child when the last handle to the job closes, which happens when this process
//! dies for any reason.
//!
//! The handle is intentionally never closed: it must stay open for the process
//! lifetime, so the kill-on-close fires exactly once, at process exit.

use std::sync::OnceLock;

use windows::Win32::Foundation::{CloseHandle, HANDLE};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, SetInformationJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Threading::{
    OpenProcess, PROCESS_SET_QUOTA, PROCESS_TERMINATE,
};

static JOB: OnceLock<Option<usize>> = OnceLock::new();

/// Creates (once) the kill-on-close job for this process.
fn job_handle() -> Option<HANDLE> {
    JOB.get_or_init(|| unsafe {
        let job = CreateJobObjectW(None, windows::core::PCWSTR::null()).ok()?;
        let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let ok = SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &info as *const _ as *const core::ffi::c_void,
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        );
        if ok.is_err() {
            let _ = CloseHandle(job);
            return None;
        }
        Some(job.0 as usize)
    })
    .map(|raw| HANDLE(raw as *mut core::ffi::c_void))
}

/// Assigns a freshly spawned child to the job so it cannot outlive us.
///
/// Failure is not fatal: the child still works, it just would not be reaped on a
/// hard kill. That is reported so the caller can log it once.
pub fn adopt(pid: u32) -> bool {
    let Some(job) = job_handle() else {
        return false;
    };
    unsafe {
        let Ok(process) = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, false, pid) else {
            return false;
        };
        let ok = AssignProcessToJobObject(job, process).is_ok();
        let _ = CloseHandle(process);
        ok
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_job_is_created_once_and_is_usable() {
        let first = job_handle();
        let second = job_handle();
        assert_eq!(first.is_some(), second.is_some());
        // Same handle both times: the OnceLock must not build a second job.
        assert_eq!(
            first.map(|h| h.0 as usize),
            second.map(|h| h.0 as usize)
        );
    }

    #[test]
    fn adopting_a_bogus_pid_fails_quietly() {
        // 0 is the system idle process and cannot be opened.
        assert!(!adopt(0));
    }
}
