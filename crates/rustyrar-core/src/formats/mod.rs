pub mod rar_fmt;
pub mod sevenz_fmt;
pub mod tar_fmt;
pub mod zip_fmt;
pub mod zstd_fmt;

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};
use walkdir::WalkDir;

use crate::extract_out::Extractor;
use crate::model::{ArchiveEntry, ArchiveFormat, ArchiveListing};
use crate::security::normalize_archive_entry_path;
use crate::volume::VolumeSet;
use crate::RustyRarError;

/// Source item collected from disk for archiving.
#[derive(Debug, Clone)]
pub struct InputItem {
    pub disk_path: PathBuf,
    pub archive_path: String,
    pub kind: ItemKind,
    /// The Unix file type and permissions, without the set-ID and sticky bits.
    pub mode: Option<u32>,
    pub modified: Option<SystemTime>,
    pub size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ItemKind {
    File,
    Dir,
    /// A symbolic link with its target. Only on Unix, other systems pack what it points to.
    Symlink(PathBuf),
}

impl InputItem {
    pub fn is_dir(&self) -> bool {
        self.kind == ItemKind::Dir
    }

    /// `meta` must not follow a link, on Unix.
    fn new(
        disk_path: &Path,
        archive_path: String,
        meta: &fs::Metadata,
    ) -> Result<Self, RustyRarError> {
        let kind = if meta.is_dir() {
            ItemKind::Dir
        } else if cfg!(unix) && meta.is_symlink() {
            let target = fs::read_link(disk_path).map_err(|e| input_error(disk_path, e))?;
            ItemKind::Symlink(target)
        } else {
            ItemKind::File
        };
        #[cfg(unix)]
        let mode = Some(std::os::unix::fs::MetadataExt::mode(meta) & 0o170_777);
        #[cfg(not(unix))]
        let mode = None;
        Ok(Self {
            disk_path: disk_path.to_path_buf(),
            archive_path,
            size: if kind == ItemKind::File { meta.len() } else { 0 },
            kind,
            mode,
            modified: meta.modified().ok(),
        })
    }
}

/// An error about an input, with its name.
pub(crate) fn input_error(path: &Path, error: io::Error) -> io::Error {
    let message = format!("cannot read '{}': {error}", path.display());
    io::Error::new(error.kind(), message)
}

/// Names the input file in the errors of reading it.
pub(crate) struct InputReader<'a, R> {
    inner: R,
    path: &'a Path,
}

impl<'a, R> InputReader<'a, R> {
    pub fn new(inner: R, path: &'a Path) -> Self {
        Self { inner, path }
    }
}

impl<R: Read> Read for InputReader<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.inner.read(buf).map_err(|e| input_error(self.path, e))
    }
}

pub(crate) fn open_input(path: &Path) -> io::Result<InputReader<'_, File>> {
    let file = File::open(path).map_err(|e| input_error(path, e))?;
    Ok(InputReader::new(file, path))
}

/// Seconds since 1970. Earlier dates become 1970.
pub(crate) fn unix_seconds(time: SystemTime) -> u64 {
    time.duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Recursively scan input paths with `walkdir` into clean relative archive entries.
///
/// Links are not followed, also when one is an input itself.
///
/// An older archive at `output_path` is skipped when it is inside one of the input folders, so it
/// is not packed into the archive that replaces it.
pub fn collect_input_items(
    inputs: &[PathBuf],
    output_path: &Path,
) -> Result<(Vec<InputItem>, u64), RustyRarError> {
    if inputs.is_empty() {
        return Err(RustyRarError::InvalidInput(
            "at least one input file or folder is required".to_owned(),
        ));
    }

    let old_archive = fs::canonicalize(output_path).ok();
    let mut items = Vec::new();
    let mut seen = HashSet::new();
    let mut total_bytes = 0u64;

    for raw_input in inputs {
        let meta = if cfg!(unix) {
            fs::symlink_metadata(raw_input)
        } else {
            fs::metadata(raw_input)
        };
        let meta = meta.map_err(|e| match e.kind() {
            io::ErrorKind::NotFound => RustyRarError::InvalidInput(format!(
                "input path does not exist: {}",
                raw_input.display()
            )),
            _ => input_error(raw_input, e).into(),
        })?;

        let base_parent = raw_input.parent().unwrap_or_else(|| Path::new(""));
        if !meta.is_dir() {
            let file_name = raw_input
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(|| RustyRarError::InvalidInput("invalid input filename".to_owned()))?;
            let archive_path = normalize_archive_entry_path(file_name)?;
            if seen.insert(archive_path.clone()) {
                let item = InputItem::new(raw_input, archive_path, &meta)?;
                total_bytes = total_bytes.saturating_add(item.size);
                items.push(item);
            }
            continue;
        }

        // Directory: walk recursively including the root folder name.
        let walk = WalkDir::new(raw_input)
            .follow_links(false)
            .into_iter()
            // The files the Finder leaves in folders, unless one is an input itself.
            .filter_entry(|e| !cfg!(unix) || e.depth() == 0 || e.file_name() != ".DS_Store");
        for entry_res in walk {
            let entry = entry_res.map_err(|e| RustyRarError::Io(e.into()))?;
            // The name is compared first because resolving the path of every file is slow.
            if let Some(old) = &old_archive
                && old.file_name() == Some(entry.file_name())
                && entry.file_type().is_file()
                && fs::canonicalize(entry.path()).is_ok_and(|p| p == *old)
            {
                continue;
            }
            let rel = entry
                .path()
                .strip_prefix(base_parent)
                .unwrap_or(entry.path());
            let rel_str = rel.to_string_lossy().replace('\\', "/");
            let archive_path = normalize_archive_entry_path(&rel_str)?;
            if archive_path.is_empty() {
                continue;
            }
            if !seen.insert(archive_path.clone()) {
                continue;
            }
            let meta = entry.metadata().map_err(|e| RustyRarError::Io(e.into()))?;
            let item = InputItem::new(entry.path(), archive_path, &meta)?;
            total_bytes = total_bytes.saturating_add(item.size);
            items.push(item);
        }
    }

    Ok((items, total_bytes))
}

/// Build an `ArchiveEntry` cleanly from normalized metadata.
pub fn make_entry(
    raw_path: &str,
    is_dir: bool,
    size: u64,
    compressed_size: Option<u64>,
    modified: Option<String>,
    encrypted: bool,
    method: Option<String>,
    crc32: Option<u32>,
) -> Result<ArchiveEntry, RustyRarError> {
    let norm = normalize_archive_entry_path(raw_path)?;
    let (parent, name) = split_parent_name(&norm);
    let ratio = match (is_dir, size, compressed_size) {
        (false, s, Some(c)) if s > 0 => {
            let pct = (1.0 - (c as f64 / s as f64)) * 100.0;
            Some((pct * 10.0).round() / 10.0)
        }
        (false, 0, Some(0)) => Some(0.0),
        _ => None,
    };

    Ok(ArchiveEntry {
        path: norm,
        name,
        parent,
        is_dir,
        size,
        compressed_size,
        ratio,
        modified,
        encrypted,
        method,
        crc32,
    })
}

pub fn split_parent_name(path: &str) -> (String, String) {
    match path.rsplit_once('/') {
        Some((parent, name)) => (parent.to_owned(), name.to_owned()),
        None => (String::new(), path.to_owned()),
    }
}

pub fn build_listing(
    archive_path: &Path,
    format: ArchiveFormat,
    entries: Vec<ArchiveEntry>,
) -> Result<ArchiveListing, RustyRarError> {
    let vol_set = crate::volume::resolve_volume_set(archive_path)?;
    build_listing_from_volumes(&vol_set, format, entries)
}

pub fn build_listing_from_volumes(
    vol_set: &VolumeSet,
    format: ArchiveFormat,
    entries: Vec<ArchiveEntry>,
) -> Result<ArchiveListing, RustyRarError> {
    let archive_size = vol_set.total_size;
    let volume_count = vol_set.volume_count();
    let mut total_uncompressed = 0u64;
    let mut total_compressed = 0u64;
    let mut folder_count = 0usize;
    let mut has_encrypted_entries = false;

    for e in &entries {
        if e.is_dir {
            folder_count += 1;
        } else {
            total_uncompressed = total_uncompressed.saturating_add(e.size);
            total_compressed = total_compressed.saturating_add(e.compressed_size.unwrap_or(0));
        }
        if e.encrypted {
            has_encrypted_entries = true;
        }
    }

    if total_compressed == 0 && !entries.is_empty() {
        total_compressed = archive_size;
    }

    let entry_count = entries.len().saturating_sub(folder_count);
    let format_label = if volume_count > 1 {
        format!("{} • {} vol", format.label(), volume_count)
    } else {
        format.label().to_owned()
    };

    Ok(ArchiveListing {
        archive_path: vol_set.first_volume.clone(),
        format,
        format_label,
        archive_size,
        volume_count,
        total_uncompressed,
        total_compressed,
        entry_count,
        folder_count,
        has_encrypted_entries,
        entries,
    })
}

/// Check if an entry path matches any selected entry or folder prefix.
pub fn matches_selection(entry_path: &str, selected: &[String]) -> bool {
    if selected.is_empty() {
        return true;
    }
    selected.iter().any(|sel| {
        let sel_trim = sel.trim_end_matches('/');
        entry_path == sel_trim || entry_path.starts_with(&format!("{sel_trim}/"))
    })
}

pub fn format_unix_timestamp(secs: u64) -> Option<String> {
    chrono::DateTime::from_timestamp(secs as i64, 0)
        .map(|dt| dt.format("%Y-%m-%d %H:%M:%S").to_string())
}

/// Reads the data of an entry and fails if it ends before `left` bytes. Some libraries take an
/// archive that is cut off for the end of the entry.
pub(crate) struct WholeEntry<R> {
    inner: R,
    left: u64,
}

impl<R> WholeEntry<R> {
    pub fn new(inner: R, size: u64) -> Self {
        Self { inner, left: size }
    }
}

impl<R: Read> Read for WholeEntry<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n == 0 && !buf.is_empty() && self.left > 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        self.left = self.left.saturating_sub(n as u64);
        Ok(n)
    }
}

/// Whether to make a link of an entry with this Unix mode. ZIP and 7Z store the target of a link
/// as its content, and other systems get that content as a file.
pub(crate) fn is_symlink_mode(mode: Option<u32>) -> bool {
    cfg!(unix) && mode.is_some_and(|m| m & 0o170000 == 0o120000)
}

/// The content of a symbolic link entry: its target. `None` if it cannot be one.
pub(crate) fn read_link_target(mut reader: impl Read) -> io::Result<Option<String>> {
    // Longer than any system allows.
    const MAX_LEN: u64 = 64 * 1024;
    let mut target = Vec::new();
    reader.by_ref().take(MAX_LEN + 1).read_to_end(&mut target)?;
    if target.len() as u64 > MAX_LEN {
        return Ok(None);
    }
    Ok(String::from_utf8(target).ok())
}

/// Add a symbolic link with the result of `read_link_target`.
pub(crate) fn add_symlink(
    ex: &Extractor<'_>,
    raw: &str,
    target: Option<String>,
) -> Result<(), RustyRarError> {
    match target {
        Some(target) => ex.symlink(raw, &target),
        None => ex.skip(raw, "its link target is not a valid path"),
    }
}

/// 7Z and RAR count time in steps of 100 ns since 1601.
pub(crate) fn from_windows_time(ticks: u64) -> Option<SystemTime> {
    const UNIX_EPOCH_SECS: u64 = 11_644_473_600;
    let since_1601 = Duration::new(ticks / 10_000_000, (ticks % 10_000_000) as u32 * 100);
    SystemTime::UNIX_EPOCH
        .checked_sub(Duration::from_secs(UNIX_EPOCH_SECS))?
        .checked_add(since_1601)
}
