//! Opt-in native mod loader for `.dll` and `.asi` plugins via `LoadLibraryW`.
//!
//! Covered by `NOTICE` for earlier GPL-3.0-or-later sources.
//! Opt-in on macOS: set `WINMAC_MODS=1` (loads from `mods/` beside the
//! executable) or `WINMAC_MODS_DIR=<path>`.
//!
//! Note: script and gameplay mods work under Wine, while mods that hook
//! Windows D3D12 APIs directly will not work on the native Metal backend.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

/// Plugin hosts that load the `.asi` files beside them themselves.
const ASI_HOSTS: &[&str] = &["vicehook.dll"];

#[derive(Debug)]
enum ModLoadError {
    Library(u32),
    Initialization(&'static str, u32),
    Ui(&'static str),
}

/// What happened to one mod file in [`load_folders`].
#[derive(Debug, PartialEq, Eq)]
enum ModEvent {
    /// Loaded.
    Loaded(PathBuf),
    /// `LoadLibraryW` failed with this Windows error.
    Failed(PathBuf, u32),
    /// An `.asi` beside a plugin host that loaded: the host loads it.
    LeftToHost { asi: PathBuf, host: PathBuf },
}

#[cfg(windows)]
fn load_library(path: &Path, title_base: usize) -> Result<(), ModLoadError> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryW(name: *const u16) -> *mut std::ffi::c_void;
        fn GetProcAddress(module: *mut std::ffi::c_void, name: *const u8) -> *mut std::ffi::c_void;
        fn GetLastError() -> u32;
        fn SetLastError(error: u32);
    }
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    // SAFETY: a NUL-terminated UTF-16 path; the module stays loaded for the process.
    let handle = unsafe { LoadLibraryW(wide.as_ptr()) };
    if handle.is_null() {
        // SAFETY: plain query of this thread's last error.
        return Err(ModLoadError::Library(unsafe { GetLastError() }));
    }
    // The title is already mapped. Run opt-in initialization outside DllMain,
    // before any title thread starts; older plugins need no new export.
    // SAFETY: a live module handle and a NUL-terminated export name.
    let v2 = unsafe { GetProcAddress(handle, c"WinMacModInitializeV2".as_ptr().cast()) };
    let (init, export) = if v2.is_null() {
        // SAFETY: the same live module and a NUL-terminated fallback export name.
        (unsafe { GetProcAddress(handle, c"WinMacModInitialize".as_ptr().cast()) }, "WinMacModInitialize")
    } else {
        (v2, "WinMacModInitializeV2")
    };
    if !init.is_null() {
        // SAFETY: the selected named export determines its ABI; the title remains mapped.
        let ok = unsafe {
            SetLastError(0);
            if v2.is_null() {
                let initialize: unsafe extern "system" fn(*mut std::ffi::c_void) -> i32 =
                    std::mem::transmute(init);
                initialize(title_base as *mut std::ffi::c_void)
            } else {
                let initialize: unsafe extern "system" fn(*mut std::ffi::c_void, u32) -> i32 =
                    std::mem::transmute(init);
                initialize(title_base as *mut std::ffi::c_void,
                    winmac_loader::title_tls_index().unwrap_or(u32::MAX))
            }
        };
        if ok == 0 {
            // SAFETY: query immediately after the failed initializer.
            let code = unsafe { GetLastError() };
            return Err(ModLoadError::Initialization(export, if code == 0 { 1114 } else { code }));
        }
    }
    // SAFETY: optional versioned export from a module kept loaded until exit.
    let ui = unsafe { GetProcAddress(handle, c"WinMacModUiV1".as_ptr().cast()) };
    if !ui.is_null() {
        // SAFETY: this named export has the versioned draw/input callback ABI.
        let callback: winmac_hle::mod_ui::Callback = unsafe { std::mem::transmute(ui) };
        // SAFETY: the optional export is resolved from the same live module.
        let capture = unsafe { GetProcAddress(handle, c"WinMacModCaptureV1".as_ptr().cast()) };
        let capture = if capture.is_null() { None } else {
            // SAFETY: the versioned export specifies its ABI and remains loaded.
            Some(unsafe { std::mem::transmute::<*mut std::ffi::c_void, winmac_hle::mod_ui::CaptureCallback>(capture) })
        };
        // SAFETY: the trusted module stays loaded until process exit and exports the versioned ABI.
        unsafe { winmac_hle::mod_ui::register(callback, capture) }.map_err(ModLoadError::Ui)?;
    }
    Ok(())
}

#[cfg(not(windows))]
fn load_library(_path: &Path, _title_base: usize) -> Result<(), ModLoadError> {
    Err(ModLoadError::Library(0))
}

fn has_ext(path: &Path, ext: &str) -> bool {
    path.extension().is_some_and(|e| e.eq_ignore_ascii_case(ext))
}

fn load_folders(
    folders: Vec<Vec<PathBuf>>,
    mut load: impl FnMut(&Path) -> Result<(), ModLoadError>,
    mut event: impl FnMut(ModEvent),
) -> anyhow::Result<()> {
    let lower = |p: &Path| p.file_name().map(|n| n.to_string_lossy().to_ascii_lowercase());
    let mut seen: HashSet<String> = HashSet::new();
    let mut load_one = |path: PathBuf, event: &mut dyn FnMut(ModEvent)| -> anyhow::Result<bool> {
        match load(&path) {
            Ok(()) => {
                event(ModEvent::Loaded(path));
                Ok(true)
            }
            Err(ModLoadError::Library(code)) => {
                event(ModEvent::Failed(path, code));
                Ok(false)
            }
            Err(ModLoadError::Initialization(export, code)) => anyhow::bail!(
                "mod {}: {export} failed (Windows error {code}); title startup stopped",
                path.display()
            ),
            Err(ModLoadError::Ui(reason)) => anyhow::bail!(
                "mod {}: native UI registration failed: {reason}; title startup stopped",
                path.display()
            ),
        }
    };
    for mut files in folders {
        files.sort();
        let host = files
            .iter()
            .find(|p| lower(p).is_some_and(|n| ASI_HOSTS.contains(&n.as_str()) && !seen.contains(&n)))
            .cloned();
        let mut waiting: Vec<PathBuf> = Vec::new();
        let mut host_loaded = false;
        for path in files {
            let Some(name) = lower(&path) else { continue };
            if !seen.insert(name) {
                continue;
            }
            if host.is_some() && has_ext(&path, "asi") {
                waiting.push(path);
            } else if host.as_ref() == Some(&path) {
                host_loaded = load_one(path, &mut event)?;
            } else {
                load_one(path, &mut event)?;
            }
        }
        for asi in waiting {
            match &host {
                Some(host) if host_loaded => event(ModEvent::LeftToHost { asi, host: host.clone() }),
                _ => {
                    load_one(asi, &mut event)?;
                }
            }
        }
    }
    Ok(())
}

fn mod_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(dir) = std::env::var_os("WINMAC_MODS_DIR").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(dir));
    }
    if std::env::var("WINMAC_MODS").is_ok_and(|v| matches!(v.trim(), "1" | "on" | "true"))
        && let Some(dir) = std::env::current_exe().ok().and_then(|exe| exe.parent().map(|d| d.join("mods")))
        && !dirs.contains(&dir)
    {
        dirs.push(dir);
    }
    dirs
}

/// Loads `.dll` and `.asi` plugins when `WINMAC_MODS=1` or `WINMAC_MODS_DIR` is set.
pub fn load_mods(title_base: usize) -> anyhow::Result<()> {
    let dirs = mod_dirs();
    if dirs.is_empty() {
        return Ok(());
    }
    let folders: Vec<Vec<PathBuf>> = dirs
        .iter()
        .filter_map(|dir| {
            let entries = std::fs::read_dir(dir).ok()?;
            let mut files = Vec::new();
            for entry in entries.flatten() {
                let path = entry.path();
                if path.is_file() && (has_ext(&path, "dll") || has_ext(&path, "asi")) {
                    files.push(path);
                }
            }
            Some(files)
        })
        .collect();
    load_folders(folders, |path| load_library(path, title_base), |ev| match ev {
        ModEvent::Loaded(path) => {
            println!("mod            loaded {}", path.display());
            tracing::info!(path = %path.display(), "mods: loaded");
        }
        ModEvent::Failed(path, code) => {
            tracing::warn!(path = %path.display(), code, "mods: LoadLibraryW failed");
        }
        ModEvent::LeftToHost { asi, host } => {
            tracing::info!(
                asi = %asi.display(),
                host = %host.display(),
                "mods: deferred .asi to plugin host"
            );
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defers_asi_to_loaded_host_and_deduplicates_across_folders() {
        let f1 = vec![
            PathBuf::from("/a/alpha.asi"),
            PathBuf::from("/a/vicehook.dll"),
            PathBuf::from("/a/helper.dll"),
        ];
        let f2 = vec![PathBuf::from("/b/helper.dll"), PathBuf::from("/b/extra.asi")];
        let mut events = Vec::new();
        load_folders(vec![f1, f2], |_| Ok(()), |e| events.push(e)).unwrap();
        assert_eq!(
            events,
            vec![
                ModEvent::Loaded(PathBuf::from("/a/helper.dll")),
                ModEvent::Loaded(PathBuf::from("/a/vicehook.dll")),
                ModEvent::LeftToHost {
                    asi: PathBuf::from("/a/alpha.asi"),
                    host: PathBuf::from("/a/vicehook.dll"),
                },
                ModEvent::Loaded(PathBuf::from("/b/extra.asi")),
            ]
        );
    }

    #[test]
    fn loads_asi_directly_when_host_fails() {
        let f1 = vec![PathBuf::from("/a/alpha.asi"), PathBuf::from("/a/vicehook.dll")];
        let mut events = Vec::new();
        load_folders(
            vec![f1],
            |p| if p.ends_with("vicehook.dll") { Err(ModLoadError::Library(126)) } else { Ok(()) },
            |e| events.push(e),
        ).unwrap();
        assert_eq!(
            events,
            vec![
                ModEvent::Failed(PathBuf::from("/a/vicehook.dll"), 126),
                ModEvent::Loaded(PathBuf::from("/a/alpha.asi")),
            ]
        );
    }

    #[test]
    fn failed_ui_registration_stops_startup_without_a_loaded_event() {
        let files = vec![PathBuf::from("/a/trainer.asi"), PathBuf::from("/a/other.dll")];
        let mut events = Vec::new();
        let error = load_folders(
            vec![files],
            |_| Err(ModLoadError::Ui("only one native mod UI is supported")),
            |event| events.push(event),
        ).unwrap_err();
        assert!(events.is_empty());
        assert!(error.to_string().contains("native UI registration failed"));
        assert!(error.to_string().contains("only one native mod UI is supported"));
    }

    #[test]
    fn failed_initialization_stops_loading_without_reporting_success() {
        let files = vec![PathBuf::from("/a/alpha.asi"), PathBuf::from("/a/later.dll")];
        let mut loaded = Vec::new();
        let mut events = Vec::new();
        let error = load_folders(
            vec![files],
            |path| {
                loaded.push(path.to_owned());
                Err(ModLoadError::Initialization("WinMacModInitialize", 1114))
            },
            |event| events.push(event),
        ).unwrap_err();
        assert_eq!(loaded, [PathBuf::from("/a/alpha.asi")]);
        assert!(events.is_empty());
        assert!(error.to_string().contains("alpha.asi"));
        assert!(error.to_string().contains("1114"));
    }
}
