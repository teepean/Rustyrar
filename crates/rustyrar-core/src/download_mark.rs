//! The "downloaded from the internet" mark, which an archive passes on to what is made from it.
//!
//! - Windows keeps it (Mark of the Web) in an alternate data stream named `Zone.Identifier`.
//!   SmartScreen and Office Protected View depend on it, so a file that loses it opens without the
//!   warning.
//! - macOS keeps it in the attribute `com.apple.quarantine`. Gatekeeper warns before it runs a
//!   downloaded app.
//!
//! Other systems have none. `Extractor` puts it on every file before that gets its name.

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};

use tempfile::NamedTempFile;

#[cfg(target_os = "macos")]
const QUARANTINE: &str = "com.apple.quarantine";

/// What is reported when it is lost.
pub(crate) const LOST: &str = "the \"downloaded from the internet\" mark could not be kept";

/// Put the mark of an archive with these volumes on a new file. False if that is not possible.
pub(crate) fn pass_on(volumes: &[PathBuf], file: &NamedTempFile) -> bool {
    match DownloadMark::of_archive(volumes) {
        Ok(Some(mark)) => mark.set_on(file.as_file(), file.path()).is_ok(),
        Ok(None) => true,
        Err(_) => false,
    }
}

/// The mark of an archive.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct DownloadMark {
    /// On Windows the zone as one byte, on macOS the value of the attribute.
    value: Vec<u8>,
}

impl DownloadMark {
    #[cfg_attr(not(any(windows, target_os = "macos")), allow(dead_code))]
    pub fn new(value: Vec<u8>) -> Self {
        Self { value }
    }

    /// The mark of an archive with these volumes, of which one is enough. The error means that there
    /// may be one that cannot be read.
    pub fn of_archive(volumes: &[PathBuf]) -> io::Result<Option<Self>> {
        let mut unread = None;
        let mut found: Vec<Vec<u8>> = Vec::new();
        for path in volumes {
            match read(path) {
                Ok(value) => found.extend(value),
                Err(e) => unread = Some(e),
            }
        }
        // Zone 4 is stricter than 3. On macOS, the first volume counts.
        let value = if cfg!(windows) {
            found.into_iter().max()
        } else {
            found.into_iter().next()
        };
        match (value, unread) {
            (Some(value), _) => Ok(Some(Self::new(value))),
            (None, Some(e)) => Err(e),
            (None, None) => Ok(None),
        }
    }

    /// Put the mark on an open file, which is at `path`. FAT and some network drives cannot store
    /// it. That is no reason to refuse the file, but the user must know.
    pub fn set_on(&self, file: &File, path: &Path) -> io::Result<()> {
        write(file, path, &self.value)
    }

    /// Whether the file has exactly this mark. An error does not say that it is gone.
    pub fn is_on(&self, path: &Path) -> io::Result<bool> {
        Ok(read_own(path)?.as_ref() == Some(&self.value))
    }

    /// Mark a folder. Windows does not mark them. Never follows a link.
    #[cfg(target_os = "macos")]
    pub fn set_on_dir(&self, path: &Path) -> io::Result<()> {
        xattr::set(path, QUARANTINE, &self.value)
    }

    #[cfg(not(target_os = "macos"))]
    pub fn set_on_dir(&self, _path: &Path) -> io::Result<()> {
        Ok(())
    }
}

/// The mark of the file that `path` leads to.
#[cfg(target_os = "macos")]
fn read(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match xattr::get_deref(path, QUARANTINE) {
        // A disk that cannot have the mark.
        Err(e) if e.raw_os_error() == Some(libc::ENOTSUP) => Ok(None),
        result => result,
    }
}

/// Like `read`, but does not follow a link.
#[cfg(target_os = "macos")]
fn read_own(path: &Path) -> io::Result<Option<Vec<u8>>> {
    match xattr::get(path, QUARANTINE) {
        Err(e) if e.kind() != io::ErrorKind::PermissionDenied => Ok(None),
        result => result,
    }
}

#[cfg(target_os = "macos")]
fn write(file: &File, _path: &Path, value: &[u8]) -> io::Result<()> {
    xattr::FileExt::set_xattr(file, QUARANTINE, value)
}

/// Internet (3) and restricted (4) are the zones that Windows warns about.
#[cfg(any(windows, test))]
fn parse_zone(stream: &[u8]) -> Option<u8> {
    let text = String::from_utf8_lossy(stream);
    let id = text.lines().find_map(|line| {
        let (key, value) = line.split_once('=')?;
        key.trim()
            .eq_ignore_ascii_case("ZoneId")
            .then(|| value.trim().parse::<u8>().ok())?
    });
    match id {
        Some(0..=2) => None,
        Some(4) => Some(4),
        // The stream is there but not readable: keep the warning.
        _ => Some(3),
    }
}

#[cfg(windows)]
fn stream_path(path: &Path) -> io::Result<PathBuf> {
    // An absolute path, because "a:Zone.Identifier" would mean drive A.
    let mut name = std::path::absolute(path)?.into_os_string();
    name.push(":Zone.Identifier");
    Ok(name.into())
}

#[cfg(windows)]
fn read(path: &Path) -> io::Result<Option<Vec<u8>>> {
    use std::io::Read;
    /// The stream is there, but may not be read, or another program has it open: keep the warning.
    const LOCKED: [Option<i32>; 2] = [Some(5), Some(32)];

    let mut stream = Vec::new();
    match File::open(stream_path(path)?) {
        Ok(file) => file.take(64 * 1024).read_to_end(&mut stream)?,
        Err(e) if LOCKED.contains(&e.raw_os_error()) => return Ok(Some(vec![3])),
        // Not marked, or on a drive without streams.
        Err(_) => return Ok(None),
    };
    Ok(parse_zone(&stream).map(|zone| vec![zone]))
}

#[cfg(windows)]
fn read_own(path: &Path) -> io::Result<Option<Vec<u8>>> {
    read(path)
}

/// Only the zone is written. The download address in the original mark can be private.
#[cfg(windows)]
fn write(_file: &File, path: &Path, value: &[u8]) -> io::Result<()> {
    let zone = value.first().copied().unwrap_or(3);
    std::fs::write(
        stream_path(path)?,
        format!("[ZoneTransfer]\r\nZoneId={zone}\r\n"),
    )
}

#[cfg(not(any(windows, target_os = "macos")))]
fn read(_path: &Path) -> io::Result<Option<Vec<u8>>> {
    Ok(None)
}

#[cfg(not(any(windows, target_os = "macos")))]
fn read_own(path: &Path) -> io::Result<Option<Vec<u8>>> {
    read(path)
}

#[cfg(not(any(windows, target_os = "macos")))]
fn write(_file: &File, _path: &Path, _value: &[u8]) -> io::Result<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_untrusted_zones_are_passed_on() {
        assert_eq!(
            parse_zone(b"[ZoneTransfer]\r\nZoneId=3\r\nHostUrl=https://a.test/?q=1\r\n"),
            Some(3)
        );
        assert_eq!(parse_zone(b"[ZoneTransfer]\nzoneid = 4\n"), Some(4));
        assert_eq!(parse_zone(b"[ZoneTransfer]\r\nZoneId=0\r\n"), None);
        assert_eq!(parse_zone(b"[ZoneTransfer]\r\nZoneId=2\r\n"), None);
        assert_eq!(parse_zone(b"damaged"), Some(3));
        assert_eq!(parse_zone(b"[ZoneTransfer]\r\nZoneId=x\r\n"), Some(3));
    }

    #[cfg(windows)]
    #[test]
    fn the_strictest_zone_of_all_volumes_counts() {
        let dir = tempfile::tempdir().unwrap();
        let paths = [None, Some(3), Some(4), Some(0)].map(|zone| {
            let path = dir.path().join(format!("{zone:?}"));
            std::fs::write(&path, "volume").unwrap();
            if let Some(zone) = zone {
                std::fs::write(stream_path(&path).unwrap(), format!("ZoneId={zone}")).unwrap();
            }
            path
        });
        let mark = DownloadMark::of_archive(&paths).unwrap().unwrap();
        assert_eq!(mark, DownloadMark::new(vec![4]));
        assert_eq!(DownloadMark::of_archive(&paths[..1]).unwrap(), None);

        let path = dir.path().join("new");
        let file = File::create(&path).unwrap();
        assert!(!mark.is_on(&path).unwrap());
        mark.set_on(&file, &path).unwrap();
        assert!(mark.is_on(&path).unwrap());
    }

    /// Another program that has the stream open keeps it from being read.
    #[cfg(windows)]
    #[test]
    fn a_mark_that_cannot_be_read_counts() {
        use std::os::windows::fs::OpenOptionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.zip");
        std::fs::write(&path, "archive").unwrap();
        let stream = stream_path(&path).unwrap();
        std::fs::write(&stream, "ZoneId=0").unwrap();
        let open = std::fs::OpenOptions::new()
            .read(true)
            .share_mode(0)
            .open(&stream)
            .unwrap();
        let mark = DownloadMark::of_archive(std::slice::from_ref(&path)).unwrap();
        assert_eq!(mark, Some(DownloadMark::new(vec![3])));
        drop(open);
        assert_eq!(DownloadMark::of_archive(&[path]).unwrap(), None);
    }
}
