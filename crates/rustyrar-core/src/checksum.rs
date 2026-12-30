//! Checksums of files on the disk, as in the "CRC SHA" menu of 7-Zip.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use md5::Md5;
use serde::{Deserialize, Serialize};
use sha1::Sha1;
use sha2::{Digest, Sha256, Sha512};
use walkdir::WalkDir;

use crate::RustyRarError;
use crate::formats::{InputFile, input_error, not_a_regular_file};
use crate::progress::{CancelToken, ProgressTracker};

/// How much is read at once. Cancel and pause are looked at in between.
const BLOCK: usize = 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChecksumKind {
    Crc32,
    Md5,
    Sha1,
    Sha256,
    Sha512,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileChecksums {
    pub path: PathBuf,
    pub size: u64,
    /// In lowercase, except CRC-32, which 7-Zip shows in uppercase.
    pub values: Vec<(ChecksumKind, String)>,
}

/// Calculate checksums of files, and of all files in folders. Each file is read once.
///
/// The files come in the order of `paths`, those of a folder sorted by path, and the values in the
/// order of `kinds`. A file that is chosen twice is listed once, at its first place.
///
/// Links, pipes, sockets and devices in folders are left out, and the result does not say so. If
/// one is in `paths` itself, it is an error, except for a link that leads to a file.
pub fn checksum_files(
    paths: &[PathBuf],
    kinds: &[ChecksumKind],
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<Vec<FileChecksums>, RustyRarError> {
    let (files, total_bytes) = find_files(paths, cancel)?;
    tracker.set_totals(files.len() as u64, total_bytes);
    let mut buf = vec![0; BLOCK];
    let mut results = Vec::with_capacity(files.len());
    for path in files {
        cancel.check()?;
        tracker.set_current_file(path.to_string_lossy());
        results.push(checksum_file(path, kinds, &mut buf, tracker, cancel)?);
        tracker.inc_files(1);
    }
    tracker.finish();
    Ok(results)
}

/// The files to read, and their size together.
fn find_files(
    paths: &[PathBuf],
    cancel: &CancelToken,
) -> Result<(Vec<PathBuf>, u64), RustyRarError> {
    let mut files = Vec::new();
    let mut total_bytes = 0u64;
    // By the path with all links resolved, so that two hard links stay two files.
    let mut seen = HashSet::new();
    let mut add = |path: &Path, real: PathBuf, size: u64| {
        if seen.insert(real) {
            files.push(path.to_path_buf());
            total_bytes = total_bytes.saturating_add(size);
        }
    };
    for path in paths {
        cancel.check()?;
        let failed = |e| input_error(path, e);
        let meta = fs::metadata(path).map_err(failed)?;
        if meta.is_file() {
            add(path, fs::canonicalize(path).map_err(failed)?, meta.len());
            continue;
        }
        if !meta.is_dir() {
            return Err(not_a_regular_file(path));
        }
        // With a slash at the end, the system would follow the link.
        let without_slash = path.components().as_path();
        if fs::symlink_metadata(without_slash)
            .map_err(failed)?
            .is_symlink()
        {
            return Err(RustyRarError::InvalidInput(format!(
                "'{}' is a link to a folder, and only links to files are followed",
                path.display()
            )));
        }
        // No link is followed below it, so this is enough to resolve every path there.
        let root = fs::canonicalize(path).map_err(failed)?;
        for entry in WalkDir::new(path).follow_links(false).sort_by_file_name() {
            cancel.check()?;
            let unreadable = |e: walkdir::Error| {
                let path = e.path().unwrap_or(path).to_path_buf();
                input_error(
                    &path,
                    e.into_io_error().unwrap_or(io::ErrorKind::Other.into()),
                )
            };
            let entry = entry.map_err(unreadable)?;
            if entry.file_type().is_file() {
                let size = entry.metadata().map_err(unreadable)?.len();
                let inside = entry.path().strip_prefix(path).unwrap_or(entry.path());
                add(entry.path(), root.join(inside), size);
            }
        }
    }
    Ok((files, total_bytes))
}

fn checksum_file(
    path: PathBuf,
    kinds: &[ChecksumKind],
    buf: &mut [u8],
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<FileChecksums, RustyRarError> {
    let mut input = InputFile::open(&path)?;
    let mut hashers: Vec<Hasher> = kinds.iter().map(|kind| Hasher::new(*kind)).collect();
    loop {
        cancel.check()?;
        let len = match input.read(buf) {
            Ok(0) => break,
            Ok(len) => len,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            // It names the file, also if that became shorter.
            Err(e) => return Err(e.into()),
        };
        for hasher in &mut hashers {
            hasher.update(&buf[..len]);
        }
        tracker.inc_bytes(len as u64);
    }
    let size = input.size();
    if input.metadata()?.len() != size {
        let error = io::Error::other("its size changed while it was being read");
        return Err(input_error(&path, error).into());
    }
    let values = kinds
        .iter()
        .copied()
        .zip(hashers.into_iter().map(Hasher::finish))
        .collect();
    Ok(FileChecksums { path, size, values })
}

enum Hasher {
    Crc32(crc32fast::Hasher),
    Md5(Md5),
    Sha1(Sha1),
    Sha256(Sha256),
    Sha512(Sha512),
}

impl Hasher {
    fn new(kind: ChecksumKind) -> Self {
        match kind {
            ChecksumKind::Crc32 => Self::Crc32(crc32fast::Hasher::new()),
            ChecksumKind::Md5 => Self::Md5(Md5::new()),
            ChecksumKind::Sha1 => Self::Sha1(Sha1::new()),
            ChecksumKind::Sha256 => Self::Sha256(Sha256::new()),
            ChecksumKind::Sha512 => Self::Sha512(Sha512::new()),
        }
    }

    fn update(&mut self, data: &[u8]) {
        match self {
            Self::Crc32(hasher) => hasher.update(data),
            Self::Md5(hasher) => hasher.update(data),
            Self::Sha1(hasher) => hasher.update(data),
            Self::Sha256(hasher) => hasher.update(data),
            Self::Sha512(hasher) => hasher.update(data),
        }
    }

    fn finish(self) -> String {
        match self {
            Self::Crc32(hasher) => format!("{:08X}", hasher.finalize()),
            Self::Md5(hasher) => hex(&hasher.finalize()),
            Self::Sha1(hasher) => hex(&hasher.finalize()),
            Self::Sha256(hasher) => hex(&hasher.finalize()),
            Self::Sha512(hasher) => hex(&hasher.finalize()),
        }
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}
