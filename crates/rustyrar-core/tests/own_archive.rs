//! An extraction never replaces the archive that it reads, or one of its volumes, whoever allows it.

use rustyrar_core::{
    ArchiveFormat, CancelToken, CompressionLevel, ConflictChoice, ConflictHandler, CreateOptions,
    ExtractOptions, ExtractTarget, OperationSummary, ProgressTracker, ReplaceCheck, create_archive,
    extract_archive_checked, test_archive,
};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

const NEW: &[u8] = b"from the archive";

fn tar_of(entries: &[(&str, tar::EntryType, &str)]) -> Vec<u8> {
    let mut tar = tar::Builder::new(Vec::new());
    for (name, kind, target) in entries {
        let mut header = tar::Header::new_gnu();
        header.set_entry_type(*kind);
        header.set_mode(0o644);
        if *kind == tar::EntryType::Regular {
            header.set_size(NEW.len() as u64);
            tar.append_data(&mut header, name, NEW).unwrap();
        } else {
            header.set_size(0);
            tar.append_link(&mut header, name, target).unwrap();
        }
    }
    tar.into_inner().unwrap()
}

fn file(name: &str) -> (&str, tar::EntryType, &'static str) {
    (name, tar::EntryType::Regular, "")
}

fn zip_of(names: &[&str]) -> Vec<u8> {
    let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for name in names {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(NEW).unwrap();
    }
    zip.finish().unwrap().into_inner()
}

fn extract(
    archive: &Path,
    ask: Option<ConflictHandler<'_>>,
    check: Option<ReplaceCheck<'_>>,
) -> OperationSummary {
    let opts = ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Here,
        password: None,
        selected_entries: Vec::new(),
        overwrite: true,
        name_encoding: Default::default(),
    };
    let (tracker, cancel) = (ProgressTracker::noop("extract"), CancelToken::new());
    extract_archive_checked(&opts, 2, &tracker, &cancel, ask, check).unwrap()
}

/// `(path, reason)` of everything that is reported.
fn told(summary: &OperationSummary) -> Vec<(&str, &str)> {
    summary
        .skipped
        .iter()
        .map(|s| (s.path.as_str(), s.reason.as_str()))
        .collect()
}

fn assert_numbered(summary: &OperationSummary, entry: &str, now: &str) {
    let told = told(summary);
    let is_told = |(path, reason): &(&str, &str)| {
        *path == entry && reason.contains(&format!("'{now}'")) && reason.contains("archive")
    };
    assert!(told.iter().any(is_told), "'{entry}' as '{now}': {told:?}");
}

/// Whoever is asked says that everything may be replaced.
fn for_every_caller(test: impl Fn(Option<ConflictHandler<'_>>, Option<ReplaceCheck<'_>>)) {
    let replace = |_: &Path| ConflictChoice::Replace;
    let allow = |_: &Path| true;
    test(None, None);
    test(None, Some(&allow));
    test(Some(&replace), None);
    test(Some(&replace), Some(&allow));
}

#[test]
fn a_file_with_the_name_of_the_archive_gets_a_number() {
    for (name, bytes) in [
        ("self.zip", zip_of(&["self.zip", "other"])),
        ("self.tar", tar_of(&[file("self.tar"), file("other")])),
    ] {
        for_every_caller(|ask, check| {
            let tmp = TempDir::new().unwrap();
            let archive = tmp.path().join(name);
            fs::write(&archive, &bytes).unwrap();
            fs::write(tmp.path().join("other"), "old").unwrap();
            let summary = extract(&archive, ask, check);
            assert_eq!(fs::read(&archive).unwrap(), bytes, "{name}");
            let number = name.replace('.', " 2.");
            assert_eq!(fs::read(tmp.path().join(&number)).unwrap(), NEW);
            assert_numbered(&summary, name, &number);
            // Everything else is replaced as before.
            assert_eq!(fs::read(tmp.path().join("other")).unwrap(), NEW);
            assert_eq!(summary.skipped.len(), 1, "{:?}", summary.skipped);
        });
    }
}

/// Also when the extraction is started from another volume.
#[test]
fn no_volume_is_replaced() {
    for_every_caller(|ask, check| {
        let tmp = TempDir::new().unwrap();
        let src = tmp.path().join("src");
        fs::create_dir(&src).unwrap();
        for name in ["sp.tar.001", "sp.tar.002", "sp.tar.003"] {
            fs::write(src.join(name), vec![7; 4000]).unwrap();
        }
        let volumes: Vec<PathBuf> = (1..=4)
            .map(|number| tmp.path().join(format!("sp.tar.00{number}")))
            .collect();
        let opts = CreateOptions {
            inputs: ["001", "002", "003"]
                .map(|end| src.join(format!("sp.tar.{end}")))
                .to_vec(),
            output_path: tmp.path().join("sp.tar"),
            format: ArchiveFormat::Tar,
            level: CompressionLevel::Store,
            volume_size: Some(4096),
            ..CreateOptions::default()
        };
        let (tracker, cancel) = (ProgressTracker::noop("create"), CancelToken::new());
        create_archive(&opts, &tracker, &cancel).unwrap();
        let before: Vec<_> = volumes.iter().map(|path| fs::read(path).unwrap()).collect();
        let summary = extract(&volumes[1], ask, check);
        let after: Vec<_> = volumes.iter().map(|path| fs::read(path).unwrap()).collect();
        assert!(before == after);
        for number in 1..=3 {
            let now = format!("sp.tar 2.00{number}");
            assert_eq!(fs::read(tmp.path().join(&now)).unwrap(), vec![7; 4000]);
            assert_numbered(&summary, &format!("sp.tar.00{number}"), &now);
        }
        assert!(
            test_archive(&volumes[0], None, &tracker, &cancel)
                .unwrap()
                .ok
        );
    });
}

/// A user who wants to skip the entry still can.
#[test]
fn the_entry_can_be_skipped() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("self.zip");
    let bytes = zip_of(&["self.zip"]);
    fs::write(&archive, &bytes).unwrap();
    let summary = extract(&archive, Some(&|_| ConflictChoice::Skip), None);
    assert_eq!(
        told(&summary),
        [("self.zip", "a file with this name already exists")]
    );
    assert_eq!(fs::read(&archive).unwrap(), bytes);
    assert_eq!(fs::read_dir(tmp.path()).unwrap().count(), 1);
}

#[cfg(target_os = "macos")]
#[test]
fn another_case_of_the_name_is_the_same_file() {
    for_every_caller(|ask, check| {
        let tmp = TempDir::new().unwrap();
        let archive = tmp.path().join("Self.zip");
        let bytes = zip_of(&["sELF.ZIP"]);
        fs::write(&archive, &bytes).unwrap();
        let summary = extract(&archive, ask, check);
        assert_eq!(fs::read(&archive).unwrap(), bytes);
        assert_numbered(&summary, "sELF.ZIP", "sELF 2.ZIP");
    });
}

#[cfg(unix)]
mod unix {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn a_link_does_not_replace_the_archive() {
        use tar::EntryType::{Link, Symlink};
        for kind in [Link, Symlink] {
            for_every_caller(|ask, check| {
                let tmp = TempDir::new().unwrap();
                let archive = tmp.path().join("self.tar");
                let bytes = tar_of(&[file("a"), ("self.tar", kind, "a")]);
                fs::write(&archive, &bytes).unwrap();
                let summary = extract(&archive, ask, check);
                assert_eq!(fs::read(&archive).unwrap(), bytes);
                assert_eq!(fs::read(tmp.path().join("self 2.tar")).unwrap(), NEW);
                assert_numbered(&summary, "self.tar", "self 2.tar");
            });
        }
    }

    /// Where a file is only known by its path, another name of it is another file. The archive itself
    /// stays then too.
    #[cfg(not(path_ids))]
    #[test]
    fn another_hard_link_of_the_archive_stays() {
        for_every_caller(|ask, check| {
            let tmp = TempDir::new().unwrap();
            let archive = tmp.path().join("self.zip");
            fs::write(&archive, zip_of(&["other"])).unwrap();
            fs::hard_link(&archive, tmp.path().join("other")).unwrap();
            let summary = extract(&archive, ask, check);
            assert_eq!(
                fs::read(tmp.path().join("other")).unwrap(),
                fs::read(&archive).unwrap()
            );
            assert_eq!(fs::read(tmp.path().join("other 2")).unwrap(), NEW);
            assert_numbered(&summary, "other", "other 2");
        });
    }

    /// Neither the links, which the user has opened, nor the file.
    #[test]
    fn an_archive_behind_links_stays_with_them() {
        for_every_caller(|ask, check| {
            let tmp = TempDir::new().unwrap();
            let bytes = zip_of(&["one.zip", "two.zip", "real.zip"]);
            fs::write(tmp.path().join("real.zip"), &bytes).unwrap();
            symlink("real.zip", tmp.path().join("two.zip")).unwrap();
            symlink("two.zip", tmp.path().join("one.zip")).unwrap();
            let summary = extract(&tmp.path().join("one.zip"), ask, check);
            for name in ["one", "two", "real"] {
                assert_eq!(
                    fs::read(tmp.path().join(format!("{name}.zip"))).unwrap(),
                    bytes
                );
                assert_eq!(
                    fs::read(tmp.path().join(format!("{name} 2.zip"))).unwrap(),
                    NEW
                );
                assert_numbered(&summary, &format!("{name}.zip"), &format!("{name} 2.zip"));
            }
            assert!(
                tmp.path().join("one.zip").is_symlink() && tmp.path().join("two.zip").is_symlink()
            );
        });
    }
}
