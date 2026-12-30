//! Opt-in native mod loader for `.dll` and `.asi` plugins via `LoadLibraryW`.
//!
//! Covered by `NOTICE` for earlier GPL-3.0-or-later sources.
//! Opt-in on macOS: set `WINMAC_MODS=1` (loads from `mods/` beside the
//! executable) or `WINMAC_MODS_DIR=<path>`.
//!
//! Note: script and gameplay mods work under Wine, while mods that hook
//! Windows D3D12 APIs directly will not work on the native Metal backend. A mod
//! can draw through the overlay named in `WINMAC_MOD_OVERLAY` there instead
//! (`winmac_gpu::overlay::mods`).

use std::collections::HashSet;
use std::path::{Path, PathBuf};

/// Plugin hosts that load the `.asi` files beside them themselves.
const ASI_HOSTS: &[&str] = &["vicehook.dll"];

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
fn load_library(path: &Path) -> Result<(), u32> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryW(name: *const u16) -> *mut std::ffi::c_void;
        fn GetLastError() -> u32;
    }
    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    // SAFETY: a NUL-terminated UTF-16 path; the module stays loaded for the process.
    let handle = unsafe { LoadLibraryW(wide.as_ptr()) };
    if handle.is_null() {
        // SAFETY: plain query of this thread's last error.
        Err(unsafe { GetLastError() })
    } else {
        Ok(())
    }
}

#[cfg(not(windows))]
fn load_library(_path: &Path) -> Result<(), u32> {
    Err(0)
}

fn has_ext(path: &Path, ext: &str) -> bool {
    path.extension().is_some_and(|e| e.eq_ignore_ascii_case(ext))
}

fn load_folders(
    folders: Vec<Vec<PathBuf>>,
    mut load: impl FnMut(&Path) -> Result<(), u32>,
    mut event: impl FnMut(ModEvent),
) {
    let lower = |p: &Path| p.file_name().map(|n| n.to_string_lossy().to_ascii_lowercase());
    let mut seen: HashSet<String> = HashSet::new();
    let mut load_one = |path: PathBuf, event: &mut dyn FnMut(ModEvent)| -> bool {
        match load(&path) {
            Ok(()) => {
                event(ModEvent::Loaded(path));
                true
            }
            Err(code) => {
                event(ModEvent::Failed(path, code));
                false
            }
        }
    };
    for mut files in folders {
        files.sort_by(|a, b| lower(a).cmp(&lower(b)).then_with(|| a.cmp(b)));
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
                host_loaded = load_one(path, &mut event);
            } else {
                load_one(path, &mut event);
            }
        }
        for asi in waiting {
            match &host {
                Some(host) if host_loaded => event(ModEvent::LeftToHost { asi, host: host.clone() }),
                _ => {
                    load_one(asi, &mut event);
                }
            }
        }
    }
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

fn discover_dir(dir: &Path) -> Option<Vec<PathBuf>> {
    let entries = std::fs::read_dir(dir).ok()?;
    let mut files = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_file() && (has_ext(&path, "dll") || has_ext(&path, "asi")) {
            files.push(path);
        }
    }
    Some(files)
}

/// Loads `.dll` and `.asi` plugins when `WINMAC_MODS=1` or `WINMAC_MODS_DIR` is set.
pub fn load_mods() {
    let dirs = mod_dirs();
    if dirs.is_empty() {
        return;
    }
    // Where a mod finds the overlay it can draw into (`winmac_gpu::overlay::mods`).
    // SAFETY: at the start, before the title runs and before any mod reads it.
    unsafe { std::env::set_var("WINMAC_MOD_OVERLAY", winmac_gpu::overlay::mods::table()) };
    let folders: Vec<Vec<PathBuf>> = dirs.iter().filter_map(|dir| discover_dir(dir)).collect();
    load_folders(folders, load_library, |ev| match ev {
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
    });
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
        load_folders(vec![f1, f2], |_| Ok(()), |e| events.push(e));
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
            |p| if p.ends_with("vicehook.dll") { Err(126) } else { Ok(()) },
            |e| events.push(e),
        );
        assert_eq!(
            events,
            vec![
                ModEvent::Failed(PathBuf::from("/a/vicehook.dll"), 126),
                ModEvent::Loaded(PathBuf::from("/a/alpha.asi")),
            ]
        );
    }

    fn unique_temp_dir(label: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "winmac-mods-test-{label}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    #[test]
    fn discovers_mixed_case_plugins_and_sorts_case_insensitively() {
        let dir = unique_temp_dir("discover");
        std::fs::write(dir.join("z_second.asi"), b"").unwrap();
        std::fs::write(dir.join("A_first.DLL"), b"").unwrap();
        std::fs::write(dir.join("m_middle.Asi"), b"").unwrap();
        std::fs::write(dir.join("notes.txt"), b"").unwrap();
        std::fs::write(dir.join("no_ext"), b"").unwrap();
        std::fs::create_dir(dir.join("nested")).unwrap();
        std::fs::write(dir.join("nested").join("ignored.asi"), b"").unwrap();

        let files = discover_dir(&dir).expect("existing directory");
        let mut loaded = Vec::new();
        load_folders(vec![files], |_| Ok(()), |ev| {
            if let ModEvent::Loaded(path) = ev {
                loaded.push(path.file_name().unwrap().to_string_lossy().into_owned());
            }
        });
        assert_eq!(loaded, vec!["A_first.DLL", "m_middle.Asi", "z_second.asi"]);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn defers_mixed_case_asi_to_mixed_case_host() {
        let dir = unique_temp_dir("mixed-host");
        std::fs::write(dir.join("Alpha.ASI"), b"").unwrap();
        std::fs::write(dir.join("ViceHook.DLL"), b"").unwrap();

        let files = discover_dir(&dir).expect("existing directory");
        let mut events = Vec::new();
        load_folders(vec![files], |_| Ok(()), |ev| events.push(ev));
        assert_eq!(
            events,
            vec![
                ModEvent::Loaded(dir.join("ViceHook.DLL")),
                ModEvent::LeftToHost {
                    asi: dir.join("Alpha.ASI"),
                    host: dir.join("ViceHook.DLL"),
                },
            ]
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn discover_dir_returns_none_for_missing_directory() {
        let missing = std::env::temp_dir().join("winmac-mods-definitely-missing-dir");
        assert_eq!(discover_dir(&missing), None);
    }
}
