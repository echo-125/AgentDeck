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
    println!("cargo:rerun-if-changed=build.rs");

    let manifest = PathBuf::from("app.manifest");
    if !manifest.exists() {
        println!("cargo:warning=app.manifest missing; the UI will fall back to comctl32 v5");
        return;
    }

    // The .rc file lives in OUT_DIR so nothing pollutes the source tree.
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    let rc_path = out_dir.join("app.rc");
    let res_path = out_dir.join("app.res");

    // `1` is CREATEPROCESS_MANIFEST_RESOURCE_ID, `24` is RT_MANIFEST.
    //
    // The path must use forward slashes: rc.exe treats a backslash in a quoted
    // .rc string as an escape, so `D:\agent\AgentDeck` becomes
    // `D:gentgentDeck` and the compile fails with RC2135.
    let manifest_path = manifest
        .canonicalize()
        .unwrap_or(manifest.clone())
        .display()
        .to_string()
        .replace('\\', "/");
    let rc = format!("1 24 \"{manifest_path}\"\n");
    if std::fs::write(&rc_path, rc).is_err() {
        println!("cargo:warning=could not write the .rc file");
        return;
    }

    match run_rc(&rc_path, &res_path, &out_dir) {
        Some(code) => {
            if code != 0 {
                println!("cargo:warning=rc.exe exited with {code}; manifest not embedded");
                return;
            }
            // Hand the compiled resource to the MSVC linker.
            println!("cargo:rustc-link-arg-bins={}", res_path.display());
        }
        None => {
            println!(
                "cargo:warning=rc.exe not found; the manifest is not embedded and controls \
                 will render with the legacy 3D style"
            );
        }
    }
}

/// Runs `rc.exe`, returning its exit code, or `None` when the tool is absent.
fn run_rc(rc_path: &PathBuf, res_path: &PathBuf, out_dir: &PathBuf) -> Option<i32> {
    let mut cmd = Command::new("rc.exe");
    cmd.arg("/nologo").arg("/fo").arg(res_path).arg(rc_path);

    match cmd.status() {
        Ok(status) => Some(status.code().unwrap_or(-1)),
        Err(_) => {
            // `rc.exe` is not on PATH for a plain `cargo build`; look for it in
            // the Windows SDK next to the MSVC toolchain.
            for candidate in sdk_rc_candidates() {
                if let Ok(status) = Command::new(&candidate)
                    .current_dir(out_dir)
                    .arg("/nologo")
                    .arg("/fo")
                    .arg(res_path)
                    .arg(rc_path)
                    .status()
                {
                    return Some(status.code().unwrap_or(-1));
                }
            }
            None
        }
    }
}

/// Common Windows SDK locations for `rc.exe`.
fn sdk_rc_candidates() -> Vec<PathBuf> {
    let mut out = Vec::new();
    let roots = [
        r"C:\Program Files (x86)\Windows Kits\10\bin",
        r"C:\Program Files\Windows Kits\10\bin",
    ];
    for root in roots {
        let Ok(entries) = std::fs::read_dir(root) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path().join("x64").join("rc.exe");
            if path.exists() {
                out.push(path);
            }
        }
    }
    // Newest SDK last-wins is fine: any SDK that has rc.exe can compile a
    // manifest resource.
    out.sort();
    out
}
