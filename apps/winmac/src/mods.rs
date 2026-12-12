//! Optional external `.asi` / `.dll` plugin loader (`WINMAC_MODS_DIR`).
//!
//! Off unless `WINMAC_MODS_DIR` names a directory outside the repository.
//! Plugins are loaded via `LoadLibraryW` after the title image is mapped and
//! bound, and before the title's entry point runs.

use std::path::{Path, PathBuf};

use anyhow::{Context, Result};

/// Environment variable naming a folder of `.asi` / `.dll` plugins to load.
#[cfg(windows)]
pub const ENV: &str = "WINMAC_MODS_DIR";

/// Parses `WINMAC_MODS_DIR`: unset or whitespace-only means disabled.
pub fn configured_dir(value: Option<&str>) -> Option<PathBuf> {
    let trimmed = value?.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

/// True when `path` has a `.asi` or `.dll` extension (ASCII case-insensitive).
pub fn is_plugin_file(path: &Path) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("asi") || ext.eq_ignore_ascii_case("dll"))
}

/// Lists loadable `.asi` and `.dll` files directly inside `dir`, sorted
/// deterministically by lowercase filename.
pub fn discover(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut plugins = Vec::new();
    let entries =
        std::fs::read_dir(dir).with_context(|| format!("reading mods directory {}", dir.display()))?;
    for entry in entries {
        let entry = entry.with_context(|| format!("reading entry in {}", dir.display()))?;
        let path = entry.path();
        if path.is_file() && is_plugin_file(&path) {
            plugins.push(path);
        }
    }
    plugins.sort_by(|a, b| {
        let ka = a
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .to_ascii_lowercase();
        let kb = b
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .to_ascii_lowercase();
        ka.cmp(&kb).then_with(|| a.cmp(b))
    });
    Ok(plugins)
}

#[cfg(windows)]
mod win {
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;
    use std::path::{Path, PathBuf};

    use anyhow::Result;

    use super::{ENV, configured_dir, discover};

    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn LoadLibraryW(filename: *const u16) -> *mut c_void;
        fn GetLastError() -> u32;
    }

    /// Outcome of loading every plugin discovered in a directory.
    #[derive(Debug, Default)]
    pub struct LoadReport {
        pub loaded: Vec<PathBuf>,
        pub failed: Vec<(PathBuf, u32)>,
    }

    /// Loads every `.asi` and `.dll` in `dir` in sorted order via `LoadLibraryW`.
    pub fn load_dir(dir: &Path) -> Result<LoadReport> {
        let plugins = discover(dir)?;
        let mut report = LoadReport::default();
        for path in plugins {
            let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
            // SAFETY: `wide` is a NUL-terminated UTF-16 path string valid for the call.
            let module = unsafe { LoadLibraryW(wide.as_ptr()) };
            if module.is_null() {
                // SAFETY: `GetLastError` reads the calling thread's last Win32 error code.
                let err = unsafe { GetLastError() };
                report.failed.push((path, err));
            } else {
                report.loaded.push(path);
            }
        }
        Ok(report)
    }

    /// Loads plugins from `WINMAC_MODS_DIR` when set, logging each result.
    pub fn load_from_env() {
        let raw = std::env::var(ENV).ok();
        let Some(dir) = configured_dir(raw.as_deref()) else {
            return;
        };
        match load_dir(&dir) {
            Ok(report) => {
                if report.loaded.is_empty() && report.failed.is_empty() {
                    println!("mods           no .asi or .dll plugins found in {}", dir.display());
                    return;
                }
                for path in &report.loaded {
                    let name = path.file_name().unwrap_or_default().to_string_lossy();
                    println!("mods           loaded {name}");
                }
                for (path, err) in &report.failed {
                    let name = path.file_name().unwrap_or_default().to_string_lossy();
                    println!("mods           failed to load {name} (win32 error {err})");
                }
            }
            Err(why) => {
                println!("mods           {why:#}");
            }
        }
    }
}

#[cfg(windows)]
pub use win::load_from_env;

#[cfg(test)]
mod tests {
    use super::*;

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
    fn configured_dir_ignores_unset_and_blank() {
        assert_eq!(configured_dir(None), None);
        assert_eq!(configured_dir(Some("")), None);
        assert_eq!(configured_dir(Some("   \t  ")), None);
        assert_eq!(
            configured_dir(Some("  /tmp/mods  ")),
            Some(PathBuf::from("/tmp/mods"))
        );
    }

    #[test]
    fn discover_filters_and_sorts_case_insensitively() {
        let dir = unique_temp_dir("discover");
        std::fs::write(dir.join("z_second.asi"), b"").unwrap();
        std::fs::write(dir.join("A_first.DLL"), b"").unwrap();
        std::fs::write(dir.join("m_middle.Asi"), b"").unwrap();
        std::fs::write(dir.join("notes.txt"), b"").unwrap();
        std::fs::write(dir.join("no_ext"), b"").unwrap();
        std::fs::create_dir(dir.join("nested")).unwrap();
        std::fs::write(dir.join("nested").join("ignored.asi"), b"").unwrap();

        let found = discover(&dir).unwrap();
        let names: Vec<String> = found
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        assert_eq!(names, vec!["A_first.DLL", "m_middle.Asi", "z_second.asi"]);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn discover_reports_missing_directory() {
        let missing = std::env::temp_dir().join("winmac-mods-definitely-missing-dir");
        let _ = std::fs::remove_dir_all(&missing);
        assert!(discover(&missing).is_err());
    }

    #[cfg(windows)]
    #[test]
    fn load_dir_loads_valid_plugin_and_reports_corrupt_one() {
        let dir = unique_temp_dir("wine-load");
        let sys_dll = Path::new(r"C:\windows\system32\version.dll");
        assert!(sys_dll.is_file(), "expected system DLL at {}", sys_dll.display());
        std::fs::copy(sys_dll, dir.join("01_valid.asi")).unwrap();
        std::fs::write(dir.join("02_broken.asi"), b"not a valid PE image").unwrap();

        let report = win::load_dir(&dir).unwrap();
        let loaded: Vec<String> = report
            .loaded
            .iter()
            .map(|p| p.file_name().unwrap().to_string_lossy().into_owned())
            .collect();
        let failed: Vec<(String, u32)> = report
            .failed
            .iter()
            .map(|(p, err)| (p.file_name().unwrap().to_string_lossy().into_owned(), *err))
            .collect();

        assert_eq!(loaded, vec!["01_valid.asi"]);
        assert_eq!(failed.len(), 1);
        assert_eq!(failed[0].0, "02_broken.asi");
        assert_ne!(failed[0].1, 0);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
