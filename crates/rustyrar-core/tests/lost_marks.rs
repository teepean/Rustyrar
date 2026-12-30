//! Files that lost the "downloaded from the internet" mark are counted after an error or a cancel too.
//! Those that have replaced older ones stay then, and the user has to know. The way to lose a mark is
//! the only thing here that depends on the system.
#![cfg(any(windows, target_os = "macos"))]

use rustyrar_core::{
    CancelToken, ExtractOptions, ExtractTarget, ProgressTracker, RustyRarError,
    extract_archive_checked,
};
use std::fs;
use std::path::Path;
use tempfile::TempDir;

/// The mark is in a data stream of the file, which has a name of its own.
#[cfg(windows)]
mod mark {
    use std::fs;
    use std::path::{Path, PathBuf};

    fn stream(path: &Path) -> PathBuf {
        assert!(path.is_absolute());
        format!("{}:Zone.Identifier", path.display()).into()
    }

    pub fn set(path: &Path) {
        fs::write(stream(path), "[ZoneTransfer]\r\nZoneId=3\r\n").unwrap();
    }

    /// Removes the stream and not the file.
    pub fn remove(path: &Path) {
        fs::remove_file(stream(path)).unwrap();
    }

    pub fn is_on(path: &Path) -> bool {
        fs::read_to_string(stream(path)).is_ok_and(|text| text.contains("ZoneId=3"))
    }
}

#[cfg(target_os = "macos")]
mod mark {
    use std::path::Path;

    const NAME: &str = "com.apple.quarantine";

    pub fn set(path: &Path) {
        xattr::set(path, NAME, b"0083;00000000;Test;").unwrap();
    }

    pub fn remove(path: &Path) {
        xattr::remove(path, NAME).unwrap();
    }

    pub fn is_on(path: &Path) -> bool {
        xattr::get(path, NAME).unwrap().is_some()
    }
}

/// A marked TAR with three programs. With `is_cut`, it ends in the last one.
fn archive(path: &Path, is_cut: bool) {
    let mut tar = tar::Builder::new(Vec::new());
    for name in ["first.exe", "new.exe", "last.exe"] {
        let mut header = tar::Header::new_gnu();
        header.set_size(4);
        header.set_mode(0o644);
        tar.append_data(&mut header, name, &b"data"[..]).unwrap();
    }
    let mut data = tar.into_inner().unwrap();
    if is_cut {
        // Each one has a block of 512 bytes for its details, and one for its data.
        data.truncate(5 * 512 + 2);
    }
    fs::write(path, data).unwrap();
    mark::set(path);
}

#[test]
fn unmarked_files_are_reported_after_an_error_or_a_cancel() {
    // In the last case nothing takes the marks away.
    for (case, is_lost) in [("error", true), ("cancel", true), ("marked", false)] {
        let tmp = TempDir::new().unwrap();
        let path = tmp.path().join("a.tar");
        archive(&path, case != "cancel");
        let dest = tmp.path().join("dest");
        fs::create_dir(&dest).unwrap();
        for name in ["first.exe", "last.exe"] {
            fs::write(dest.join(name), "old").unwrap();
        }

        let cancel = CancelToken::new();
        // Asked when the new file is complete and marked, but does not have its name yet.
        let may_replace = |path: &Path| {
            if case == "cancel" && path.ends_with("last.exe") {
                cancel.cancel();
            }
            if is_lost {
                for file in fs::read_dir(&dest).unwrap().flatten() {
                    if file.file_name().to_string_lossy().starts_with(".rustyrar-") {
                        mark::remove(&file.path());
                    }
                }
            }
            true
        };
        let options = ExtractOptions {
            archive_path: path.clone(),
            target: ExtractTarget::Custom(dest.clone()),
            password: None,
            selected_entries: Vec::new(),
            overwrite: true,
            name_encoding: Default::default(),
        };
        let tracker = ProgressTracker::noop("extract");
        let result =
            extract_archive_checked(&options, 1, &tracker, &cancel, None, Some(&may_replace));

        let is_cancelled = matches!(result, Err(RustyRarError::Cancelled));
        assert!(
            result.is_err() && is_cancelled == (case == "cancel"),
            "{case}: {result:?}"
        );
        // The one that is replaced stays, and has its mark or is counted. The new one is removed.
        let first = dest.join("first.exe");
        assert_eq!(fs::read(&first).unwrap(), b"data", "{case}");
        assert_eq!(mark::is_on(&first), !is_lost, "{case}");
        assert_eq!(fs::read(dest.join("last.exe")).unwrap(), b"old", "{case}");
        assert_eq!(fs::read_dir(&dest).unwrap().count(), 2, "{case}");
        assert_eq!(tracker.unmarked_files(), u64::from(is_lost), "{case}");
    }
}
