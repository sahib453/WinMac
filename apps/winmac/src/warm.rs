//! Shared offline shader pass. The Windows process owns the cache selection
//! and completion marker. macOS can fill the same content-addressed entries.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};

use anyhow::Result;

use crate::shader::{MAX_FILE, sources};

pub(crate) fn scan(
    paths: &[PathBuf],
    threads: usize,
    dir: &Path,
    stamp: Option<PathBuf>,
) -> Result<bool> {
    let started = std::time::Instant::now();
    let seen = Mutex::new(HashSet::new());
    // Usable cache hits, new translations, and refusals (including cached errors).
    let counts = [const { AtomicUsize::new(0) }; 3];
    for root in paths {
        for entry in walkdir::WalkDir::new(root)
            .into_iter()
            .filter_map(Result::ok)
        {
            if !entry.file_type().is_file() || entry.metadata().map_or(0, |m| m.len()) > MAX_FILE {
                continue;
            }
            let Ok(data) = std::fs::read(entry.path()) else {
                continue;
            };
            let jobs = sources(&data);
            let next = AtomicUsize::new(0);
            std::thread::scope(|s| {
                let workers: Vec<_> = (0..threads.min(jobs.len()))
                    .map(|_| {
                        s.spawn(|| {
                            while let Some(job) = jobs.get(next.fetch_add(1, Ordering::Relaxed)) {
                                let Some(bytes) = job.bytes() else { continue };
                                // As the title passes it: the container's own size
                                // (a raw source runs on to the end of the file).
                                let size = bytes.get(0x18..0x1c).map_or(0, |b| {
                                    u32::from_le_bytes(b.try_into().expect("4")) as usize
                                });
                                let container = &bytes[..size.min(bytes.len())];
                                let hash = blake3::hash(container);
                                if !lock(&seen).insert(hash) {
                                    continue;
                                }
                                let one = std::time::Instant::now();
                                let (done, cached) =
                                    winmac_gpu::shader_cache::host_shader(container);
                                let k = match (done.is_ok(), cached) {
                                    (false, _) => 2,
                                    (true, true) => 0,
                                    (true, false) => 1,
                                };
                                counts[k].fetch_add(1, Ordering::Relaxed);
                                tracing::debug!(
                                    hash = %&hash.to_hex()[..16],
                                    ms = one.elapsed().as_millis() as u64,
                                    cached,
                                    ok = done.is_ok(),
                                    "warm-up"
                                );
                            }
                        })
                    })
                    .collect();
                let [c, t, r] = &counts;
                report(
                    entry.path(),
                    jobs.len(),
                    "containers",
                    &next,
                    started,
                    &workers,
                    || {
                        let n = |a: &AtomicUsize| a.load(Ordering::Relaxed);
                        format!(
                            "; all files so far: {} cached, {} translated, {} refused",
                            n(c),
                            n(t),
                            n(r)
                        )
                    },
                );
            });
        }
    }
    let [cached, translated, refused] = counts.map(AtomicUsize::into_inner);
    let bytes: u64 = walkdir::WalkDir::new(dir)
        .into_iter()
        .filter_map(Result::ok)
        .filter_map(|e| e.metadata().ok())
        .filter(|m| m.is_file())
        .map(|m| m.len())
        .sum();
    println!("cache        {} ({} MB)", dir.display(), bytes >> 20);
    println!(
        "containers   {} in {:.1} s: {cached} already cached, {translated} translated, {refused} refused",
        cached + translated + refused,
        started.elapsed().as_secs_f64()
    );
    anyhow::ensure!(
        !winmac_gpu::shader_cache::incomplete(),
        "shader cache writes failed"
    );
    let usable = cached + translated > 0 && bytes > 0;
    if let Some(path) = stamp.filter(|_| usable) {
        std::fs::write(path, b"ok")?;
    }
    Ok(usable)
}

/// Shows on stderr how far `workers` are through `file`'s `jobs` (`next`
/// hands them out) until they finish: on a terminal one line rewritten
/// every second, else a line every 10 s; then the file's last line.
pub(crate) fn report<T>(
    file: &Path,
    jobs: usize,
    what: &str,
    next: &AtomicUsize,
    started: std::time::Instant,
    workers: &[std::thread::ScopedJoinHandle<'_, T>],
    extra: impl Fn() -> String,
) {
    use std::io::IsTerminal;
    if workers.is_empty() {
        return;
    }
    let terminal = std::io::stderr().is_terminal();
    let live = terminal || std::env::var_os("WINMAC_PREWARM").is_some();
    let every = std::time::Duration::from_secs(if live { 1 } else { 10 });
    let line = || {
        // `next` counts jobs handed out; a worker still running holds one.
        let busy = workers.iter().filter(|w| !w.is_finished()).count();
        let taken = next.load(Ordering::Relaxed).min(jobs);
        let done = taken.saturating_sub(busy);
        format!(
            "{}: {done} of {jobs} {what} ({}%), {:.0} s{}",
            file.display(),
            done * 100 / jobs.max(1),
            started.elapsed().as_secs_f64(),
            extra()
        )
    };
    let mut shown = std::time::Instant::now();
    while !workers.iter().all(|w| w.is_finished()) {
        std::thread::sleep(std::time::Duration::from_millis(100));
        if shown.elapsed() >= every {
            shown = std::time::Instant::now();
            if terminal {
                eprint!("\r{}", line());
            } else {
                eprintln!("{}", line());
            }
        }
    }
    eprintln!("{}{}", if terminal { "\r" } else { "" }, line());
}

pub(crate) fn thread_count(jobs: Option<usize>) -> usize {
    jobs.unwrap_or_else(|| std::thread::available_parallelism().map_or(4, |n| n.get()))
}

pub(crate) fn lock<T>(m: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Translate a Wine drive path using Wine's actual mapping. Never invent
/// a prefix, translate a relative path, or accept a UNC or device path.
#[cfg(target_os = "macos")]
fn wine_path(prefix: &Path, path: &str) -> Result<PathBuf> {
    use anyhow::ensure;
    let (drive, tail) = path
        .split_once(':')
        .ok_or_else(|| anyhow::anyhow!("expected a Wine path"))?;
    ensure!(
        drive.len() == 1 && drive.as_bytes()[0].is_ascii_alphabetic(),
        "invalid drive"
    );
    let clean = tail.replace('\\', "/");
    ensure!(
        clean.starts_with('/') && !clean.starts_with("//"),
        "expected an absolute drive path"
    );
    let parts = &clean[1..];
    ensure!(
        parts
            .split('/')
            .all(|p| !matches!(p, ".." | "." | "") && !p.contains(':')),
        "invalid path"
    );
    let drive = prefix
        .join("dosdevices")
        .join(format!("{}:", drive.to_ascii_lowercase()));
    Ok(drive.canonicalize()?.join(parts))
}

#[cfg(target_os = "macos")]
fn check_marker(marker: &Path, dir: &Path) -> Result<()> {
    use anyhow::ensure;
    let hash = marker
        .file_name()
        .and_then(|n| n.to_str())
        .and_then(|n| n.strip_prefix("warm-"))
        .and_then(|n| n.strip_suffix(".done"));
    ensure!(
        hash.is_some_and(|s| blake3::Hash::from_hex(s).is_ok()),
        "invalid completion marker"
    );
    ensure!(
        marker.parent() == Some(dir),
        "the native and Windows cache generations differ"
    );
    ensure!(!marker.is_symlink(), "invalid completion marker link");
    winmac_core::ensure_outside_repo(marker)?;
    Ok(())
}

#[cfg(target_os = "macos")]
pub(crate) fn native(paths: Vec<PathBuf>, jobs: Option<usize>) -> Result<()> {
    use anyhow::{Context, ensure};
    ensure!(
        std::env::var("WINMAC_GPU").as_deref() == Ok("metal"),
        "expected WINMAC_GPU=metal"
    );
    let [path] = paths.as_slice() else {
        anyhow::bail!("expected one shader pack")
    };
    let plan = std::env::var("WINMAC_PREWARM_PLAN").context("use tools/macos/prewarm-metal.sh")?;
    let (key, stamp) = plan.split_once(' ').context("missing Windows cache plan")?;
    ensure!(
        blake3::Hash::from_hex(key)?.as_bytes() == winmac_gpu::shader_warmup_key(),
        "the native and Windows translation settings differ"
    );
    let prefix = PathBuf::from(std::env::var_os("WINEPREFIX").context("missing Wine prefix")?);
    let pack = wine_path(&prefix, path.to_str().context("invalid pack path")?)?;
    let meta = pack.metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= MAX_FILE,
        "invalid shader pack"
    );
    let marker = wine_path(&prefix, stamp)?;
    let shaders = marker
        .parent()
        .and_then(Path::parent)
        .context("invalid cache root")?;
    ensure!(
        shaders.file_name().is_some_and(|n| n == "shaders"),
        "invalid shader cache"
    );
    winmac_core::ensure_outside_repo(shaders)?;
    let dir = winmac_gpu::shader_cache::use_shader_cache(shaders.to_owned())
        .context("could not open native cache")?;
    check_marker(&marker, &dir)?;
    eprintln!("Preparing the shader cache natively on macOS.");
    ensure!(
        scan(std::slice::from_ref(&pack), thread_count(jobs), &dir, None)?,
        "empty shader cache"
    );
    let after = pack.metadata()?;
    ensure!(
        meta.len() == after.len() && meta.modified()? == after.modified()?,
        "the pack changed during translation"
    );
    let (hits, misses) = winmac_gpu::shader_cache::counts();
    ensure!(hits + misses > 0, "no cache entries");
    std::fs::write(marker, b"ok")?;
    Ok(())
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn use_the_actual_drive_mapping_and_preserve_spaces() {
        let temp = std::env::temp_dir().join(format!("winmac-drive-{}", std::process::id()));
        std::fs::create_dir(&temp).unwrap();
        let drives = temp.join("dosdevices");
        std::fs::create_dir(&drives).unwrap();
        let volume = temp.join("Test Volume");
        std::fs::create_dir(&volume).unwrap();
        symlink(&volume, drives.join("c:")).unwrap();
        for path in [r"C:\a folder\file", "c:/a folder/file"] {
            assert_eq!(
                wine_path(&temp, path).unwrap(),
                volume.canonicalize().unwrap().join("a folder/file")
            );
        }
        for path in [
            r"C:relative",
            r"C:\..\bad",
            "//host/share",
            "C://host/share",
            "C:/D:/file",
            r"\\?\C:\file",
            "/root",
            "1:/file",
            "D:/not-mapped",
            "C:/dir/./file",
        ] {
            assert!(wine_path(&temp, path).is_err(), "{path}");
        }
        std::fs::remove_file(drives.join("c:")).unwrap();
        for dir in [drives, volume, temp] {
            std::fs::remove_dir(dir).unwrap();
        }
    }

    #[test]
    fn marker_must_be_a_hash_in_the_exact_generation() {
        let dir = std::env::temp_dir().join("winmac-test-generation");
        let name = format!("warm-{}.done", blake3::hash(b"pack"));
        let marker = dir.join(name);
        assert!(check_marker(&marker, &dir).is_ok());
        assert!(check_marker(&marker, &dir.join("other")).is_err());
        for name in [
            "warm-abc.done",
            "warm-.done",
            "other",
            "warm-file.done/extra",
        ] {
            assert!(check_marker(&dir.join(name), &dir).is_err());
        }
    }
}
