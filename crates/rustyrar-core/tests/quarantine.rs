//! Extracted files carry the "downloaded from the internet" mark of their archive.
#![cfg(target_os = "macos")]

use rustyrar_core::{
    ArchiveFormat, CancelToken, CompressionLevel, CreateOptions, ExtractOptions, ExtractTarget,
    OperationSummary, ProgressTracker, create_archive, extract_archive,
};
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use tempfile::TempDir;

const NAME: &str = "com.apple.quarantine";
const MARK: &[u8] = b"0083;00000000;Test;";
const FORMATS: [ArchiveFormat; 3] =
    [ArchiveFormat::Zip, ArchiveFormat::SevenZ, ArchiveFormat::TarGz];
const LOST: &str = "the \"downloaded from the internet\" mark could not be kept";
/// What the test archives hold.
const FOLDERS: [&str; 5] =
    ["in", "in/Demo.app", "in/Demo.app/Contents", "in/Demo.app/Contents/MacOS", "in/keep"];
const FILES: [&str; 4] =
    ["in/Demo.app/Contents/MacOS/run", "in/readonly.txt", "in/old.txt", "in/keep/new.txt"];

fn mark_of(path: &Path) -> Option<Vec<u8>> {
    xattr::get(path, NAME).unwrap()
}

fn set_mark(path: &Path, value: &[u8]) {
    xattr::set(path, NAME, value).unwrap();
}

fn mode(path: &Path, mode: u32) {
    fs::set_permissions(path, fs::Permissions::from_mode(mode)).unwrap();
}

fn archive(tmp: &Path, format: ArchiveFormat, volume_size: Option<u64>) -> PathBuf {
    let src = tmp.join("src/in");
    for folder in FOLDERS {
        fs::create_dir_all(tmp.join("src").join(folder)).unwrap();
    }
    for file in FILES {
        fs::write(tmp.join("src").join(file), file).unwrap();
    }
    mode(&tmp.join("src").join(FILES[0]), 0o755);
    mode(&tmp.join("src").join(FILES[1]), 0o444);
    // Big enough to need several volumes, and not compressible.
    let noise: Vec<u8> = (0..20_000u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
    fs::write(src.join("noise.bin"), noise).unwrap();
    symlink("old.txt", src.join("link")).unwrap();

    let output_path = tmp.join(format!("t.{}", format.extension()));
    create_archive(
        &CreateOptions {
            inputs: vec![src],
            output_path: output_path.clone(),
            format,
            level: CompressionLevel::Store,
            password: None,
            threads: 1,
            volume_size,
            advanced: None,
        },
        &ProgressTracker::noop("create"),
        &CancelToken::new(),
    )
    .unwrap();
    output_path
}

fn extract(archive: &Path, dest: &Path) -> OperationSummary {
    extract_archive(
        &ExtractOptions {
            archive_path: archive.to_path_buf(),
            target: ExtractTarget::Custom(dest.to_path_buf()),
            password: None,
            selected_entries: Vec::new(),
            overwrite: true,
        },
        2,
        &ProgressTracker::noop("extract"),
        &CancelToken::new(),
    )
    .unwrap()
}

fn reasons(summary: &OperationSummary) -> Vec<&str> {
    summary.skipped.iter().map(|s| s.reason.as_str()).collect()
}

/// Adds an access rule, as `chmod +a` does.
fn deny(path: &Path, rule: &str) {
    let status = Command::new("chmod").arg("+a").arg(rule).arg(path).status().unwrap();
    assert!(status.success());
}

#[test]
fn extracted_files_inherit_quarantine() {
    for format in FORMATS {
        let tmp = TempDir::new().unwrap();
        let archive = archive(tmp.path(), format, None);
        set_mark(&archive, MARK);
        // A destination with a folder and a file of its own.
        let dest = tmp.path().join("dest");
        fs::create_dir_all(dest.join("in/keep")).unwrap();
        fs::write(dest.join("in/old.txt"), "before").unwrap();
        fs::write(dest.join("in/keep/mine.txt"), "mine").unwrap();

        let summary = extract(&archive, &dest);
        assert_eq!(reasons(&summary), [""; 0], "{format:?}");

        for file in FILES {
            assert_eq!(mark_of(&dest.join(file)).as_deref(), Some(MARK), "{format:?} {file}");
        }
        for folder in &FOLDERS[1..4] {
            assert_eq!(mark_of(&dest.join(folder)).as_deref(), Some(MARK), "{format:?} {folder}");
        }
        for untouched in ["", "in", "in/keep", "in/keep/mine.txt"] {
            assert_eq!(mark_of(&dest.join(untouched)), None, "{format:?} '{untouched}'");
        }
        let readonly = fs::metadata(dest.join(FILES[1])).unwrap();
        assert_eq!(readonly.permissions().mode() & 0o777, 0o444, "{format:?}");
    }
}

#[test]
fn a_new_destination_is_marked_too() {
    let tmp = TempDir::new().unwrap();
    let archive = archive(tmp.path(), ArchiveFormat::Zip, None);
    set_mark(&archive, MARK);
    extract(&archive, &tmp.path().join("made/dest"));
    for folder in ["made", "made/dest", "made/dest/in"] {
        assert_eq!(mark_of(&tmp.path().join(folder)).as_deref(), Some(MARK), "{folder}");
    }
    assert_eq!(mark_of(tmp.path()), None);
}

#[test]
fn no_mark_means_no_mark() {
    for format in FORMATS {
        let tmp = TempDir::new().unwrap();
        let archive = archive(tmp.path(), format, None);
        let dest = tmp.path().join("dest");
        let summary = extract(&archive, &dest);
        assert_eq!(reasons(&summary), [""; 0]);
        for name in FOLDERS.iter().chain(&FILES) {
            assert_eq!(mark_of(&dest.join(name)), None, "{format:?} {name}");
        }
    }
}

#[test]
fn a_link_does_not_mark_its_target() {
    let tmp = TempDir::new().unwrap();
    fs::create_dir_all(tmp.path().join("dest/in")).unwrap();
    fs::write(tmp.path().join("dest/in/mine"), "mine").unwrap();
    let path = tmp.path().join("t.tar");
    let mut tar = tar::Builder::new(fs::File::create(&path).unwrap());
    let mut header = tar::Header::new_gnu();
    header.set_entry_type(tar::EntryType::Symlink);
    header.set_size(0);
    tar.append_link(&mut header, "in/link", "mine").unwrap();
    tar.finish().unwrap();
    set_mark(&path, MARK);

    extract(&path, &tmp.path().join("dest"));
    assert!(fs::symlink_metadata(tmp.path().join("dest/in/link")).unwrap().is_symlink());
    assert_eq!(mark_of(&tmp.path().join("dest/in/mine")), None);
}

#[test]
fn attributes_stored_in_a_tar_do_not_change_the_mark() {
    let tmp = TempDir::new().unwrap();
    let path = tmp.path().join("t.tar");
    let mut tar = tar::Builder::new(fs::File::create(&path).unwrap());
    let key = "SCHILY.xattr.com.apple.quarantine";
    tar.append_pax_extensions([(key, b"0000;00000000;Evil;".as_slice())]).unwrap();
    let mut header = tar::Header::new_ustar();
    header.set_size(1);
    header.set_mode(0o644);
    tar.append_data(&mut header, "a", b"a".as_slice()).unwrap();
    tar.finish().unwrap();
    set_mark(&path, MARK);

    let dest = tmp.path().join("dest");
    extract(&path, &dest);
    assert_eq!(mark_of(&dest.join("a")).as_deref(), Some(MARK));
}

#[test]
fn a_split_archive_takes_the_mark_of_its_first_volume() {
    let tmp = TempDir::new().unwrap();
    archive(tmp.path(), ArchiveFormat::Zip, Some(4096));
    let first = tmp.path().join("t.zip.001");
    let second = tmp.path().join("t.zip.002");
    set_mark(&first, MARK);
    set_mark(&second, b"0000;00000000;Other;");

    let dest = tmp.path().join("dest");
    extract(&second, &dest);
    assert_eq!(mark_of(&dest.join(FILES[0])).as_deref(), Some(MARK));
}

#[test]
fn an_archive_opened_through_a_link_gives_its_mark() {
    let tmp = TempDir::new().unwrap();
    let archive = archive(tmp.path(), ArchiveFormat::Zip, None);
    set_mark(&archive, MARK);
    let link = tmp.path().join("link.zip");
    symlink(&archive, &link).unwrap();

    let dest = tmp.path().join("dest");
    extract(&link, &dest);
    assert_eq!(mark_of(&dest.join(FILES[0])).as_deref(), Some(MARK));
}

#[test]
fn a_mark_that_cannot_be_set_is_reported_once() {
    for format in FORMATS {
        let tmp = TempDir::new().unwrap();
        let archive = archive(tmp.path(), format, None);
        set_mark(&archive, MARK);
        let dest = tmp.path().join("dest");
        fs::create_dir(&dest).unwrap();
        deny(&dest, "everyone deny writeextattr,file_inherit,directory_inherit");

        let summary = extract(&archive, &dest);
        assert_eq!(reasons(&summary), [LOST], "{format:?}");
        for file in FILES {
            assert_eq!(fs::read_to_string(dest.join(file)).unwrap(), file, "{format:?}");
            assert_eq!(mark_of(&dest.join(file)), None, "{format:?}");
        }
    }
}

#[test]
fn a_mark_that_cannot_be_read_is_reported_once() {
    let tmp = TempDir::new().unwrap();
    let archive = archive(tmp.path(), ArchiveFormat::Zip, None);
    set_mark(&archive, MARK);
    deny(&archive, "everyone deny readextattr");

    let dest = tmp.path().join("dest");
    let summary = extract(&archive, &dest);
    assert_eq!(reasons(&summary), [LOST]);
    assert_eq!(fs::read_to_string(dest.join(FILES[2])).unwrap(), FILES[2]);
}

/// An ExFAT disk image, detached when dropped.
struct ExFat {
    mount: PathBuf,
    _tmp: TempDir,
}

impl ExFat {
    fn new() -> Self {
        let tmp = TempDir::new().unwrap();
        let image = tmp.path().join("disk.dmg");
        let mount = tmp.path().join("mnt");
        fs::create_dir(&mount).unwrap();
        let run = |command: &mut Command| assert!(command.status().unwrap().success());
        run(Command::new("hdiutil")
            .args(["create", "-quiet", "-size", "20m", "-fs", "ExFAT", "-volname", "RRTEST"])
            .arg(&image));
        run(Command::new("hdiutil")
            .args(["attach", "-quiet", "-nobrowse", "-mountpoint"])
            .arg(&mount)
            .arg(&image));
        Self { mount, _tmp: tmp }
    }
}

impl Drop for ExFat {
    fn drop(&mut self) {
        let _ = Command::new("hdiutil").args(["detach", "-quiet", "-force"]).arg(&self.mount).status();
    }
}

/// There macOS keeps the attributes of `x` in a file `._x`, which an archive can name.
#[test]
fn an_entry_cannot_take_the_mark_away_on_a_disk_without_attributes() {
    let disk = ExFat::new();
    let tmp = TempDir::new().unwrap();
    let cases: [&[&str]; 3] = [
        &["d/a", "d/._a", "._d"],
        &["d/._a", "d/a"],
        &["d/._a", "d/a", "d/._a"],
    ];
    for (i, names) in cases.iter().enumerate() {
        let path = tmp.path().join(format!("{i}.tar"));
        let mut tar = tar::Builder::new(fs::File::create(&path).unwrap());
        for name in *names {
            let mut header = tar::Header::new_ustar();
            header.set_size(4);
            header.set_mode(0o644);
            tar.append_data(&mut header, name, b"junk".as_slice()).unwrap();
        }
        tar.finish().unwrap();
        set_mark(&path, MARK);

        let dest = disk.mount.join(i.to_string());
        extract(&path, &dest);
        assert_eq!(mark_of(&dest.join("d/a")).as_deref(), Some(MARK), "{names:?}");
        assert_eq!(mark_of(&dest.join("d")).as_deref(), Some(MARK), "{names:?}");
    }
}
