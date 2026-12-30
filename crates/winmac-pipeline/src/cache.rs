use std::collections::HashSet;
use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};

use crate::Converter;

/// Identifies one conversion result.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct CacheKey(blake3::Hash);

impl CacheKey {
    fn new(converter: &dyn Converter, input: &[u8]) -> Self {
        let mut h = blake3::Hasher::new();
        h.update(converter.id().as_bytes());
        h.update(&[0]);
        h.update(&converter.version().to_le_bytes());
        h.update(input);
        CacheKey(h.finalize())
    }

    fn to_hex(self) -> String {
        self.0.to_hex().to_string()
    }
}

thread_local! {
    static LAST: std::cell::RefCell<Option<PathBuf>> = const { std::cell::RefCell::new(None) };
}

/// The entry this thread's last [`Cache::get_or_convert`] gave, once: for a caller further up that wants to know where
/// the result is on disk. It says nothing about what the entry holds.
pub fn take_last_entry() -> Option<PathBuf> {
    LAST.take()
}

/// Content-addressed store under the user's cache directory.
#[derive(Debug, Clone)]
pub struct Cache {
    root: PathBuf,
    /// Shared for the cache's lifetime. Offline pruning takes the matching
    /// exclusive lock before walking or deleting entries.
    _lease: Option<Arc<CollectionLock>>,
}

/// Result of an offline shader-cache prune.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct PruneReport {
    pub examined: u64,
    pub removed: u64,
    pub bytes_removed: u64,
    pub bytes_remaining: u64,
    pub protected: u64,
}

#[derive(Debug, Clone)]
struct Entry {
    path: PathBuf,
    relative: String,
    bytes: u64,
    last_use: SystemTime,
}

const LOCK_FILE: &str = ".winmac-pipeline-cache.lock";

impl Cache {
    /// Opens (creating) a cache at `root`. Refuses locations inside the repo.
    pub fn open(root: impl Into<PathBuf>) -> Result<Self> {
        Self::open_with_lock(root.into(), locking_enabled())
    }

    fn open_with_lock(root: PathBuf, enabled: bool) -> Result<Self> {
        winmac_core::ensure_outside_repo(&root)?;
        std::fs::create_dir_all(&root).with_context(|| format!("creating {}", root.display()))?;
        // Cache roots are versioned children of a collection directory. The
        // parent lock keeps an offline prune from racing any live worker or
        // Metal archive reader that owns this Cache.
        let lease = if enabled {
            Some(Arc::new(
                acquire_lock(open_lock(root.parent().unwrap_or(&root))?, false)
                    .with_context(|| format!("locking cache lease in {}", root.display()))?,
            ))
        } else {
            None
        };
        Ok(Cache {
            root,
            _lease: lease,
        })
    }

    /// Prunes a collection of versioned caches outside shader lookup and
    /// conversion. Pass `None` or zero to disable pruning without touching
    /// the filesystem. `protected` entries are slash-separated paths
    /// relative to `collection`, for example
    /// `0123456789abcdef/ab/<remaining key bytes>`.
    ///
    /// Pruning requires WINMAC_CACHE_LOCK=1. Only sessions started with this
    /// switch hold leases. The exclusive lock fails while any lease is live.
    /// Entry age uses filesystem access time (maxed with modification
    /// time so new entries stay young); filesystems that do not update access
    /// time therefore provide oldest-created-first behavior.
    pub fn prune_collection(
        collection: impl AsRef<Path>,
        max_bytes: Option<u64>,
        protected: &[String],
    ) -> Result<PruneReport> {
        Self::prune_with_lock(collection.as_ref(), max_bytes, protected, locking_enabled())
    }

    fn prune_with_lock(
        collection: &Path,
        max_bytes: Option<u64>,
        protected: &[String],
        enabled: bool,
    ) -> Result<PruneReport> {
        let Some(max_bytes) = max_bytes.filter(|&bytes| bytes > 0) else {
            return Ok(PruneReport::default());
        };
        anyhow::ensure!(enabled, "cache-prune requires WINMAC_CACHE_LOCK=1");
        if !collection.is_dir() {
            return Ok(PruneReport::default());
        }
        let protected = protected
            .iter()
            .map(|entry| {
                validate_relative_entry(entry)
                    .with_context(|| format!("invalid protected cache entry {entry:?}"))?;
                Ok(entry.to_ascii_lowercase())
            })
            .collect::<Result<HashSet<_>>>()?;
        let _lock = acquire_lock(open_lock(collection)?, true).with_context(|| {
            format!(
                "cache in {} is in use; stop WinMac and retry pruning",
                collection.display()
            )
        })?;
        let entries = collect_entries(collection)?;
        prune_entries(entries, max_bytes, &protected)
    }

    fn path_for(&self, key: &CacheKey) -> PathBuf {
        let hex = key.to_hex();
        self.root.join(&hex[..2]).join(&hex[2..])
    }

    /// Returns the cached output for `input`, converting it first if needed.
    ///
    /// Asks for no file's or folder's metadata, which under Wine is a call
    /// to its mount manager: the pipeline workers look up every shader here,
    /// and such calls have hung them.
    pub fn get_or_convert(&self, converter: &dyn Converter, input: &[u8]) -> Result<PathBuf> {
        let key = CacheKey::new(converter, input);
        let path = self.path_for(&key);
        let hit = published(&path).unwrap_or_else(|error| {
            // A permissions problem can affect every shader in a pack.
            static WARN: std::sync::Once = std::sync::Once::new();
            WARN.call_once(|| {
                tracing::warn!(
                    converter = converter.id(), path = %path.display(), %error,
                    "cache lookup failed, treating as a miss (first error only)"
                );
            });
            false
        });
        if hit {
            tracing::trace!(converter = converter.id(), key = %key.to_hex(), "cache hit");
            LAST.set(Some(path.clone()));
            return Ok(path);
        }
        let output = converter
            .convert(input)
            .with_context(|| format!("converter {} v{}", converter.id(), converter.version()))?;
        let dir = path.parent().expect("hashed path has a parent");
        make_dir(dir)?;
        // Write-then-rename so readers never see partial output.
        let (tmp, mut file) = tempfile_in(dir)?;
        let written = file.write_all(&output);
        drop(file);
        if let Err(err) = written {
            let _ = std::fs::remove_file(&tmp);
            return Err(err.into());
        }
        if let Err(err) = std::fs::rename(&tmp, &path) {
            let _ = std::fs::remove_file(&tmp);
            if !published(&path).unwrap_or(false) {
                return Err(err.into());
            }
        }
        LAST.set(Some(path.clone()));
        Ok(path)
    }
}

fn locking_enabled() -> bool {
    std::env::var("WINMAC_CACHE_LOCK").as_deref() == Ok("1")
}

#[derive(Debug)]
struct CollectionLock {
    _file: File,
}

#[cfg(windows)]
impl Drop for CollectionLock {
    fn drop(&mut self) {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::UnlockFileEx;

        // SAFETY: the handle is still open and the range matches LockFileEx.
        unsafe {
            let mut offset = std::mem::zeroed();
            UnlockFileEx(self._file.as_raw_handle(), 0, 1, 0, &mut offset);
        }
    }
}

fn open_lock(dir: &Path) -> Result<File> {
    std::fs::create_dir_all(dir)
        .with_context(|| format!("creating cache lock folder {}", dir.display()))?;
    OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join(LOCK_FILE))
        .with_context(|| format!("opening cache lock in {}", dir.display()))
}

fn acquire_lock(file: File, exclusive: bool) -> Result<CollectionLock> {
    #[cfg(unix)]
    if exclusive {
        fs2::FileExt::try_lock_exclusive(&file)?;
    } else {
        fs2::FileExt::lock_shared(&file)?;
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::Storage::FileSystem::{
            LOCKFILE_EXCLUSIVE_LOCK, LOCKFILE_FAIL_IMMEDIATELY, LockFileEx,
        };

        let flags = if exclusive {
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY
        } else {
            0
        };
        // SAFETY: the synchronous handle and zero-offset OVERLAPPED live through the call.
        let ok = unsafe {
            let mut offset = std::mem::zeroed();
            LockFileEx(file.as_raw_handle(), flags, 0, 1, 0, &mut offset)
        };
        if ok == 0 {
            return Err(io::Error::last_os_error().into());
        }
    }
    #[cfg(not(any(unix, windows)))]
    anyhow::bail!("cache locking is unsupported on this platform");
    Ok(CollectionLock { _file: file })
}

fn valid_hex_part(value: &str, len: usize) -> bool {
    value.len() == len && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn validate_relative_entry(value: &str) -> Result<()> {
    let parts: Vec<_> = value.split('/').collect();
    anyhow::ensure!(
        parts.len() == 3
            && valid_hex_part(parts[0], 16)
            && valid_hex_part(parts[1], 2)
            && valid_hex_part(parts[2], 62),
        "expected <16-hex translator>/<2-hex shard>/<62-hex entry>"
    );
    Ok(())
}

fn collect_entries(collection: &Path) -> Result<Vec<Entry>> {
    let mut entries = Vec::new();
    for build in std::fs::read_dir(collection)
        .with_context(|| format!("reading {}", collection.display()))?
    {
        let build = build?;
        let build_name = build.file_name();
        let build_name = build_name.to_string_lossy();
        if !valid_hex_part(&build_name, 16) || !build.file_type()?.is_dir() {
            continue;
        }
        for shard in std::fs::read_dir(build.path())? {
            let shard = shard?;
            let shard_name = shard.file_name();
            let shard_name = shard_name.to_string_lossy();
            if !valid_hex_part(&shard_name, 2) || !shard.file_type()?.is_dir() {
                continue;
            }
            for item in std::fs::read_dir(shard.path())? {
                let item = item?;
                let name = item.file_name();
                let name = name.to_string_lossy();
                if !valid_hex_part(&name, 62) || !item.file_type()?.is_file() {
                    continue;
                }
                let metadata = item.metadata()?;
                let modified = metadata.modified().unwrap_or(UNIX_EPOCH);
                let accessed = metadata.accessed().unwrap_or(UNIX_EPOCH);
                entries.push(Entry {
                    path: item.path(),
                    relative: format!("{build_name}/{shard_name}/{name}").to_ascii_lowercase(),
                    bytes: metadata.len(),
                    last_use: accessed.max(modified),
                });
            }
        }
    }
    Ok(entries)
}

fn prune_entries(
    mut entries: Vec<Entry>,
    max_bytes: u64,
    protected: &HashSet<String>,
) -> Result<PruneReport> {
    let bytes_remaining = entries
        .iter()
        .fold(0u64, |total, entry| total.saturating_add(entry.bytes));
    let examined = entries.len() as u64;
    let protected_count = entries
        .iter()
        .filter(|entry| protected.contains(&entry.relative))
        .count() as u64;
    entries.sort_by_key(|entry| entry.last_use);
    let mut report = PruneReport {
        examined,
        bytes_remaining,
        protected: protected_count,
        ..PruneReport::default()
    };
    for entry in entries {
        if report.bytes_remaining <= max_bytes {
            break;
        }
        if protected.contains(&entry.relative) {
            continue;
        }
        std::fs::remove_file(&entry.path)
            .with_context(|| format!("removing cache entry {}", entry.path.display()))?;
        report.removed += 1;
        report.bytes_removed += entry.bytes;
        report.bytes_remaining = report.bytes_remaining.saturating_sub(entry.bytes);
    }
    Ok(report)
}

/// Whether `path` holds an entry. On Windows the file is opened instead of
/// asked for its metadata (`Path::is_file`), whose volume serial number Wine
/// gets from its mount manager. A folder does not open as a file there.
fn published(path: &Path) -> io::Result<bool> {
    let result = if cfg!(windows) {
        File::open(path).map(|_| true)
    } else {
        path.metadata().map(|m| m.is_file())
    };
    match result {
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        other => other,
    }
}

/// Makes folder `dir` and its parents unless it is there. Not
/// `create_dir_all` alone, which asks for the metadata of a folder that is
/// there (`Path::is_dir`): a call to Wine's mount manager, like the ones
/// [`Cache::get_or_convert`] avoids. The cache's 256 folders are there after
/// the first few hundred entries, and the GPU pipeline library makes its
/// folder at every save, on the pipeline workers.
pub fn make_dir(dir: &Path) -> io::Result<()> {
    match std::fs::create_dir(dir) {
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => std::fs::create_dir_all(dir),
        made => made,
    }
}

fn tempfile_in(dir: &Path) -> io::Result<(PathBuf, File)> {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    create_tempfile_in(dir, &COUNTER)
}

fn create_tempfile_in(dir: &Path, counter: &AtomicU64) -> io::Result<(PathBuf, File)> {
    // An interrupted writer can leave a file behind, and process IDs are
    // reused. Keep it intact and try a new name rather than failing a miss.
    for _ in 0..128 {
        let n = counter.fetch_add(1, Ordering::Relaxed);
        let path = dir.join(format!(".tmp-{}-{n}", std::process::id()));
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(file) => return Ok((path, file)),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not create a unique cache staging file after 128 attempts",
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    struct Upper {
        version: u32,
        runs: AtomicUsize,
    }

    impl Converter for Upper {
        fn id(&self) -> &'static str {
            "test.upper"
        }
        fn version(&self) -> u32 {
            self.version
        }
        fn convert(&self, input: &[u8]) -> Result<Vec<u8>> {
            self.runs.fetch_add(1, Ordering::Relaxed);
            Ok(input.to_ascii_uppercase())
        }
    }

    /// How many staging (`.tmp-*`) files `dir` holds.
    fn staging_files(dir: &Path) -> usize {
        std::fs::read_dir(dir)
            .unwrap()
            .filter(|e| {
                e.as_ref()
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".tmp-")
            })
            .count()
    }

    fn entry(root: &Path, name: &str, bytes: usize, age: u64) -> Entry {
        let relative = format!("0123456789abcdef/{}/{}", &name[..2], &name[2..]);
        let path = root.join(&relative);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, vec![b'x'; bytes]).unwrap();
        Entry {
            path,
            relative,
            bytes: bytes as u64,
            last_use: UNIX_EPOCH + std::time::Duration::from_secs(age),
        }
    }

    #[test]
    fn converts_once_then_hits() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = Upper {
            version: 1,
            runs: AtomicUsize::new(0),
        };
        let a = cache.get_or_convert(&conv, b"abc").unwrap();
        let b = cache.get_or_convert(&conv, b"abc").unwrap();
        assert_eq!(a, b);
        assert_eq!(std::fs::read(&a).unwrap(), b"ABC");
        assert_eq!(conv.runs.load(Ordering::Relaxed), 1);
    }

    /// A converter may legitimately produce no bytes.
    struct Empty {
        runs: AtomicUsize,
    }

    impl Converter for Empty {
        fn id(&self) -> &'static str {
            "test.empty"
        }
        fn version(&self) -> u32 {
            1
        }
        fn convert(&self, _input: &[u8]) -> Result<Vec<u8>> {
            self.runs.fetch_add(1, Ordering::Relaxed);
            Ok(Vec::new())
        }
    }

    #[test]
    fn empty_converter_output_is_cached_without_reconverting() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = Empty {
            runs: AtomicUsize::new(0),
        };
        let a = cache.get_or_convert(&conv, b"abc").unwrap();
        let b = cache.get_or_convert(&conv, b"abc").unwrap();
        assert_eq!(a, b);
        assert_eq!(std::fs::read(&a).unwrap(), b"");
        assert_eq!(conv.runs.load(Ordering::Relaxed), 1);
        assert_eq!(staging_files(a.parent().unwrap()), 0);
    }

    #[test]
    fn failed_publication_removes_the_staging_file() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = Upper {
            version: 1,
            runs: AtomicUsize::new(0),
        };
        let path = cache.path_for(&CacheKey::new(&conv, b"abc"));
        std::fs::create_dir_all(&path).unwrap();

        assert!(cache.get_or_convert(&conv, b"abc").is_err());
        assert!(path.is_dir());
        assert_eq!(
            std::fs::read_dir(path.parent().unwrap()).unwrap().count(),
            1
        );
        assert_eq!(staging_files(path.parent().unwrap()), 0);
    }

    #[test]
    fn valid_entry_at_the_destination_is_used_without_converting() {
        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = Upper {
            version: 1,
            runs: AtomicUsize::new(0),
        };
        let path = cache.path_for(&CacheKey::new(&conv, b"abc"));
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, b"already published").unwrap();

        let got = cache.get_or_convert(&conv, b"abc").unwrap();
        assert_eq!(got, path);
        assert_eq!(std::fs::read(&got).unwrap(), b"already published");
        assert_eq!(conv.runs.load(Ordering::Relaxed), 0);
        assert_eq!(staging_files(path.parent().unwrap()), 0);
    }

    #[test]
    fn publication_over_a_raced_entry_leaves_no_staging_file() {
        struct RacingUpper {
            cache: Cache,
        }

        impl Converter for RacingUpper {
            fn id(&self) -> &'static str {
                "test.upper"
            }
            fn version(&self) -> u32 {
                1
            }
            fn convert(&self, input: &[u8]) -> Result<Vec<u8>> {
                let output = input.to_ascii_uppercase();
                // Another writer publishes the entry while we convert.
                let path = self.cache.path_for(&CacheKey::new(self, input));
                std::fs::create_dir_all(path.parent().unwrap())?;
                std::fs::write(&path, &output)?;
                Ok(output)
            }
        }

        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = RacingUpper {
            cache: cache.clone(),
        };
        let path = cache.get_or_convert(&conv, b"abc").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"ABC");
        assert_eq!(
            std::fs::read_dir(path.parent().unwrap()).unwrap().count(),
            1
        );
        assert_eq!(staging_files(path.parent().unwrap()), 0);
    }

    #[cfg(windows)]
    #[test]
    fn accepts_entry_published_concurrently_while_open() {
        use std::os::windows::fs::OpenOptionsExt;

        struct RacingUpper {
            cache: Cache,
            held: std::sync::Mutex<Option<std::fs::File>>,
        }

        impl Converter for RacingUpper {
            fn id(&self) -> &'static str {
                "test.upper"
            }
            fn version(&self) -> u32 {
                1
            }
            fn convert(&self, input: &[u8]) -> Result<Vec<u8>> {
                let output = input.to_ascii_uppercase();
                let key = CacheKey::new(self, input);
                let path = self.cache.path_for(&key);
                let dir = path.parent().unwrap();
                std::fs::create_dir_all(dir)?;
                std::fs::write(&path, &output)?;
                // FILE_SHARE_READ permits readers but prevents replacement while held.
                *self.held.lock().unwrap() = Some(
                    std::fs::OpenOptions::new()
                        .read(true)
                        .share_mode(1)
                        .open(&path)?,
                );
                let (probe, mut probe_file) = tempfile_in(dir)?;
                probe_file.write_all(&output)?;
                drop(probe_file);
                assert!(
                    std::fs::rename(&probe, &path).is_err(),
                    "the open reader must prevent replacing the published entry"
                );
                std::fs::remove_file(probe)?;
                Ok(output)
            }
        }

        let tmp = tempfile::tempdir().unwrap();
        let cache = Cache::open(tmp.path().join("cache")).unwrap();
        let conv = RacingUpper {
            cache: cache.clone(),
            held: std::sync::Mutex::new(None),
        };
        let path = cache.get_or_convert(&conv, b"abc").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"ABC");
        assert_eq!(
            std::fs::read_dir(path.parent().unwrap()).unwrap().count(),
            1
        );
    }

    #[test]
    fn staging_retries_collisions_without_changing_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let counter = AtomicU64::new(0);
        for n in 0..2 {
            std::fs::write(
                dir.path().join(format!(".tmp-{}-{n}", std::process::id())),
                b"stale",
            )
            .unwrap();
        }

        let (path, mut file) = create_tempfile_in(dir.path(), &counter).unwrap();
        file.write_all(b"fresh").unwrap();
        drop(file);
        assert_eq!(
            path.file_name().unwrap(),
            format!(".tmp-{}-2", std::process::id()).as_str()
        );
        assert_eq!(std::fs::read(&path).unwrap(), b"fresh");
        for n in 0..2 {
            assert_eq!(
                std::fs::read(dir.path().join(format!(".tmp-{}-{n}", std::process::id()))).unwrap(),
                b"stale"
            );
        }
        assert_eq!(counter.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn staging_collision_retries_are_bounded() {
        let dir = tempfile::tempdir().unwrap();
        let counter = AtomicU64::new(0);
        for n in 0..128 {
            std::fs::write(
                dir.path().join(format!(".tmp-{}-{n}", std::process::id())),
                b"stale",
            )
            .unwrap();
        }

        let error = create_tempfile_in(dir.path(), &counter).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
        assert_eq!(counter.load(Ordering::Relaxed), 128);
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 128);
    }

    #[test]
    fn staging_does_not_retry_other_io_errors() {
        let dir = tempfile::tempdir().unwrap();
        let counter = AtomicU64::new(0);
        let missing = dir.path().join("missing");

        let error = create_tempfile_in(&missing, &counter).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::NotFound);
        assert_eq!(counter.load(Ordering::Relaxed), 1);
        assert!(!missing.exists());
    }

    #[test]
    fn folders_are_made_once_with_their_parents() {
        let dir = tempfile::tempdir().unwrap();
        let deep = dir.path().join("a").join("b");
        make_dir(&deep).unwrap();
        assert!(deep.is_dir());
        make_dir(&deep).unwrap();
        std::fs::write(deep.join("kept"), b"kept").unwrap();
        make_dir(&deep).unwrap();
        assert_eq!(std::fs::read(deep.join("kept")).unwrap(), b"kept");
    }

    #[test]
    fn only_files_count_as_entries() {
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("file");
        std::fs::write(&file, b"x").unwrap();
        assert!(published(&file).unwrap());
        assert!(!published(&dir.path().join("missing")).unwrap());
        // On Windows opening a directory as a file can return AccessDenied.
        assert!(!published(dir.path()).unwrap_or(false));
    }

    #[test]
    fn failed_lookup_is_distinct_from_a_missing_entry() {
        let dir = tempfile::tempdir().unwrap();
        let invalid = dir.path().join("bad\0name");
        assert_eq!(
            published(&invalid).unwrap_err().kind(),
            io::ErrorKind::InvalidInput
        );
    }

    #[test]
    fn version_bump_invalidates() {
        let v1 = Upper {
            version: 1,
            runs: AtomicUsize::new(0),
        };
        let v2 = Upper {
            version: 2,
            runs: AtomicUsize::new(0),
        };
        assert_ne!(CacheKey::new(&v1, b"x"), CacheKey::new(&v2, b"x"));
    }

    #[test]
    fn refuses_cache_inside_repo() {
        let inside = Path::new(env!("CARGO_MANIFEST_DIR")).join("cache");
        assert!(Cache::open(inside).is_err());
    }

    #[test]
    fn prune_keeps_entries_when_under_the_limit() {
        let dir = tempfile::tempdir().unwrap();
        let entries = vec![
            entry(dir.path(), &format!("{:064x}", 1), 4, 1),
            entry(dir.path(), &format!("{:064x}", 2), 5, 2),
        ];
        let report = prune_entries(entries, 9, &HashSet::new()).unwrap();
        assert_eq!(report.removed, 0);
        assert_eq!(report.bytes_remaining, 9);
    }

    #[test]
    fn prune_removes_oldest_entries_until_the_limit_is_met() {
        let dir = tempfile::tempdir().unwrap();
        let oldest = entry(dir.path(), &format!("{:064x}", 1), 4, 1);
        let middle = entry(dir.path(), &format!("{:064x}", 2), 4, 2);
        let newest = entry(dir.path(), &format!("{:064x}", 3), 4, 3);
        let report =
            prune_entries(vec![oldest, middle, newest.clone()], 5, &HashSet::new()).unwrap();
        assert_eq!(report.removed, 2);
        assert_eq!(report.bytes_removed, 8);
        assert_eq!(report.bytes_remaining, 4);
        assert!(!newest.path.with_file_name(format!("{:062x}", 1)).exists());
        assert!(newest.path.exists());
    }

    #[test]
    fn prune_skips_protected_entries_even_when_the_limit_cannot_be_met() {
        let dir = tempfile::tempdir().unwrap();
        let protected = entry(dir.path(), &format!("{:064x}", 1), 4, 1);
        let ordinary = entry(dir.path(), &format!("{:064x}", 2), 4, 2);
        let keep = protected.relative.clone();
        let report =
            prune_entries(vec![protected, ordinary.clone()], 1, &HashSet::from([keep])).unwrap();
        assert_eq!(report.removed, 1);
        assert_eq!(report.protected, 1);
        assert_eq!(report.bytes_remaining, 4);
        assert!(!ordinary.path.exists());
    }

    #[test]
    fn collection_prune_respects_uppercase_protected_paths() {
        let dir = tempfile::tempdir().unwrap();
        let collection = dir.path().join("shaders");
        let protected = entry(&collection, &"ab".repeat(32), 4, 1);
        let ordinary = entry(&collection, &format!("{:064x}", 2), 4, 2);
        let report = Cache::prune_with_lock(
            &collection,
            Some(4),
            &[protected.relative.to_ascii_uppercase()],
            true,
        )
        .unwrap();
        assert_eq!(report.examined, 2);
        assert_eq!(report.removed, 1);
        assert_eq!(report.bytes_remaining, 4);
        assert_eq!(report.protected, 1);
        assert!(protected.path.exists());
        assert!(!ordinary.path.exists());
    }

    #[test]
    fn disabled_locking_skips_parent_and_refuses_pruning() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("0123456789abcdef");
        std::fs::create_dir(&root).unwrap();
        std::fs::create_dir(dir.path().join(LOCK_FILE)).unwrap();
        Cache::open_with_lock(root, false).unwrap();
        let err = Cache::prune_with_lock(dir.path(), Some(1), &[], false).unwrap_err();
        assert!(err.to_string().contains("WINMAC_CACHE_LOCK=1"));
    }

    #[test]
    fn disabled_pruning_is_a_no_op() {
        let dir = tempfile::tempdir().unwrap();
        let collection = dir.path().join("shaders");
        let entry_path = collection.join("0123456789abcdef/aa").join("b".repeat(62));
        std::fs::create_dir_all(entry_path.parent().unwrap()).unwrap();
        std::fs::write(&entry_path, b"still here").unwrap();
        assert_eq!(
            Cache::prune_collection(&collection, None, &[]).unwrap(),
            PruneReport::default()
        );
        assert_eq!(
            Cache::prune_collection(&collection, Some(0), &[]).unwrap(),
            PruneReport::default()
        );
        assert_eq!(std::fs::read(entry_path).unwrap(), b"still here");
    }

    #[test]
    fn prune_refuses_while_a_cache_handle_is_live() {
        let dir = tempfile::tempdir().unwrap();
        let collection = dir.path().join("shaders");
        let cache = Cache::open_with_lock(collection.join("0123456789abcdef"), true).unwrap();
        let error = Cache::prune_with_lock(&collection, Some(1), &[], true).unwrap_err();
        assert!(format!("{error:#}").contains("is in use"));
        drop(cache);
        Cache::prune_with_lock(&collection, Some(1), &[], true).unwrap();
    }

    #[test]
    fn protected_paths_must_name_a_real_cache_key_shape() {
        let dir = tempfile::tempdir().unwrap();
        let collection = dir.path().join("shaders");
        std::fs::create_dir_all(&collection).unwrap();
        assert!(
            Cache::prune_with_lock(&collection, Some(1), &["../outside".into()], true).is_err()
        );
    }
}
