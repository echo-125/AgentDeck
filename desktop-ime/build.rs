//! Embeds the application manifest into the executable.
//!
//! Two things need it: `Microsoft.Windows.Common-Controls` v6 (otherwise every
//! control renders with the Windows 95 3D bevel) and the per-monitor-v2 DPI
//! declaration. Both are activation-context entries, which only the PE manifest
//! resource can carry — there is no runtime API for them.
//!
//! The manifest is compiled into an `RT_MANIFEST` resource with `rc.exe`, which
//! ships with the MSVC build tools that this toolchain already requires.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=app.manifest");
    println!("cargo:rerun-if-changed=app.ico");
    println!("cargo:rerun-if-changed=build.rs");

    // `rc.exe` only exists on Windows; there is nothing to embed elsewhere.
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }

    let manifest = PathBuf::from("app.manifest");
    if !manifest.exists() {
        panic!(
            "app.manifest is missing; cannot embed the Common-Controls v6 / DPI manifest. \
             Restore app.manifest next to build.rs."
        );
    }

    // The .rc file lives in OUT_DIR so nothing pollutes the source tree.
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    let rc_path = out_dir.join("app.rc");
    let res_path = out_dir.join("app.res");

    // `1` is CREATEPROCESS_MANIFEST_RESOURCE_ID, `24` is RT_MANIFEST.
    //
    // `rc.exe` treats a backslash in a quoted .rc string as an escape, so the
    // path must use forward slashes. `canonicalize()` on Windows returns an
    // extended-length `\\?\` path whose prefix must be stripped first; left in,
    // rc.exe cannot open it and the manifest silently goes missing.
    let canonical = manifest
        .canonicalize()
        .unwrap_or_else(|e| panic!("cannot resolve app.manifest: {e}"));
    let manifest_path = rc_path_string(&canonical);
    let mut rc = format!("1 24 \"{manifest_path}\"\n");
    let icon = PathBuf::from("app.ico");
    if icon.exists() {
        let icon_canonical = icon
            .canonicalize()
            .unwrap_or_else(|e| panic!("cannot resolve app.ico: {e}"));
        let icon_path = rc_path_string(&icon_canonical);
        // Resource id 1 is used for Explorer, taskbar, title bar and tray.
        rc.push_str(&format!("1 ICON \"{icon_path}\"\n"));
    }
    std::fs::write(&rc_path, rc)
        .unwrap_or_else(|e| panic!("could not write {}: {e}", rc_path.display()));

    // A failed manifest embed used to be only a warning, producing an exe with
    // legacy comctl32 v5 and missing DPI awareness. Fail the build instead.
    run_rc(&rc_path, &res_path, &out_dir)
        .unwrap_or_else(|e| panic!("failed to embed app.manifest as RT_MANIFEST: {e}"));
    // Hand the compiled resource to the linker.
    println!("cargo:rustc-link-arg-bins={}", res_path.display());
}

/// Converts an absolute Windows path into the forward-slash form `rc.exe`
/// accepts inside a quoted `.rc` string, dropping any `\\?\` / `\\?\UNC\`
/// extended-length prefix.
fn rc_path_string(path: &std::path::Path) -> String {
    let text = path.display().to_string();
    let plain = if let Some(rest) = text.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{rest}")
    } else if let Some(rest) = text.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        text
    };
    plain.replace('\\', "/")
}

/// Runs `rc.exe`, trying the newest Windows SDK first and then `PATH`.
fn run_rc(rc_path: &PathBuf, res_path: &PathBuf, out_dir: &PathBuf) -> Result<(), String> {
    let mut last_error = None;
    for candidate in sdk_rc_candidates() {
        match run_rc_exe(&candidate, rc_path, res_path, out_dir) {
            Ok(()) => return Ok(()),
            Err(AttemptError::Spawn(e)) => {
                last_error = Some(format!("{}: {e}", candidate.display()))
            }
            Err(AttemptError::Failed(e)) => return Err(e),
        }
    }
    match run_rc_exe(std::path::Path::new("rc.exe"), rc_path, res_path, out_dir) {
        Ok(()) => Ok(()),
        Err(AttemptError::Spawn(e)) => Err(match last_error {
            Some(prev) => format!("no usable rc.exe found (newest SDK: {prev}; PATH: {e})"),
            None => format!("no usable rc.exe found on PATH or in the Windows SDK: {e}"),
        }),
        Err(AttemptError::Failed(e)) => Err(e),
    }
}

enum AttemptError {
    /// Could not start the candidate; keep looking.
    Spawn(String),
    /// Started but did not produce the resource; fail with this detail.
    Failed(String),
}

fn run_rc_exe(
    exe: &std::path::Path,
    rc_path: &PathBuf,
    res_path: &PathBuf,
    out_dir: &PathBuf,
) -> Result<(), AttemptError> {
    let status = Command::new(exe)
        .current_dir(out_dir)
        .arg("/nologo")
        .arg("/fo")
        .arg(res_path)
        .arg(rc_path)
        .status()
        .map_err(|e| AttemptError::Spawn(e.to_string()))?;
    if status.success() && res_path.is_file() {
        Ok(())
    } else {
        Err(AttemptError::Failed(format!(
            "{} exited with {:?}",
            exe.display(),
            status.code()
        )))
    }
}

/// Windows SDK `rc.exe` candidates, newest SDK version first.
fn sdk_rc_candidates() -> Vec<PathBuf> {
    let mut found: Vec<((u64, u64, u64, u64), PathBuf)> = Vec::new();
    let roots = [
        r"C:\Program Files (x86)\Windows Kits\10\bin",
        r"C:\Program Files\Windows Kits\10\bin",
    ];
    for root in roots {
        let Ok(entries) = std::fs::read_dir(root) else {
            continue;
        };
        for entry in entries.flatten() {
            let Some(version) = sdk_version_key(&entry.file_name().to_string_lossy()) else {
                continue;
            };
            let path = entry.path().join("x64").join("rc.exe");
            if path.exists() {
                found.push((version, path));
            }
        }
    }
    // Newest first: an installed machine can carry several SDKs (for example
    // 10.0.14393.0 next to 10.0.26100.0) and lexicographic ascending order
    // used to pick the oldest one.
    found.sort_by_key(|(version, _)| std::cmp::Reverse(*version));
    found.into_iter().map(|(_, path)| path).collect()
}

/// Parses an SDK directory name such as `10.0.22621.0` into numeric parts so
/// versions compare numerically rather than as strings.
fn sdk_version_key(name: &str) -> Option<(u64, u64, u64, u64)> {
    let parts: Vec<u64> = name
        .split('.')
        .map(str::parse::<u64>)
        .collect::<Result<_, _>>()
        .ok()?;
    match parts.as_slice() {
        [a, b, c, d] => Some((*a, *b, *c, *d)),
        _ => None,
    }
}
