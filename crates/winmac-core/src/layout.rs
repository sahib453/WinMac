//! The package layout: the list of files a console package was built from,
//! checked against the game folder before play.
//!
//! An Xbox package carries the layout it was made with (`layout_*.xml` next
//! to the executable). Each `<Chunk>` names the files of one installation
//! chunk through `<FileGroup DestinationPath="\dir\" Include="name" />`. A
//! dump that misses some of them still starts: the title quietly uses its
//! stand-in data in their place (a fallback texture on the surfaces whose
//! textures are missing, for example), and nothing in the log points at the
//! files. Checking the folder against the layout names them before play.
//!
//! The layout lists names only, no sizes or hashes, so a file that is
//! present but damaged is not found here. Names are compared without case:
//! a layout and the folder it describes often differ in case.

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::io;
use std::path::{Path, PathBuf};

/// The switch that turns the check off (`0`).
pub const SWITCH: &str = "WINMAC_LAYOUT_CHECK";

/// Whether the check runs: on unless [`SWITCH`] is `0`.
pub fn enabled(value: Option<&str>) -> bool {
    value != Some("0")
}

/// One file the layout lists.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// The installation chunk that holds it, when the layout names one.
    pub chunk: Option<u32>,
    /// Its path in the package, `/`-separated and relative to the package
    /// root. The last component may hold `*` and `?` wildcards.
    pub path: String,
}

/// The result of checking a folder against its layouts.
#[derive(Debug, Default)]
pub struct Report {
    /// The layout files read.
    pub layouts: Vec<PathBuf>,
    /// The number of entries they list.
    pub listed: usize,
    /// The entries with no file in the folder, in layout order.
    pub missing: Vec<Entry>,
}

impl Report {
    /// One line for the log or the launcher: all present, or how many are
    /// missing and from which chunks, with up to `shown` of their paths.
    pub fn summary(&self, shown: usize) -> String {
        if self.missing.is_empty() {
            return format!(
                "all {} files of the package layout are present",
                self.listed
            );
        }
        let mut chunks: Vec<u32> = self.missing.iter().filter_map(|e| e.chunk).collect();
        chunks.sort_unstable();
        chunks.dedup();
        let chunks = match chunks.len() {
            0 => String::new(),
            1 => format!(" (chunk {})", chunks[0]),
            _ => format!(
                " (chunks {})",
                chunks
                    .iter()
                    .map(u32::to_string)
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
        };
        let mut paths: Vec<&str> = self
            .missing
            .iter()
            .take(shown)
            .map(|e| e.path.as_str())
            .collect();
        if self.missing.len() > shown {
            paths.push("…");
        }
        format!(
            "{} of {} files of the package layout are missing{chunks}: {}. The title shows stand-in data \
             (such as a checkered fallback texture) where they are used; copy them from your console again",
            self.missing.len(),
            self.listed,
            paths.join(", ")
        )
    }
}

/// The layout files in `dir`: `layout_*.xml`, any case, sorted.
pub fn find(dir: &Path) -> io::Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().to_ascii_lowercase();
        if name.starts_with("layout_") && name.ends_with(".xml") && entry.path().is_file() {
            found.push(entry.path());
        }
    }
    found.sort();
    Ok(found)
}

/// Checks `dir` against the layouts in it. `None` when it holds no layout.
///
/// With more than one layout, a file counts only when every layout lists it.
/// A layout left over from an older version of the package (an update copied
/// over a dump, say) then cannot name a file the update removed, and a
/// layout is never more than a hint: it cannot stop the run.
pub fn check(dir: &Path) -> io::Result<Option<Report>> {
    let layouts = find(dir)?;
    if layouts.is_empty() {
        return Ok(None);
    }
    let mut lists = Vec::new();
    for layout in &layouts {
        let bytes = std::fs::read(layout)?;
        lists.push(parse(&String::from_utf8_lossy(&bytes)));
    }
    let mut count: HashMap<String, usize> = HashMap::new();
    for list in &lists {
        let mut seen = HashSet::new();
        for entry in list {
            let key = entry.path.to_ascii_lowercase();
            if seen.insert(key.clone()) {
                *count.entry(key).or_default() += 1;
            }
        }
    }
    let mut seen = HashSet::new();
    let entries: Vec<Entry> = lists
        .swap_remove(0)
        .into_iter()
        .filter(|e| {
            let key = e.path.to_ascii_lowercase();
            count[&key] == layouts.len() && seen.insert(key)
        })
        .collect();
    let mut folder = Folder::new(dir);
    let missing = entries
        .iter()
        .filter(|e| !folder.has(&e.path))
        .cloned()
        .collect();
    Ok(Some(Report {
        layouts,
        listed: entries.len(),
        missing,
    }))
}

/// The files a layout lists, in order. Anything that is not a `<Chunk>` or
/// `<FileGroup>` tag is skipped, and a group with no `Include` lists nothing.
pub fn parse(xml: &str) -> Vec<Entry> {
    let mut entries = Vec::new();
    let mut chunk = None;
    let mut rest = xml;
    while let Some(start) = rest.find('<') {
        rest = &rest[start + 1..];
        if let Some(comment) = rest.strip_prefix("!--") {
            rest = comment.find("-->").map_or("", |end| &comment[end + 3..]);
            continue;
        }
        let end = tag_end(rest);
        let tag = &rest[..end];
        rest = &rest[(end + 1).min(rest.len())..];
        let name_end = tag
            .find(|c: char| c.is_whitespace() || c == '/')
            .unwrap_or(tag.len());
        let (name, attributes) = tag.split_at(name_end);
        if name.eq_ignore_ascii_case("Chunk") {
            chunk = attribute(attributes, "Id").and_then(|id| id.trim().parse().ok());
        } else if name.eq_ignore_ascii_case("/Chunk") {
            chunk = None;
        } else if name.eq_ignore_ascii_case("FileGroup") {
            let Some(include) = attribute(attributes, "Include") else {
                continue;
            };
            let dir = attribute(attributes, "DestinationPath").unwrap_or_default();
            let path: Vec<&str> = dir
                .split(['\\', '/'])
                .chain(include.split(['\\', '/']))
                .filter(|part| !part.is_empty() && *part != ".")
                .collect();
            if !path.is_empty() {
                entries.push(Entry {
                    chunk,
                    path: path.join("/"),
                });
            }
        }
    }
    entries
}

/// The index of the `>` that closes the tag starting `tag`, skipping any
/// inside quoted values; the length when it is never closed.
fn tag_end(tag: &str) -> usize {
    let mut quote = None;
    for (i, c) in tag.char_indices() {
        match (quote, c) {
            (None, '"' | '\'') => quote = Some(c),
            (Some(q), _) if c == q => quote = None,
            (None, '>') => return i,
            _ => {}
        }
    }
    tag.len()
}

/// The value of attribute `key` (any case) in `attributes`, unescaped.
fn attribute(attributes: &str, key: &str) -> Option<String> {
    let mut rest = attributes;
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_whitespace() || c == '/');
        let eq = rest.find('=')?;
        let name = rest[..eq].trim();
        let after = rest[eq + 1..].trim_start();
        let quote = after.chars().next().filter(|c| *c == '"' || *c == '\'')?;
        let close = after[1..].find(quote)? + 1;
        if name.eq_ignore_ascii_case(key) {
            return Some(unescape(&after[1..close]));
        }
        rest = &after[close + 1..];
    }
}

fn unescape(value: &str) -> String {
    value
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

/// The game folder, looked up without case. Each directory is listed once.
struct Folder {
    root: PathBuf,
    /// Per directory (relative, lowercased): lowercased name → on-disk name.
    listings: HashMap<String, Option<HashMap<String, OsString>>>,
}

impl Folder {
    fn new(root: &Path) -> Self {
        Self {
            root: root.to_path_buf(),
            listings: HashMap::new(),
        }
    }

    /// Whether a file at `path` (`/`-separated; wildcards in the last part)
    /// exists, comparing each component without case.
    fn has(&mut self, path: &str) -> bool {
        let parts: Vec<&str> = path.split('/').collect();
        let Some((last, dirs)) = parts.split_last() else {
            return false;
        };
        let mut actual = self.root.clone();
        let mut key = String::new();
        for dir in dirs {
            let Some(name) = self.lookup(&key, &actual, dir) else {
                return false;
            };
            actual.push(name);
            key.push('/');
            key.push_str(&dir.to_ascii_lowercase());
        }
        if last.contains(['*', '?']) {
            let pattern = last.to_ascii_lowercase();
            let Some(listing) = self.listing(&key, &actual) else {
                return false;
            };
            let matches: Vec<OsString> = listing
                .iter()
                .filter(|(lower, _)| wildcard(&pattern, lower))
                .map(|(_, name)| name.clone())
                .collect();
            return matches.iter().any(|name| actual.join(name).is_file());
        }
        self.lookup(&key, &actual, last)
            .is_some_and(|name| actual.join(name).is_file())
    }

    fn lookup(&mut self, key: &str, actual: &Path, name: &str) -> Option<OsString> {
        self.listing(key, actual)?
            .get(&name.to_ascii_lowercase())
            .cloned()
    }

    fn listing(&mut self, key: &str, actual: &Path) -> Option<&HashMap<String, OsString>> {
        self.listings
            .entry(key.to_string())
            .or_insert_with(|| {
                let read = std::fs::read_dir(actual).ok()?;
                Some(
                    read.flatten()
                        .map(|e| {
                            (
                                e.file_name().to_string_lossy().to_ascii_lowercase(),
                                e.file_name(),
                            )
                        })
                        .collect(),
                )
            })
            .as_ref()
    }
}

/// `*` and `?` matching, over already lowercased text.
fn wildcard(pattern: &str, name: &str) -> bool {
    let (p, n): (Vec<char>, Vec<char>) = (pattern.chars().collect(), name.chars().collect());
    let (mut pi, mut ni, mut star, mut mark) = (0, 0, None, 0);
    while ni < n.len() {
        if pi < p.len() && (p[pi] == '?' || p[pi] == n[ni]) {
            pi += 1;
            ni += 1;
        } else if pi < p.len() && p[pi] == '*' {
            star = Some(pi);
            mark = ni;
            pi += 1;
        } else if let Some(s) = star {
            pi = s + 1;
            mark += 1;
            ni = mark;
        } else {
            return false;
        }
    }
    p[pi..].iter().all(|c| *c == '*')
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A made-up layout in the console format: no file of any real package.
    const LAYOUT: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<Package>
  <Chunk Id="1000">
    <FileGroup SourcePath=".\" DestinationPath="\" Include="Game.Config" />
    <FileGroup SourcePath=".\" DestinationPath="\" Include="title.exe" />
  </Chunk>
  <!-- <FileGroup DestinationPath="\" Include="commented.out" /> -->
  <Chunk Id="1001">
    <FileGroup SourcePath=".\..\content\" DestinationPath="\data\tex\" Include="part_0_3.pak" />
    <FileGroup SourcePath=".\..\content\" DestinationPath="\data\tex\" Include="part_1_3.pak" />
    <FileGroup SourcePath=".\..\content\" DestinationPath="\data\tex\" Include="part_2_3.pak" />
    <FileGroup SourcePath=".\..\content\" DestinationPath="\data\tex\" Include="part_3_3.pak" />
  </Chunk>
  <Chunk Id="1002" Marker="Launch">
    <FileGroup SourcePath=".\" DestinationPath="\sound\" Include="*.bank" />
    <FileGroup SourcePath=".\" DestinationPath="\" Include="a &amp; b.txt" />
  </Chunk>
</Package>
"#;

    fn folder(files: &[&str]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("layout_0000_xs.xml"), LAYOUT).unwrap();
        for file in files {
            let path = dir.path().join(file);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, b"x").unwrap();
        }
        dir
    }

    const ALL: &[&str] = &[
        "game.config",
        "title.exe",
        "data/tex/part_0_3.pak",
        "data/tex/part_1_3.pak",
        "data/tex/part_2_3.pak",
        "data/tex/part_3_3.pak",
        "sound/music.bank",
        "a & b.txt",
    ];

    #[test]
    fn parses_chunks_paths_and_entities() {
        let entries = parse(LAYOUT);
        assert_eq!(entries.len(), 8);
        assert_eq!(
            entries[0],
            Entry {
                chunk: Some(1000),
                path: "Game.Config".into()
            }
        );
        assert_eq!(
            entries[2],
            Entry {
                chunk: Some(1001),
                path: "data/tex/part_0_3.pak".into()
            }
        );
        assert_eq!(entries[6].path, "sound/*.bank");
        assert_eq!(
            entries[7],
            Entry {
                chunk: Some(1002),
                path: "a & b.txt".into()
            }
        );
    }

    #[test]
    fn a_complete_folder_has_nothing_missing() {
        let dir = folder(ALL);
        let report = check(dir.path()).unwrap().unwrap();
        assert_eq!(report.listed, 8);
        assert!(report.missing.is_empty(), "{:?}", report.missing);
        assert!(report.summary(5).starts_with("all 8 files"));
    }

    #[test]
    fn names_the_missing_files_and_their_chunk() {
        let present: Vec<&str> = ALL
            .iter()
            .copied()
            .filter(|f| !f.ends_with("part_2_3.pak") && !f.ends_with("part_3_3.pak"))
            .collect();
        let dir = folder(&present);
        let report = check(dir.path()).unwrap().unwrap();
        let missing: Vec<&str> = report.missing.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(missing, ["data/tex/part_2_3.pak", "data/tex/part_3_3.pak"]);
        let summary = report.summary(1);
        assert!(summary.starts_with("2 of 8 files"), "{summary}");
        assert!(summary.contains("(chunk 1001)"), "{summary}");
        assert!(summary.contains("data/tex/part_2_3.pak, …"), "{summary}");
    }

    #[test]
    fn a_wildcard_needs_one_match_and_a_directory_is_not_a_file() {
        let mut files: Vec<&str> = ALL
            .iter()
            .copied()
            .filter(|f| !f.starts_with("sound/"))
            .collect();
        files.push("sound/readme.txt");
        let dir = folder(&files);
        std::fs::remove_file(dir.path().join("title.exe")).unwrap();
        std::fs::create_dir_all(dir.path().join("title.exe")).unwrap();
        let report = check(dir.path()).unwrap().unwrap();
        let missing: Vec<&str> = report.missing.iter().map(|e| e.path.as_str()).collect();
        assert_eq!(missing, ["title.exe", "sound/*.bank"]);
    }

    #[test]
    fn case_differences_are_ignored() {
        let upper: Vec<String> = ALL.iter().map(|f| f.to_ascii_uppercase()).collect();
        let upper: Vec<&str> = upper.iter().map(String::as_str).collect();
        let dir = folder(&upper);
        let report = check(dir.path()).unwrap().unwrap();
        assert!(report.missing.is_empty(), "{:?}", report.missing);
    }

    #[test]
    fn with_two_layouts_only_files_both_list_count() {
        // The older layout still lists a file the newer package dropped.
        let present: Vec<&str> = ALL.iter().copied().filter(|f| *f != "title.exe").collect();
        let dir = folder(&present);
        let newer = LAYOUT.replace(r#"Include="title.exe""#, r#"Include="title2.exe""#);
        std::fs::write(dir.path().join("layout_0001_xs.xml"), newer).unwrap();
        let report = check(dir.path()).unwrap().unwrap();
        assert_eq!(report.layouts.len(), 2);
        assert_eq!(report.listed, 7);
        assert!(report.missing.is_empty(), "{:?}", report.missing);
    }

    #[test]
    fn no_layout_means_no_report() {
        let dir = tempfile::tempdir().unwrap();
        assert!(check(dir.path()).unwrap().is_none());
    }

    #[test]
    fn the_switch_only_turns_off_at_zero() {
        assert!(enabled(None));
        assert!(enabled(Some("1")));
        assert!(!enabled(Some("0")));
    }

    #[test]
    fn wildcards() {
        assert!(wildcard("*.bank", "music.bank"));
        assert!(wildcard("part_?_3.pak", "part_2_3.pak"));
        assert!(!wildcard("*.bank", "music.bnk"));
        assert!(wildcard("*", ""));
    }
}
