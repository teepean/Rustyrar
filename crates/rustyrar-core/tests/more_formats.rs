//! The formats that macOS reads through its own libarchive. See `fixtures/libarchive/README.md`
//! for the CAB and LHA files.
#![cfg(target_os = "macos")]

use rustyrar_core::{
    ArchiveFormat, ArchiveListing, CancelToken, ConflictChoice, ConflictHandler, ExtractOptions,
    ExtractTarget, LinkKind, NameEncoding, OperationSummary, PreviewContent, ProgressEvent,
    ProgressTracker, RustyRarError, TestSummary, archive_folder_stem, detect_by_extension,
    detect_format, extract_archive_with, extract_entry_to, formats::libarchive_fmt, list_archive,
    list_archive_cancellable, preview_entry, resolve_extract_destination, test_archive,
};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Seek, SeekFrom, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tempfile::TempDir;

const FORMATS: [ArchiveFormat; 7] = [
    ArchiveFormat::Bz2,
    ArchiveFormat::Xz,
    ArchiveFormat::TarBz2,
    ArchiveFormat::TarXz,
    ArchiveFormat::Iso,
    ArchiveFormat::Cab,
    ArchiveFormat::Lha,
];
/// The content of `dir1/file1` in the CAB files and of `file1` in the LHA files.
const FILE1: &str = "                          file 1 contents\nhello\nhello\nhello\n";

struct Fixture {
    tmp: TempDir,
    tracker: ProgressTracker,
    cancel: CancelToken,
}

fn sample(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/libarchive")
        .join(name)
}

fn run(command: &mut Command) {
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "{command:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

/// Every path below `root` with its content, or its target for a link. Empty if it is missing.
fn tree(root: &Path) -> BTreeMap<String, Vec<u8>> {
    if !root.exists() {
        return BTreeMap::new();
    }
    walkdir::WalkDir::new(root)
        .min_depth(1)
        .into_iter()
        .map(|e| e.unwrap())
        .map(|e| {
            let name = e
                .path()
                .strip_prefix(root)
                .unwrap()
                .to_str()
                .unwrap()
                .to_owned();
            let content = if e.file_type().is_dir() {
                Vec::new()
            } else if e.file_type().is_symlink() {
                fs::read_link(e.path())
                    .unwrap()
                    .into_os_string()
                    .into_encoded_bytes()
            } else {
                fs::read(e.path()).unwrap()
            };
            (name, content)
        })
        .collect()
}

/// Bytes that cannot be compressed.
fn noise(len: usize) -> Vec<u8> {
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    (0..len)
        .map(|_| {
            state ^= state << 13;
            state ^= state >> 7;
            state ^= state << 17;
            state as u8
        })
        .collect()
}

impl Fixture {
    fn new() -> Self {
        Self {
            tmp: TempDir::new().unwrap(),
            tracker: ProgressTracker::noop("extract"),
            cancel: CancelToken::new(),
        }
    }

    fn path(&self, name: &str) -> PathBuf {
        self.tmp.path().join(name)
    }

    fn write(&self, name: &str, content: &[u8]) -> PathBuf {
        let path = self.path(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, content).unwrap();
        path
    }

    /// Compress `data` as one stream with the system's tools.
    fn compress(&self, format: ArchiveFormat, data: &[u8]) -> Vec<u8> {
        let plain = self.write("plain/data", data);
        let packed = self.path("plain/packed");
        let option = match format {
            ArchiveFormat::Bz2 | ArchiveFormat::TarBz2 => "-cjf",
            _ => "-cJf",
        };
        let mut tar = Command::new("/usr/bin/tar");
        run(tar
            .args(["--format", "raw", option])
            .arg(&packed)
            .arg("-C")
            .arg(plain.parent().unwrap())
            .arg("data"));
        fs::read(packed).unwrap()
    }

    /// Pack the folder `src` with the system's tar.
    fn tar(&self, name: &str) -> PathBuf {
        let archive = self.path(name);
        let option = if name.contains("bz") { "-cjf" } else { "-cJf" };
        let mut tar = Command::new("/usr/bin/tar");
        run(tar
            .arg(option)
            .arg(&archive)
            .arg("-C")
            .arg(self.path("src"))
            .arg("."));
        archive
    }

    fn iso(&self) -> PathBuf {
        let archive = self.path("t.iso");
        let mut hdiutil = Command::new("/usr/bin/hdiutil");
        run(hdiutil
            .args(["makehybrid", "-quiet", "-iso", "-joliet", "-o"])
            .arg(&archive)
            .arg(self.path("src")));
        archive
    }

    /// A good archive of each format. Each has a file with the text `FILE1`.
    fn archive(&self, format: ArchiveFormat) -> PathBuf {
        let folder = matches!(
            format,
            ArchiveFormat::TarBz2 | ArchiveFormat::TarXz | ArchiveFormat::Iso
        );
        if folder {
            self.write("src/dir1/file1", FILE1.as_bytes());
            self.write("src/dir2/Ääkkönen.bin", &noise(100_000));
            self.write("src/empty", b"");
        }
        match format {
            ArchiveFormat::Bz2 => self.write("t.txt.bz2", &self.compress(format, FILE1.as_bytes())),
            ArchiveFormat::Xz => self.write("t.txt.xz", &self.compress(format, FILE1.as_bytes())),
            ArchiveFormat::TarBz2 => self.tar("t.tar.bz2"),
            ArchiveFormat::TarXz => self.tar("t.tar.xz"),
            ArchiveFormat::Iso => self.iso(),
            ArchiveFormat::Cab => sample("cab_1.cab"),
            ArchiveFormat::Lha => sample("lha_header2.lzh"),
            _ => unreachable!(),
        }
    }

    fn extract_with(
        &self,
        archive: &Path,
        selected: &[&str],
        ask: Option<ConflictHandler<'_>>,
    ) -> Result<OperationSummary, RustyRarError> {
        let opts = ExtractOptions {
            archive_path: archive.to_path_buf(),
            target: ExtractTarget::Custom(self.path("dest")),
            password: None,
            selected_entries: selected.iter().map(|s| (*s).to_owned()).collect(),
            overwrite: ask.is_none(),
            name_encoding: Default::default(),
        };
        extract_archive_with(&opts, 0, &self.tracker, &self.cancel, ask)
    }

    fn extract(&self, archive: &Path) -> Result<OperationSummary, RustyRarError> {
        self.extract_with(archive, &[], None)
    }

    fn test(&self, archive: &Path) -> Result<TestSummary, RustyRarError> {
        test_archive(archive, None, &self.tracker, &self.cancel)
    }

    fn dest(&self) -> BTreeMap<String, Vec<u8>> {
        tree(&self.path("dest"))
    }
}

fn list(archive: &Path) -> ArchiveListing {
    list_archive(archive, None).unwrap()
}

/// The names in a listing, sorted, with a `/` after folders.
fn names(listing: &ArchiveListing) -> Vec<String> {
    let mut names: Vec<String> = listing
        .entries
        .iter()
        .map(|e| {
            if e.is_dir {
                format!("{}/", e.path)
            } else {
                e.path.clone()
            }
        })
        .collect();
    names.sort();
    names
}

/// The same text whether its accents are part of the letters or follow them.
fn plain(text: &str) -> String {
    const PAIRS: [(&str, &str); 6] = [
        ("A\u{308}", "Ä"),
        ("O\u{308}", "Ö"),
        ("U\u{308}", "Ü"),
        ("a\u{308}", "ä"),
        ("o\u{308}", "ö"),
        ("u\u{308}", "ü"),
    ];
    PAIRS
        .iter()
        .fold(text.to_owned(), |text, (from, to)| text.replace(from, to))
}

// ---- Archives made here, for what no tool makes ----

#[derive(Clone, Copy)]
struct LhaEntry<'a> {
    name: &'a [u8],
    method: &'a [u8; 5],
    data: &'a [u8],
    mode: Option<u16>,
}

fn lha_file<'a>(name: &'a [u8], data: &'a [u8]) -> LhaEntry<'a> {
    LhaEntry {
        name,
        method: b"-lh0-",
        data,
        mode: None,
    }
}

fn crc16(data: &[u8]) -> u16 {
    data.iter().fold(0, |crc, byte| {
        (0..8).fold(crc ^ u16::from(*byte), |crc, _| {
            (crc >> 1) ^ ((crc & 1) * 0xa001)
        })
    })
}

/// An LHA file with level 0 headers.
fn lha(entries: &[LhaEntry<'_>]) -> Vec<u8> {
    let mut out = Vec::new();
    for LhaEntry {
        name,
        method,
        data,
        mode,
    } in entries
    {
        let mut head = method.to_vec();
        head.extend((data.len() as u32).to_le_bytes());
        head.extend((data.len() as u32).to_le_bytes());
        head.extend(0x3e74_54afu32.to_le_bytes());
        head.extend([0x20, 0, name.len() as u8]);
        head.extend(*name);
        head.extend(crc16(data).to_le_bytes());
        if let Some(mode) = mode {
            head.extend([b'U', 0]);
            head.extend(1_000_000_000u32.to_le_bytes());
            head.extend(mode.to_le_bytes());
            head.extend([0; 4]);
        }
        let sum = head.iter().fold(0u8, |sum, byte| sum.wrapping_add(*byte));
        out.extend([head.len() as u8, sum]);
        out.extend(head);
        out.extend(*data);
    }
    out.push(0);
    out
}

/// A CAB file with one folder. `method` is its compression, and 0 is none.
fn cab(files: &[(&[u8], u16, &[u8])], method: u16) -> Vec<u8> {
    let table: usize = files.iter().map(|(name, ..)| 17 + name.len()).sum();
    let data: Vec<u8> = files
        .iter()
        .flat_map(|(_, _, data)| data.to_vec())
        .collect();
    let start = 44 + table;
    let size = start + 8 + data.len();
    let mut out = b"MSCF\0\0\0\0".to_vec();
    out.extend((size as u32).to_le_bytes());
    out.extend([0; 4]);
    out.extend(44u32.to_le_bytes());
    out.extend([0, 0, 0, 0, 3, 1, 1, 0]);
    out.extend((files.len() as u16).to_le_bytes());
    out.extend([0; 6]);
    out.extend((start as u32).to_le_bytes());
    out.extend(1u16.to_le_bytes());
    out.extend(method.to_le_bytes());
    let mut offset = 0u32;
    for (name, attributes, data) in files {
        out.extend((data.len() as u32).to_le_bytes());
        out.extend(offset.to_le_bytes());
        out.extend([0, 0, 0x74, 0x3e, 0xaf, 0x54]);
        out.extend(attributes.to_le_bytes());
        out.extend(*name);
        out.push(0);
        offset += data.len() as u32;
    }
    // No checksum, which the format allows.
    out.extend([0; 4]);
    out.extend((data.len() as u16).to_le_bytes());
    out.extend((data.len() as u16).to_le_bytes());
    out.extend(data);
    out
}

fn tar_entry(name: &[u8], kind: tar::EntryType, link: &[u8], data: &[u8]) -> Vec<u8> {
    let mut header = tar::Header::new_ustar();
    header.as_old_mut().name[..name.len()].copy_from_slice(name);
    header.as_old_mut().linkname[..link.len()].copy_from_slice(link);
    header.set_entry_type(kind);
    header.set_size(data.len() as u64);
    header.set_mode(0o4755);
    header.set_mtime(1_000_000_000);
    header.set_cksum();
    let mut out = header.as_bytes().to_vec();
    out.extend(data);
    out.resize(out.len().next_multiple_of(512), 0);
    out
}

fn tar_file(name: &str, data: &[u8]) -> Vec<u8> {
    tar_entry(name.as_bytes(), tar::EntryType::Regular, b"", data)
}

fn tar_of(entries: &[Vec<u8>]) -> Vec<u8> {
    let mut out = entries.concat();
    out.resize(out.len() + 1024, 0);
    out
}

// ---- Recognising ----

#[test]
fn recognises_formats_by_name() {
    let cases = [
        ("a.bz2", ArchiveFormat::Bz2, "BZ2"),
        ("a.XZ", ArchiveFormat::Xz, "XZ"),
        ("a.tar.bz2", ArchiveFormat::TarBz2, "TAR.BZ2"),
        ("a.tbz", ArchiveFormat::TarBz2, "TAR.BZ2"),
        ("a.tbz2", ArchiveFormat::TarBz2, "TAR.BZ2"),
        ("a.tar.xz", ArchiveFormat::TarXz, "TAR.XZ"),
        ("a.txz", ArchiveFormat::TarXz, "TAR.XZ"),
        ("a.iso", ArchiveFormat::Iso, "ISO"),
        ("a.cab", ArchiveFormat::Cab, "CAB"),
        ("a.lha", ArchiveFormat::Lha, "LHA"),
        ("a.lzh", ArchiveFormat::Lha, "LHA"),
    ];
    for (name, format, label) in cases {
        assert_eq!(
            detect_by_extension(Path::new(name)).unwrap(),
            format,
            "{name}"
        );
        assert_eq!(archive_folder_stem(Path::new(name)), "a", "{name}");
        assert_eq!(format.label(), label);
        assert!(
            !format.supports_create() && !format.supports_encryption(),
            "{label}"
        );
    }
}

/// `.gzip` and `.bz` are other endings of the same formats.
#[test]
fn other_endings_of_gz_and_bz2_files_are_removed_from_the_name() {
    let fx = Fixture::new();
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    std::io::Write::write_all(&mut gz, FILE1.as_bytes()).unwrap();
    let gz = gz.finish().unwrap();
    let bz = fx.compress(ArchiveFormat::Bz2, FILE1.as_bytes());
    for (name, data) in [
        ("notes.txt.gzip", &gz),
        ("notes.txt.bz", &bz),
        ("Notes.txt.GZIP", &gz),
        ("Notes.txt.BZ", &bz),
    ] {
        let archive = fx.write(&format!("in/{name}"), data);
        let inner = &name[..9];
        assert_eq!(names(&list(&archive)), [inner], "{name}");
        fx.extract(&archive).unwrap();
        assert_eq!(
            fx.dest(),
            BTreeMap::from([(inner.to_owned(), FILE1.as_bytes().to_vec())]),
            "{name}"
        );
        fs::remove_dir_all(fx.path("dest")).unwrap();
        let folder = resolve_extract_destination(&archive, &ExtractTarget::ToFolder);
        assert_eq!(folder, fx.path("in").join(inner), "{name}");
    }
    // With a TAR in them, the folder has the name without both endings.
    let tar = tar_of(&[tar_file("a.txt", b"a")]);
    let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    std::io::Write::write_all(&mut gz, &tar).unwrap();
    let gz = gz.finish().unwrap();
    let bz = fx.compress(ArchiveFormat::Bz2, &tar);
    for (name, data) in [("photos.tar.gzip", &gz), ("photos.tar.bz", &bz)] {
        let archive = fx.write(&format!("in/{name}"), data);
        assert_eq!(names(&list(&archive)), ["a.txt"], "{name}");
        let folder = resolve_extract_destination(&archive, &ExtractTarget::ToFolder);
        assert_eq!(folder, fx.path("in/photos"), "{name}");
    }
}

#[test]
fn recognises_formats_by_content() {
    for format in FORMATS {
        let fx = Fixture::new();
        let other_name = fx.write("other-name", &fs::read(fx.archive(format)).unwrap());
        assert_eq!(detect_format(&other_name).unwrap(), format);
    }
}

#[test]
fn every_archive_name_works() {
    for format in FORMATS {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        let ext = archive.extension().unwrap().to_str().unwrap();
        let ext = if archive.to_str().unwrap().contains(".tar.") {
            format!("tar.{ext}")
        } else {
            ext.into()
        };
        let count = list(&archive).entry_count;
        let names = [
            "ä",
            "a\u{308}",
            "家",
            "é.rar",
            "🎉",
            ".rar\u{200D}.rar",
            ".001İPartiso.rar",
        ];
        for (i, name) in names.into_iter().enumerate() {
            let path = fx.path(&format!("names {i}/{name}/{name}.{ext}"));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::copy(&archive, &path).unwrap();
            let listing = list(&path);
            assert_eq!(
                (listing.format, listing.entry_count),
                (format, count),
                "{path:?}"
            );
            test_archive(&path, None, &fx.tracker, &fx.cancel).unwrap();
            let opts = ExtractOptions {
                archive_path: path.clone(),
                target: ExtractTarget::ToFolder,
                password: None,
                selected_entries: Vec::new(),
                overwrite: false,
                name_encoding: Default::default(),
            };
            extract_archive_with(&opts, 1, &fx.tracker, &fx.cancel, None).unwrap();
            assert!(!tree(&path.with_file_name(name)).is_empty(), "{path:?}");
        }
    }
}

#[test]
fn split_volumes_are_refused() {
    let fx = Fixture::new();
    let whole = fs::read(fx.archive(ArchiveFormat::TarXz)).unwrap();
    let first = fx.write("v/t.tar.xz.001", &whole[..whole.len() / 2]);
    fx.write("v/t.tar.xz.002", &whole[whole.len() / 2..]);
    let error = fx.extract(&first).unwrap_err().to_string();
    assert!(error.contains("split"), "{error}");
    assert!(list_archive(&first, None).is_err() && fx.test(&first).is_err());
    assert!(!fx.path("dest").exists());
}

// ---- The basics of each format ----

fn check_list(format: ArchiveFormat, expected: &[&str]) {
    let fx = Fixture::new();
    let listing = list(&fx.archive(format));
    assert_eq!(listing.format, format);
    assert_eq!(listing.format_label, format.label());
    let names: Vec<String> = names(&listing).iter().map(|n| plain(n)).collect();
    assert_eq!(names, expected);
    if !matches!(format, ArchiveFormat::Bz2 | ArchiveFormat::Xz) {
        let file = listing.entries.iter().find(|e| e.name == "file1").unwrap();
        assert_eq!(file.size, FILE1.len() as u64);
        assert!(file.modified.is_some());
    }
}

fn check_extract(format: ArchiveFormat, file1: &str) {
    let fx = Fixture::new();
    let summary = fx.extract(&fx.archive(format)).unwrap();
    assert_eq!(summary.format, format);
    assert_eq!(summary.skipped, []);
    let dest = fx.dest();
    assert_eq!(String::from_utf8_lossy(&dest[file1]), FILE1);
    let src = tree(&fx.path("src"));
    if !src.is_empty() {
        let fold = |tree: BTreeMap<String, Vec<u8>>| -> BTreeMap<String, Vec<u8>> {
            tree.into_iter()
                .map(|(name, data)| (plain(&name), data))
                .collect()
        };
        assert!(fold(dest) == fold(src));
    }
    assert!(summary.bytes_processed >= FILE1.len() as u64);
}

fn check_test(format: ArchiveFormat, files: u64) {
    let fx = Fixture::new();
    let summary = fx.test(&fx.archive(format)).unwrap();
    assert!(summary.ok);
    assert_eq!(summary.format, format);
    assert_eq!(summary.files_tested, files);
    assert!(summary.bytes_verified >= FILE1.len() as u64);
}

const SRC: [&str; 5] = ["dir1/", "dir1/file1", "dir2/", "dir2/Ääkkönen.bin", "empty"];

#[test]
fn lists_bz2() {
    check_list(ArchiveFormat::Bz2, &["t.txt"]);
}

#[test]
fn extracts_bz2() {
    check_extract(ArchiveFormat::Bz2, "t.txt");
}

#[test]
fn tests_bz2() {
    check_test(ArchiveFormat::Bz2, 1);
}

#[test]
fn lists_xz() {
    check_list(ArchiveFormat::Xz, &["t.txt"]);
}

#[test]
fn extracts_xz() {
    check_extract(ArchiveFormat::Xz, "t.txt");
}

#[test]
fn tests_xz() {
    check_test(ArchiveFormat::Xz, 1);
}

#[test]
fn lists_tar_bz2() {
    check_list(ArchiveFormat::TarBz2, &SRC);
}

#[test]
fn extracts_tar_bz2() {
    check_extract(ArchiveFormat::TarBz2, "dir1/file1");
}

#[test]
fn tests_tar_bz2() {
    check_test(ArchiveFormat::TarBz2, 3);
}

#[test]
fn lists_tar_xz() {
    check_list(ArchiveFormat::TarXz, &SRC);
}

#[test]
fn extracts_tar_xz() {
    check_extract(ArchiveFormat::TarXz, "dir1/file1");
}

#[test]
fn tests_tar_xz() {
    check_test(ArchiveFormat::TarXz, 3);
}

#[test]
fn lists_iso() {
    check_list(ArchiveFormat::Iso, &SRC);
}

#[test]
fn extracts_iso() {
    check_extract(ArchiveFormat::Iso, "dir1/file1");
}

#[test]
fn tests_iso() {
    check_test(ArchiveFormat::Iso, 3);
}

#[test]
fn lists_cab() {
    check_list(ArchiveFormat::Cab, &["dir1/file1", "dir2/file2", "empty"]);
}

#[test]
fn extracts_cab() {
    check_extract(ArchiveFormat::Cab, "dir1/file1");
}

#[test]
fn tests_cab() {
    check_test(ArchiveFormat::Cab, 3);
}

#[test]
fn lists_lha() {
    let expected = [
        "dir/",
        "dir2/",
        "dir2/symlink1",
        "dir2/symlink2",
        "file1",
        "file2",
    ];
    check_list(ArchiveFormat::Lha, &expected);
}

#[test]
fn extracts_lha() {
    check_extract(ArchiveFormat::Lha, "file1");
}

#[test]
fn tests_lha() {
    check_test(ArchiveFormat::Lha, 4);
}

#[test]
fn reads_the_other_kinds_of_cab_and_lha() {
    let fx = Fixture::new();
    for name in ["cab_2.cab", "cab_3.cab"] {
        fx.extract(&sample(name)).unwrap();
        assert_eq!(fx.dest()["zero"], vec![0; 33000], "{name}");
        assert_eq!(fx.dest()["dir1/file1"], FILE1.as_bytes(), "{name}");
    }

    let fx = Fixture::new();
    fx.extract(&sample("lha_header0.lzh")).unwrap();
    let dest = fx.dest();
    assert_eq!(dest["file1"], FILE1.as_bytes());
    assert_eq!(dest["dir2/symlink1"], b"../file1");
    let mode = |name: &str| fs::metadata(fx.path("dest").join(name)).unwrap().mode() & 0o7777;
    assert_eq!(
        (mode("dir"), mode("dir2"), mode("file1")),
        (0o750, 0o755, 0o644)
    );
    let modified = fs::metadata(fx.path("dest/file1")).unwrap().mtime();
    assert_eq!(modified, 86401);
}

#[test]
fn previews_an_entry() {
    for (format, entry) in [
        (ArchiveFormat::Bz2, "t.txt"),
        (ArchiveFormat::Xz, "t.txt"),
        (ArchiveFormat::TarBz2, "dir1/file1"),
        (ArchiveFormat::TarXz, "dir1/file1"),
        (ArchiveFormat::Iso, "dir1/file1"),
        (ArchiveFormat::Cab, "dir1/file1"),
        (ArchiveFormat::Lha, "file1"),
    ] {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        match preview_entry(&archive, entry, None).unwrap() {
            PreviewContent::Text {
                text,
                truncated,
                total_size,
                ..
            } => {
                assert_eq!((text.as_str(), truncated), (FILE1, false), "{format:?}");
                assert_eq!(total_size, FILE1.len() as u64);
            }
            other => panic!("{format:?}: {other:?}"),
        }
        if !matches!(format, ArchiveFormat::Bz2 | ArchiveFormat::Xz) {
            let missing = preview_entry(&archive, "missing", None);
            assert!(
                matches!(missing, Err(RustyRarError::EntryNotFound(_))),
                "{format:?}"
            );
        }
    }
}

#[test]
fn the_preview_shows_the_last_entry_of_a_name() {
    let fx = Fixture::new();
    let tar = tar_of(&[
        tar_file("a", b"first"),
        tar_file("./a", b"last"),
        tar_file("b", b"other"),
    ]);
    let files: [(&[u8], &[u8]); 3] = [(b"a", b"first"), (b"a", b"last"), (b"b", b"other")];
    let archives = [
        fx.write("t.tar.xz", &fx.compress(ArchiveFormat::TarXz, &tar)),
        fx.write(
            "t.lzh",
            &lha(&files.map(|(name, data)| lha_file(name, data))),
        ),
        fx.write(
            "t.cab",
            &cab(&files.map(|(name, data)| (name, 0x20, data)), 0),
        ),
    ];
    for archive in archives {
        let preview = preview_entry(&archive, "a", None).unwrap();
        assert!(
            matches!(&preview, PreviewContent::Text { text, .. } if text == "last"),
            "{preview:?}"
        );
        fx.extract(&archive).unwrap();
        assert_eq!(fx.dest()["a"], b"last", "{}", archive.display());
    }
}

#[test]
fn extracts_only_what_is_selected() {
    for format in [
        ArchiveFormat::TarBz2,
        ArchiveFormat::TarXz,
        ArchiveFormat::Iso,
        ArchiveFormat::Cab,
    ] {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        let summary = fx.extract_with(&archive, &["dir1"], None).unwrap();
        assert_eq!(summary.files_processed, 1, "{format:?}");
        assert_eq!(
            fx.dest().into_keys().collect::<Vec<_>>(),
            ["dir1", "dir1/file1"],
            "{format:?}"
        );
    }
}

#[test]
fn asks_about_conflicts() {
    for format in FORMATS {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        fx.extract(&archive).unwrap();
        let before = fx.dest();
        let summary = fx
            .extract_with(&archive, &[], Some(&|_| ConflictChoice::Skip))
            .unwrap();
        assert!(!summary.skipped.is_empty(), "{format:?}");
        assert!(fx.dest() == before, "{format:?}");
        fx.extract_with(&archive, &[], Some(&|_| ConflictChoice::KeepBoth))
            .unwrap();
        assert!(
            fx.dest().keys().any(|name| name.contains(" 2")),
            "{format:?}"
        );
    }
}

#[test]
fn passes_on_the_quarantine_mark() {
    const NAME: &str = "com.apple.quarantine";
    for format in FORMATS {
        let fx = Fixture::new();
        let archive = fx.path("marked");
        fs::write(&archive, fs::read(fx.archive(format)).unwrap()).unwrap();
        xattr::set(&archive, NAME, b"0083;00000000;Test;").unwrap();
        fx.extract(&archive).unwrap();
        for name in fx.dest().keys() {
            let path = fx.path("dest").join(name);
            if !path.is_symlink() {
                assert!(
                    xattr::get(&path, NAME).unwrap().is_some(),
                    "{format:?}: {name}"
                );
            }
        }
    }
}

// ---- Details of files ----

#[test]
fn a_tar_keeps_modes_dates_and_links() {
    let fx = Fixture::new();
    let run = fx.write("src/run", b"#!/bin/sh\n");
    fs::set_permissions(&run, fs::Permissions::from_mode(0o4751)).unwrap();
    let date = std::time::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
    File::options()
        .append(true)
        .open(&run)
        .unwrap()
        .set_modified(date)
        .unwrap();
    symlink("run", fx.path("src/soft")).unwrap();
    fs::hard_link(&run, fx.path("src/hard")).unwrap();
    fx.write("src/closed/file", b"x");
    fs::set_permissions(fx.path("src/closed"), fs::Permissions::from_mode(0o555)).unwrap();
    let pipe = fx.path("src/pipe");
    crate::run(Command::new("/usr/bin/mkfifo").arg(&pipe));

    let summary = fx.extract(&fx.tar("t.txz")).unwrap();
    let dest = fx.path("dest");
    let meta = fs::metadata(dest.join("run")).unwrap();
    assert_eq!(meta.mode() & 0o7777, 0o751);
    assert_eq!(meta.modified().unwrap(), date);
    assert_eq!(meta.ino(), fs::metadata(dest.join("hard")).unwrap().ino());
    assert_eq!(fs::read_link(dest.join("soft")).unwrap(), Path::new("run"));
    assert_eq!(
        fs::metadata(dest.join("closed")).unwrap().mode() & 0o777,
        0o555
    );
    assert_eq!(fs::read(dest.join("closed/file")).unwrap(), b"x");
    assert_eq!(summary.skipped.len(), 1, "{:?}", summary.skipped);
    assert_eq!(summary.skipped[0].path, "pipe");
    for root in ["src", "dest"] {
        let closed = fx.path(root).join("closed");
        fs::set_permissions(closed, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

/// libarchive would make `._a` a part of `a`, as macOS stores attributes, and not show it.
#[test]
fn no_entry_of_a_tar_disappears() {
    let fx = Fixture::new();
    let mut attributes = vec![0; 100];
    attributes[..8].copy_from_slice(&[0, 5, 0x16, 7, 0, 2, 0, 0]);
    let data = tar_of(&[tar_file("._a", &attributes), tar_file("a", b"x")]);
    let archive = fx.write("t.tar.xz", &fx.compress(ArchiveFormat::Xz, &data));
    fx.extract(&archive).unwrap();
    assert_eq!(names(&list(&archive)), ["._a", "a"]);
    assert_eq!(fx.dest()["._a"], attributes);
}

/// Rock Ridge adds the details of Unix files to an ISO.
#[test]
fn an_iso_keeps_modes_dates_and_links() {
    let fx = Fixture::new();
    let run = fx.write("src/run", FILE1.as_bytes());
    fs::set_permissions(&run, fs::Permissions::from_mode(0o751)).unwrap();
    let date = std::time::UNIX_EPOCH + Duration::from_secs(1_000_000_000);
    File::options()
        .append(true)
        .open(&run)
        .unwrap()
        .set_modified(date)
        .unwrap();
    symlink("run", fx.path("src/soft")).unwrap();
    symlink("../../outside", fx.path("src/bad")).unwrap();
    let archive = fx.path("t.iso");
    let mut tar = Command::new("/usr/bin/tar");
    crate::run(
        tar.args(["--format", "iso9660", "-cf"])
            .arg(&archive)
            .arg("-C")
            .arg(fx.path("src"))
            .arg("."),
    );

    let summary = fx.extract(&archive).unwrap();
    let meta = fs::metadata(fx.path("dest/run")).unwrap();
    // This writer stores that a file can be read and run, but not who may write.
    assert_eq!(meta.mode() & 0o7111, 0o111);
    assert_eq!(meta.modified().unwrap(), date);
    assert_eq!(
        fs::read_link(fx.path("dest/soft")).unwrap(),
        Path::new("run")
    );
    assert_eq!(summary.skipped.len(), 1, "{:?}", summary.skipped);
    assert_eq!(summary.skipped[0].path, "bad");
}

/// CAB files have no modes, and libarchive makes some up. They must not open files to everyone.
#[test]
fn made_up_modes_are_not_used() {
    let fx = Fixture::new();
    fx.write("dest/usual", b"");
    let usual = fs::metadata(fx.path("dest/usual")).unwrap().mode() & 0o777;
    let archive = fx.write(
        "t.cab",
        &cab(&[(b"a", 0x20, b"x"), (b"read-only", 0x21, b"y")], 0),
    );
    fx.extract(&archive).unwrap();
    let mode = |name: &str| fs::metadata(fx.path("dest").join(name)).unwrap().mode() & 0o777;
    assert_eq!(mode("a"), usual);
    assert_eq!(mode("read-only"), 0o444);

    // In an LHA they can be real.
    let fx = Fixture::new();
    let with_mode = |name: &'static [u8], mode| LhaEntry {
        mode: Some(mode),
        ..lha_file(name, b"x")
    };
    let entries = [
        with_mode(b"777", 0o100_777),
        with_mode(b"755", 0o100_755),
        lha_file(b"no", b"x"),
    ];
    fx.extract(&fx.write("t.lzh", &lha(&entries))).unwrap();
    let mode = |name: &str| fs::metadata(fx.path("dest").join(name)).unwrap().mode() & 0o777;
    // Limited by the umask, like `usual`.
    let limited = |mode| mode & (usual | 0o111 & (usual >> 2));
    assert_eq!(
        (mode("777"), mode("755"), mode("no")),
        (limited(0o777), limited(0o755), usual)
    );

    let fx = Fixture::new();
    fx.extract(&fx.archive(ArchiveFormat::Iso)).unwrap();
    assert_eq!(
        fs::metadata(fx.path("dest/empty")).unwrap().mode() & 0o777,
        usual
    );
    assert_eq!(
        fs::metadata(fx.path("dest/dir1")).unwrap().mode() & 0o700,
        0o700
    );
}

/// Sparse files have holes, and here one is at the end.
#[test]
fn writes_the_holes_of_sparse_files() {
    const LEN: u64 = 128 * 1024 * 1024;
    for name in ["t.tar.xz", "t.tar.bz2"] {
        let fx = Fixture::new();
        fs::create_dir(fx.path("src")).unwrap();
        let mut file = File::create(fx.path("src/sparse")).unwrap();
        for at in [LEN / 4, LEN / 2] {
            file.seek(SeekFrom::Start(at)).unwrap();
            file.write_all(&noise(5000)).unwrap();
        }
        file.set_len(LEN).unwrap();
        drop(file);
        let archive = fx.tar(name);
        // Without this, the test proves nothing.
        let mut plain_tar = Command::new("/usr/bin/tar");
        run(plain_tar
            .arg("-cf")
            .arg(fx.path("plain.tar"))
            .arg("-C")
            .arg(fx.path("src"))
            .arg("."));
        assert!(
            fs::metadata(fx.path("plain.tar")).unwrap().len() < LEN / 4,
            "not sparse"
        );

        let listing = list(&archive);
        assert_eq!(names(&listing), ["sparse"]);
        assert_eq!(listing.entries[0].size, LEN);
        assert_eq!(fx.test(&archive).unwrap().bytes_verified, LEN);
        fx.extract(&archive).unwrap();
        assert!(fx.dest() == tree(&fx.path("src")), "{name}");
    }
}

/// libarchive gives the second of two files with the same data as a link to the first.
#[test]
fn a_file_that_shares_its_data_in_an_iso_can_be_extracted_alone() {
    let fx = Fixture::new();
    let first = fx.write("src/a.txt", FILE1.as_bytes());
    fs::hard_link(first, fx.path("src/b.txt")).unwrap();
    let archive = fx.path("t.iso");
    let mut tar = Command::new("/usr/bin/tar");
    run(tar
        .args(["--format", "iso9660", "-cf"])
        .arg(&archive)
        .arg("-C")
        .arg(fx.path("src"))
        .arg("."));
    let sizes: Vec<u64> = list(&archive).entries.iter().map(|e| e.size).collect();
    assert_eq!(sizes, [FILE1.len() as u64; 2]);
    for name in ["a.txt", "b.txt"] {
        let summary = fx.extract_with(&archive, &[name], None).unwrap();
        assert_eq!(summary.skipped, []);
        assert_eq!(fx.dest()[name], FILE1.as_bytes());
        let preview = preview_entry(&archive, name, None).unwrap();
        assert!(matches!(preview, PreviewContent::Text { text, .. } if text == FILE1));
    }
    fs::remove_dir_all(fx.path("dest")).unwrap();
    fx.extract(&archive).unwrap();
    assert_eq!(fx.dest(), tree(&fx.path("src")));
}

// ---- Names ----

#[test]
fn names_in_other_encodings_are_kept() {
    // Marked with their encoding, so they are exact.
    let fx = Fixture::new();
    let summary = fx.extract(&sample("lha_filename_cp932.lzh")).unwrap();
    assert_eq!(
        fx.dest().into_keys().collect::<Vec<_>>(),
        ["漢字.txt", "表.txt"]
    );
    assert_eq!(summary.skipped, []);

    let fx = Fixture::new();
    let summary = fx.extract(&sample("lha_filename_utf16.lzh")).unwrap();
    let names: Vec<String> = fx.dest().keys().map(|n| plain(n)).collect();
    assert!(names.contains(&"ÜÖÄüöä/テスト.txt".to_owned()), "{names:?}");
    assert_eq!(names.len(), 6);
    assert_eq!(summary.skipped, []);

    // Not marked. They are read as Windows-1252, and that is reported.
    let lha_files = [
        lha_file(b"\xe4\x80.txt", b"1"),
        lha_file(b"\x81\x8d.txt", b"2"),
    ];
    let cab_files: [(&[u8], u16, &[u8]); 2] =
        [(b"\xe4\x80.txt", 0x20, b"1"), (b"\x81\x8d.txt", 0x20, b"2")];
    let regular = tar::EntryType::Regular;
    let tar = tar_of(&[
        tar_entry(b"\xe4\x80.txt", regular, b"", b"1"),
        tar_entry(b"\x81\x8d.txt", regular, b"", b"2"),
    ]);
    for (file, data) in [
        ("t.lzh", lha(&lha_files)),
        ("t.cab", cab(&cab_files, 0)),
        ("t.tar.xz", Fixture::new().compress(ArchiveFormat::Xz, &tar)),
    ] {
        let fx = Fixture::new();
        let archive = fx.write(file, &data);
        let summary = fx.extract(&archive).unwrap();
        let dest: BTreeMap<String, Vec<u8>> = fx
            .dest()
            .into_iter()
            .map(|(name, data)| (plain(&name), data))
            .collect();
        assert_eq!(dest.len(), 2, "{file}: {:?}", dest.keys());
        assert_eq!(dest["ä€.txt"], b"1", "{file}: {:?}", dest.keys());
        assert_eq!(dest["\u{81}\u{8d}.txt"], b"2", "{file}");
        assert_eq!(summary.skipped.len(), 2, "{file}: {:?}", summary.skipped);
        // The names of the listing can be selected.
        let listed = list(&archive).entries[0].path.clone();
        let one = Fixture::new();
        assert_eq!(
            one.extract_with(&archive, &[&listed], None)
                .unwrap()
                .files_processed,
            1
        );
        assert!(fx.test(&archive).unwrap().ok);
    }

    let fx = Fixture::new();
    let summary = fx.extract(&sample("cab_filename_cp932.cab")).unwrap();
    assert_eq!(summary.files_processed, 2);
    assert_eq!(summary.skipped.len(), 2);

    // Every byte is kept, also through the detour that LHA takes.
    let bytes: Vec<u8> = (0xa1..=0xff).collect();
    let expected: String = bytes
        .iter()
        .map(|b| char::from(*b))
        .chain(".x".chars())
        .collect();
    let listing = list(&fx.write(
        "t.lzh",
        &lha(&[lha_file(&[&bytes[..], b".x"].concat(), b"")]),
    ));
    assert_eq!(listing.entries[0].path, expected);

    // Valid UTF-8 without a mark is UTF-8.
    let fx = Fixture::new();
    let summary = fx
        .extract(&fx.write("t.lzh", &lha(&[lha_file("Ää.txt".as_bytes(), b"")])))
        .unwrap();
    assert_eq!(
        fx.dest().keys().map(|n| plain(n)).collect::<Vec<_>>(),
        ["Ää.txt"]
    );
    assert_eq!(summary.skipped, []);
}

#[test]
fn a_cab_name_with_bad_utf8_is_not_lost() {
    let fx = Fixture::new();
    let archive = fx.write(
        "t.cab",
        &cab(&[(b"\xe4.txt", 0xa0, b"1"), (b"b", 0x20, b"2")], 0),
    );
    let summary = fx.extract(&archive).unwrap();
    let dest = fx.dest();
    assert_eq!(dest.len(), 2, "{dest:?}");
    assert!(dest.values().any(|data| data == b"1"));
    assert_eq!(summary.skipped.len(), 1);
}

#[test]
fn the_locale_of_the_process_and_thread_stay() {
    unsafe extern "C" {
        fn setlocale(category: i32, locale: *const i8) -> *const i8;
        fn uselocale(locale: *mut u8) -> *mut u8;
    }
    const LC_ALL: i32 = 0;
    let now = || unsafe {
        let name = std::ffi::CStr::from_ptr(setlocale(LC_ALL, std::ptr::null()).cast());
        (name.to_owned(), uselocale(std::ptr::null_mut()))
    };
    let before = now();
    names_in_other_encodings_are_kept();
    assert_eq!(now(), before);
}

// ---- Untrusted archives ----

#[test]
fn malicious_tar_xz_cannot_escape() {
    let link = tar::EntryType::Symlink;
    let hard = tar::EntryType::Link;
    let entry = |name: &str, kind, to: &str| tar_entry(name.as_bytes(), kind, to.as_bytes(), b"");
    let fx = Fixture::new();
    fx.write("secret", b"secret");
    for name in ["../evil", "/tmp/evil", "a/../../evil"] {
        let data = fx.compress(
            ArchiveFormat::Xz,
            &tar_of(&[tar_file("ok", b"x"), tar_file(name, b"x")]),
        );
        let archive = fx.write("t.tar.xz", &data);
        let res = fx.extract(&archive);
        assert!(
            matches!(res, Err(RustyRarError::UnsafePath { .. })),
            "{name}: {res:?}"
        );
        assert!(fx.test(&archive).is_err(), "{name}");
        assert!(!fx.path("dest").exists(), "{name}");
    }
    let outside = fx.path("");
    let data = tar_of(&[
        entry("up", link, ".."),
        tar_file("up/evil", b"x"),
        entry("abs", link, outside.to_str().unwrap()),
        entry("x", link, "."),
        entry("y", link, "x/.."),
        entry("hard", hard, "../secret"),
    ]);
    let archive = fx.write("t.tar.xz", &fx.compress(ArchiveFormat::Xz, &data));
    let summary = fx.extract(&archive).unwrap();
    assert!(!fx.path("evil").exists());
    assert_eq!(fs::read(fx.path("secret")).unwrap(), b"secret");
    assert_eq!(
        fx.dest().into_keys().collect::<Vec<_>>(),
        ["up", "up/evil", "x"]
    );
    assert_eq!(summary.skipped.len(), 4, "{:?}", summary.skipped);
}

#[test]
fn malicious_lha_and_cab_cannot_escape() {
    let fx = Fixture::new();
    let link = LhaEntry {
        name: b"up|..",
        method: b"-lhd-",
        data: b"",
        mode: Some(0o120_777),
    };
    for (name, data) in [
        ("t.lzh", lha(&[lha_file(b"..\\evil", b"x")])),
        ("t.lzh", lha(&[lha_file(b"C:\\evil", b"x")])),
        ("t.cab", cab(&[(b"..\\evil", 0x20, b"x")], 0)),
        ("t.cab", cab(&[(b"\\evil", 0x20, b"x")], 0)),
    ] {
        let res = fx.extract(&fx.write(name, &data));
        assert!(
            matches!(res, Err(RustyRarError::UnsafePath { .. })),
            "{name}: {res:?}"
        );
        assert!(!fx.path("dest").exists() && !fx.path("evil").exists());
    }
    let summary = fx
        .extract(&fx.write("t.lzh", &lha(&[link, lha_file(b"a", b"x")])))
        .unwrap();
    assert_eq!(fx.dest().into_keys().collect::<Vec<_>>(), ["a"]);
    assert_eq!(summary.skipped.len(), 1);
}

#[test]
fn unsupported_methods_are_refused_before_anything_changes() {
    let old = LhaEntry {
        name: b"b",
        method: b"-lh1-",
        data: b"xyz",
        mode: None,
    };
    let larc = LhaEntry {
        name: b"b",
        method: b"-lz5-",
        data: b"xyz",
        mode: None,
    };
    for (name, method, data) in [
        ("t.lzh", "LH1", lha(&[lha_file(b"a", b"x"), old])),
        ("t.lzh", "LZ5", lha(&[lha_file(b"a", b"x"), larc])),
        ("t.cab", "Quantum", cab(&[(b"a", 0x20, b"x")], 2)),
    ] {
        let fx = Fixture::new();
        fx.write("dest/a", b"mine");
        let archive = fx.write(name, &data);
        let asked = |_: &Path| -> ConflictChoice { panic!("asked before the check") };
        for error in [
            fx.extract_with(&archive, &[], Some(&asked)).unwrap_err(),
            fx.test(&archive).unwrap_err(),
        ] {
            assert!(
                matches!(error, RustyRarError::UnsupportedFormat(_)),
                "{error:?}"
            );
            assert!(error.to_string().contains(method), "{error}");
        }
        assert_eq!(fx.dest().len(), 1);
        // It can still be looked into, and the rest can be extracted.
        assert!(!list(&archive).entries.is_empty());
        if name == "t.lzh" {
            fx.extract_with(&archive, &["a"], None).unwrap();
        }
    }
}

/// The decoder would use as much memory as the header says, here 4 GB.
#[test]
fn an_xz_that_needs_too_much_memory_is_refused() {
    let fx = Fixture::new();
    let good = fx.compress(ArchiveFormat::Xz, FILE1.as_bytes());
    let mut huge = good.clone();
    let end = 12 + (usize::from(huge[12]) + 1) * 4;
    let dictionary = (14..end)
        .find(|at| huge[*at..].starts_with(&[0x21, 1]))
        .unwrap()
        + 2;
    huge[dictionary] = 40;
    let checksum = crc32fast::hash(&huge[12..end - 4]);
    huge[end - 4..end].copy_from_slice(&checksum.to_le_bytes());
    let archive = fx.write("t.xz", &huge);
    let asked = |_: &Path| -> ConflictChoice { panic!("asked before the check") };
    fx.write("dest/t", b"mine");
    let res = fx.extract_with(&archive, &[], Some(&asked));
    assert!(
        matches!(res, Err(RustyRarError::UnsupportedFormat(_))),
        "{res:?}"
    );
    // Also when it is not in the first stream.
    fx.write("t.xz", &[good, huge].concat());
    assert!(matches!(
        fx.test(&archive),
        Err(RustyRarError::UnsupportedFormat(_))
    ));
    assert_eq!(fx.dest().len(), 1);

    let several = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/two-streams.xz");
    assert_eq!(fx.test(&several).unwrap().bytes_verified, 73_000);
}

/// A header may claim any size, here of a folder of 1 GB.
#[test]
fn a_huge_header_is_refused() {
    let fx = Fixture::new();
    let mut data = vec![4, 0];
    data.extend(b"-lh0-");
    data.extend([0; 12]);
    data.extend([0x20, 3, 0, 0, b'U']);
    data.extend(1_500_000_000u32.to_le_bytes());
    data.extend(1_000_000_000u32.to_le_bytes());
    let archive = fx.write("t.lzh", &data);
    File::options()
        .write(true)
        .open(&archive)
        .unwrap()
        .set_len(1_600_000_000)
        .unwrap();
    let error = list_archive(&archive, None).unwrap_err();
    assert!(matches!(error, RustyRarError::Damaged(_)), "{error:?}");
    assert!(error.to_string().contains("too large"), "{error}");
}

// ---- Damage ----

#[test]
fn truncated_archive_is_an_error() {
    for format in FORMATS {
        let fx = Fixture::new();
        let whole = fs::read(fx.archive(format)).unwrap();
        // An ISO ends with padding, and LHA with a mark that many programs leave out.
        let last = match format {
            ArchiveFormat::Iso => {
                let data = noise(100_000);
                whole.windows(64).position(|w| w == &data[..64]).unwrap() + data.len() - 1
            }
            ArchiveFormat::Lha => whole.len() - 2,
            _ => whole.len() - 1,
        };
        let step = (last / 40).max(1);
        for len in (0..last).step_by(step).chain([last]) {
            let name = format!("cut/t.{}", format.extension());
            let archive = fx.write(&name, &whole[..len]);
            // An LHA file can end after any entry.
            if format == ArchiveFormat::Lha && fx.test(&archive).is_ok() {
                assert!((1..6).contains(&list(&archive).entries.len()), "{len}");
                continue;
            }
            for error in [
                fx.extract(&archive).unwrap_err(),
                fx.test(&archive).unwrap_err(),
            ] {
                assert!(
                    matches!(error, RustyRarError::Damaged(_)),
                    "{format:?} {len}: {error:?}"
                );
            }
            assert!(!fx.path("dest").exists(), "{format:?} {len}");
        }
    }
}

/// Change every byte in turn. What has checksums must report it or give the same content.
#[test]
fn damage_is_never_a_success() {
    let small_tar = tar_of(&[tar_file("a.txt", FILE1.as_bytes()), tar_file("b.txt", b"b")]);
    for (name, format, content) in [
        ("t.bz2", ArchiveFormat::Bz2, FILE1.as_bytes()),
        ("t.xz", ArchiveFormat::Xz, FILE1.as_bytes()),
        ("t.tar.bz2", ArchiveFormat::Bz2, &small_tar),
        ("t.tar.xz", ArchiveFormat::Xz, &small_tar),
    ] {
        let fx = Fixture::new();
        let whole = fx.compress(format, content);
        fx.extract(&fx.write(name, &whole)).unwrap();
        let good = fx.dest();
        fs::remove_dir_all(fx.path("dest")).unwrap();
        for at in 0..whole.len() {
            let mut damaged = whole.clone();
            damaged[at] ^= 0x55;
            let archive = fx.write(name, &damaged);
            match fx.extract(&archive) {
                Ok(_) => {
                    assert!(fx.dest() == good, "{name}: byte {at}");
                    fs::remove_dir_all(fx.path("dest")).unwrap();
                }
                Err(error) => {
                    assert!(
                        matches!(error, RustyRarError::Damaged(_)),
                        "{name}: byte {at}: {error:?}"
                    );
                }
            }
            assert!(!fx.path("dest").exists(), "{name}: byte {at}");
        }
    }
}

/// Names, dates and modes have no checksum everywhere, so only the content is compared.
#[test]
fn damaged_content_of_lha_and_cab_is_an_error() {
    for name in [
        "lha_header0.lzh",
        "lha_header2.lzh",
        "cab_1.cab",
        "cab_2.cab",
        "cab_3.cab",
    ] {
        let whole = fs::read(sample(name)).unwrap();
        let contents = |fx: &Fixture| -> Vec<Vec<u8>> {
            let files = walkdir::WalkDir::new(fx.path("dest"))
                .into_iter()
                .map(|e| e.unwrap());
            let mut data: Vec<_> = files
                .filter(|e| e.file_type().is_file())
                .map(|e| fs::read(e.path()).unwrap())
                .collect();
            data.sort();
            data
        };
        let fx = Fixture::new();
        fx.extract(&sample(name)).unwrap();
        let good = contents(&fx);
        for at in 0..whole.len() {
            let fx = Fixture::new();
            let mut damaged = whole.clone();
            damaged[at] ^= 0x55;
            let archive = fx.write(name, &damaged);
            match fx.extract(&archive) {
                Ok(summary) if contents(&fx) != good => {
                    // A name that is not valid any more, or a link that leads out, is reported.
                    assert!(!summary.skipped.is_empty(), "{name}: byte {at}");
                }
                Ok(_) => {}
                Err(_) => assert!(!fx.path("dest").exists(), "{name}: byte {at}"),
            }
        }
    }
}

#[test]
fn all_joined_streams_are_read() {
    for (format, ext) in [(ArchiveFormat::Bz2, "bz2"), (ArchiveFormat::Xz, "xz")] {
        let fx = Fixture::new();
        let (one, two) = (fx.compress(format, b"one "), fx.compress(format, b"two"));
        let empty = fx.compress(format, b"");
        let archive = fx.write(&format!("t.{ext}"), &[&one[..], &empty, &two].concat());
        fx.extract(&archive).unwrap();
        assert_eq!(fx.dest()["t"], b"one two");
        assert_eq!(fx.test(&archive).unwrap().bytes_verified, 7);

        // Damage in the second stream must not look like the end of the file.
        for at in 0..two.len() {
            let mut damaged = two.clone();
            damaged[at] ^= 0x55;
            let archive = fx.write(&format!("t.{ext}"), &[&one[..], &damaged].concat());
            assert!(fx.test(&archive).is_err(), "{ext}: byte {at}");
        }
        for len in 1..two.len() {
            let archive = fx.write(&format!("t.{ext}"), &[&one[..], &two[..len]].concat());
            assert!(fx.test(&archive).is_err(), "{ext}: {len} bytes");
        }

        // A TAR over several streams, and a damaged stream after its end.
        let tar = tar_of(&[tar_file("a", &noise(3000))]);
        let (start, end) = tar.split_at(1000);
        let mut joined = [fx.compress(format, start), fx.compress(format, end)].concat();
        let archive = fx.write(&format!("t.tar.{ext}"), &joined);
        fs::remove_dir_all(fx.path("dest")).unwrap();
        fx.extract(&archive).unwrap();
        assert_eq!(fx.dest()["a"], noise(3000));
        let mut last = fx.compress(format, &noise(3000));
        let middle = last.len() / 2;
        last[middle] ^= 1;
        joined.extend(last);
        fx.write(&format!("t.tar.{ext}"), &joined);
        assert!(
            fx.extract(&archive).is_err() && fx.test(&archive).is_err(),
            "{ext}"
        );
    }
}

#[test]
fn an_empty_stream_makes_an_empty_file() {
    for (format, name) in [(ArchiveFormat::Bz2, "t.bz2"), (ArchiveFormat::Xz, "t.xz")] {
        let fx = Fixture::new();
        let archive = fx.write(name, &fx.compress(format, b""));
        fx.extract(&archive).unwrap();
        assert_eq!(fx.dest()["t"], b"");
        assert!(fx.test(&archive).unwrap().ok);
    }
}

/// libarchive takes off as many layers as it finds, unless told otherwise.
#[test]
fn only_one_layer_of_compression_is_removed() {
    let fx = Fixture::new();
    for inner in [ArchiveFormat::Bz2, ArchiveFormat::Xz] {
        let once = fx.compress(inner, b"text");
        let archive = fx.write("t.x.bz2", &fx.compress(ArchiveFormat::Bz2, &once));
        fx.extract(&archive).unwrap();
        assert!(fx.dest()["t.x"] == once, "{inner:?}");
    }
}

#[test]
fn other_data_after_the_end_is_reported() {
    let fx = Fixture::new();
    let bz2 = fx.compress(ArchiveFormat::Bz2, b"text");
    let tar = fx.compress(ArchiveFormat::Bz2, &tar_of(&[tar_file("a", b"text")]));
    for (name, data) in [
        ("t.bz2", [&bz2[..], b"other data"].concat()),
        ("t.tar.bz2", [&tar[..], b"other data"].concat()),
        ("junk.lzh", fs::read(sample("lha_withjunk.lzh")).unwrap()),
    ] {
        let archive = fx.write(name, &data);
        let summary = fx.extract(&archive).unwrap();
        assert_eq!(summary.skipped.len(), 1, "{name}: {:?}", summary.skipped);
        assert_eq!(summary.skipped[0].path, name);
        assert_eq!(
            fx.test(&archive).unwrap().skipped,
            summary.skipped,
            "{name}"
        );
    }
    // Zeros are padding.
    let summary = fx
        .extract(&fx.write("t.bz2", &[&bz2[..], &[0; 600]].concat()))
        .unwrap();
    assert_eq!(summary.skipped, []);
    // Entries that a damaged header hides are not "other data".
    let mut hidden = lha(&[
        lha_file(b"a", b"x"),
        lha_file(b"b", b"y"),
        lha_file(b"c", b"z"),
    ]);
    let second = 2 + hidden[0] as usize + 1;
    hidden[second] = 0;
    let archive = fx.write("t.lzh", &hidden);
    assert!(fx.extract(&archive).is_err() && fx.test(&archive).is_err());
}

/// With one damaged byte, libarchive gives the same entries again and again.
#[test]
fn an_iso_that_repeats_its_entries_is_refused() {
    let fx = Fixture::new();
    fx.write("src/AAAA.TXT", b"aaaa");
    fx.write("src/BBBB.TXT", b"bbbb");
    let archive = fx.path("t.iso");
    let mut hdiutil = Command::new("/usr/bin/hdiutil");
    run(hdiutil
        .args(["makehybrid", "-quiet", "-iso", "-o"])
        .arg(&archive)
        .arg(fx.path("src")));
    let mut data = fs::read(&archive).unwrap();
    // The location of the file is in its directory record, 33 bytes before its name.
    let records: Vec<usize> = (33..data.len() - 8)
        .filter(|at| data[*at..].starts_with(b"BBBB.TXT") && matches!(data[at - 1], 8 | 10))
        .map(|at| at - 33)
        .collect();
    assert!(!records.is_empty());
    for record in records {
        data[record + 2..record + 6].fill(0);
    }
    fs::write(&archive, data).unwrap();
    let started = Instant::now();
    for error in [
        list_archive(&archive, None).unwrap_err(),
        fx.test(&archive).unwrap_err(),
        fx.extract(&archive).unwrap_err(),
        preview_entry(&archive, "missing", None).unwrap_err(),
    ] {
        assert!(matches!(error, RustyRarError::Damaged(_)), "{error:?}");
        assert!(error.to_string().contains("repeat"), "{error}");
    }
    assert!(!fx.path("dest").exists());
    assert!(started.elapsed() < Duration::from_secs(5));
}

/// The numbers in the file table of a CAB have no checksum, but they must fit the data.
#[test]
fn a_cab_whose_table_does_not_fit_its_data_is_refused() {
    let whole = fs::read(sample("cab_1.cab")).unwrap();
    let last = whole.windows(10).position(|w| w == b"dir2\\file2").unwrap() - 16;
    let with = |at: usize, value: &[u8]| {
        let mut data = whole.clone();
        data[at..at + value.len()].copy_from_slice(value);
        data
    };
    let fx = Fixture::new();
    for (case, data) in [
        ("smaller", with(last, &[78 - 20])),
        ("larger", with(last, &[78 + 20])),
        ("one file less", with(28, &[2])),
        ("one file more", with(28, &[4])),
        ("another offset", with(last + 4, &[60 + 7])),
        ("no such folder", with(last + 8, &[1])),
    ] {
        let archive = fx.write("t.cab", &data);
        let asked = |_: &Path| -> ConflictChoice { panic!("asked before the check") };
        fx.write("dest/dir1/file1", b"mine");
        for error in [
            fx.extract_with(&archive, &[], Some(&asked)).unwrap_err(),
            fx.test(&archive).unwrap_err(),
        ] {
            assert!(
                matches!(error, RustyRarError::Damaged(_)),
                "{case}: {error:?}"
            );
        }
        assert_eq!(fx.dest().len(), 2, "{case}");
    }
    for (case, data) in [
        ("from another one", with(last + 8, &[0xfd, 0xff])),
        ("into another one", with(last + 8, &[0xfe, 0xff])),
        ("next", with(30, &[2])),
        ("previous", with(30, &[1])),
    ] {
        let archive = fx.write("t.cab", &data);
        for error in [
            list_archive(&archive, None).unwrap_err(),
            fx.extract(&archive).unwrap_err(),
            fx.test(&archive).unwrap_err(),
            preview_entry(&archive, "empty", None).unwrap_err(),
        ] {
            assert!(
                matches!(error, RustyRarError::UnsupportedFormat(_)),
                "{case}: {error}"
            );
            assert!(error.to_string().contains("several"), "{case}: {error}");
        }
    }
}

/// A number alone does not say that a part is missing.
#[test]
fn a_numbered_cab_without_neighbours_is_not_called_split() {
    let mut data = fs::read(sample("cab_1.cab")).unwrap();
    data[34] = 1;
    let fx = Fixture::new();
    let archive = fx.write("t.cab", &data);
    for error in [
        list_archive(&archive, None).unwrap_err(),
        fx.extract(&archive).unwrap_err(),
        fx.test(&archive).unwrap_err(),
        preview_entry(&archive, "empty", None).unwrap_err(),
    ] {
        assert!(
            matches!(error, RustyRarError::UnsupportedFormat(_)),
            "{error}"
        );
        assert!(error.to_string().contains("number 2 of a set"), "{error}");
    }
    assert!(fx.dest().is_empty());
}

#[test]
fn an_lha_without_entries_needs_an_end_mark() {
    let fx = Fixture::new();
    let empty = fx.write("t.lzh", b"");
    assert!(fx.test(&empty).is_err() && fx.extract(&empty).is_err());
    let error = list_archive(&empty, None).unwrap_err().to_string();
    assert!(error.contains("empty"), "{error}");
    let marked = fx.write("t.lzh", &lha(&[]));
    assert!(fx.test(&marked).unwrap().ok);
}

/// Two TAR files in one stream: only the first is read, and that is said.
#[test]
fn data_after_the_end_of_a_tar_is_reported() {
    let first = tar_of(&[tar_file("a.txt", b"a")]);
    let second = tar_of(&[tar_file("b.txt", b"b")]);
    for (format, name) in [
        (ArchiveFormat::Xz, "t.tar.xz"),
        (ArchiveFormat::Bz2, "t.tar.bz2"),
    ] {
        let big = noise(500_000);
        for (rest, reports) in [
            (&second[..], 1),
            (b"junk", 1),
            (&big[..], 1),
            (&[0; 500_000], 0),
            (b"", 0),
        ] {
            let fx = Fixture::new();
            let archive = fx.write(name, &fx.compress(format, &[&first[..], rest].concat()));
            let summary = fx.extract(&archive).unwrap();
            assert_eq!(
                summary.skipped.len(),
                reports,
                "{name}: {:?}",
                summary.skipped
            );
            assert!(summary.skipped.iter().all(|s| s.path == name));
        }
        // Zeros first, so that the rest is far from the end mark.
        let fx = Fixture::new();
        let data = [&first[..], &vec![0; 400_000], b"x"].concat();
        let summary = fx
            .extract(&fx.write(name, &fx.compress(format, &data)))
            .unwrap();
        assert_eq!(summary.skipped.len(), 1, "{name}");
    }
}

#[test]
fn a_missing_end_mark_of_a_tar_is_reported() {
    let entries = [
        tar_file("a.txt", b"a"),
        tar_file("b.txt", &[7; 512]),
        tar_file("c.txt", b""),
    ];
    for (format, name) in [
        (ArchiveFormat::Xz, "t.tar.xz"),
        (ArchiveFormat::Bz2, "t.tar.bz2"),
    ] {
        for count in 1..=entries.len() {
            for (zeros, reports) in [(0, 1), (512, 0), (1024, 0), (10_240, 0)] {
                let fx = Fixture::new();
                let data = [&entries[..count].concat()[..], &vec![0; zeros]].concat();
                let archive = fx.write(name, &fx.compress(format, &data));
                let summary = fx.extract(&archive).unwrap();
                let case = format!(
                    "{name}, {count} entries, {zeros} zeros: {:?}",
                    summary.skipped
                );
                assert_eq!(summary.files_processed, count as u64, "{case}");
                assert_eq!(summary.skipped.len(), reports, "{case}");
                let is_right = |s: &rustyrar_core::SkippedEntry| {
                    s.path == name && s.reason.contains("no end mark")
                };
                assert!(summary.skipped.iter().all(is_right), "{case}");
                assert_eq!(
                    fx.test(&archive).unwrap().skipped,
                    summary.skipped,
                    "{case}"
                );
            }
        }
    }
}

/// `tar` of macOS stores a resource fork in the header of its file. libarchive reads headers of at most
/// 1 MB, and its own text about that has a placeholder for the size.
#[test]
fn attributes_that_are_too_large_for_libarchive_are_a_clear_error() {
    let tar = |count: usize, len: usize| {
        let mut record = format!("{len} LIBARCHIVE.xattr.x=").into_bytes();
        record.resize(len - 1, b'A');
        record.push(b'\n');
        let header = tar_entry(
            b"PaxHeader/a",
            tar::EntryType::XHeader,
            b"",
            &record.repeat(count),
        );
        tar_of(&[header, tar_file("a", b"text")])
    };
    // One that is too large, and too many.
    let (one, many) = (tar(1, 1_100_000), tar(30, 500_000));
    for (format, name, tar) in [
        (ArchiveFormat::Xz, "t.tar.xz", &one),
        (ArchiveFormat::Bz2, "t.tar.bz2", &one),
        (ArchiveFormat::Xz, "t.tar.xz", &many),
    ] {
        let fx = Fixture::new();
        let archive = fx.write(name, &fx.compress(format, tar));
        for error in [
            list_archive(&archive, None).unwrap_err(),
            fx.test(&archive).unwrap_err(),
            fx.extract(&archive).unwrap_err(),
            preview_entry(&archive, "a", None).unwrap_err(),
        ] {
            let text = error.to_string();
            assert!(
                matches!(error, RustyRarError::UnsupportedFormat(_)),
                "{error:?}"
            );
            assert!(
                text.contains("attributes that are too large") && !text.contains('%'),
                "{text}"
            );
        }
    }
}

/// A disc can have two lists of files. libarchive reads only the older one.
#[test]
fn an_iso_that_also_has_udf_is_reported() {
    let fx = Fixture::new();
    fx.write("src/README.TXT", b"readme");
    fx.write("src/FILM.BIN", b"film");
    let hybrid = |name: &str, args: &[&str]| {
        let mut hdiutil = Command::new("/usr/bin/hdiutil");
        let hdiutil = hdiutil.args(["makehybrid", "-quiet", "-udf"]).args(args);
        run(hdiutil.arg("-o").arg(fx.path(name)).arg(fx.path("src")));
        fx.path(name)
    };
    let film = fx.path("src/FILM.BIN");
    let both = hybrid("both.iso", &["-iso", "-hide-iso", film.to_str().unwrap()]);
    let listing = list(&both);
    assert_eq!(names(&listing), ["README.TXT"]);
    assert!(
        listing.format_label.contains("UDF"),
        "{}",
        listing.format_label
    );
    let summary = fx.extract(&both).unwrap();
    assert_eq!(summary.skipped.len(), 1, "{:?}", summary.skipped);
    assert_eq!(summary.skipped[0].path, "both.iso");
    assert!(summary.skipped[0].reason.contains("UDF"));
    let tested = fx.test(&both).unwrap();
    assert!(tested.ok);
    assert_eq!(tested.skipped, summary.skipped);

    // Also under a name that does not tell the format.
    let only = hybrid("only.iso", &[]);
    fs::copy(&only, fx.path("disc")).unwrap();
    for archive in [only, fx.path("disc")] {
        for error in [
            list_archive(&archive, None).unwrap_err(),
            fx.test(&archive).unwrap_err(),
            fx.extract(&archive).unwrap_err(),
            preview_entry(&archive, "README.TXT", None).unwrap_err(),
        ] {
            assert!(error.to_string().contains("UDF"), "{error}");
        }
    }
}

// ---- Cancel, pause and progress ----

#[test]
fn cancel_leaves_nothing() {
    for format in FORMATS {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        fx.cancel.cancel();
        assert!(
            matches!(fx.extract(&archive), Err(RustyRarError::Cancelled)),
            "{format:?}"
        );
        assert!(
            matches!(fx.test(&archive), Err(RustyRarError::Cancelled)),
            "{format:?}"
        );
        assert!(!fx.path("dest").exists(), "{format:?}");
    }
    // With the last entry, when others are finished.
    for format in [
        ArchiveFormat::TarXz,
        ArchiveFormat::Iso,
        ArchiveFormat::Cab,
        ArchiveFormat::Lha,
    ] {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        let last = list(&archive)
            .entries
            .iter()
            .rfind(|e| !e.is_dir)
            .unwrap()
            .path
            .clone();
        fx.write(&format!("dest/{last}"), b"mine");
        let before = fx.dest();
        let ask = |_: &Path| {
            fx.cancel.cancel();
            ConflictChoice::Replace
        };
        let res = fx.extract_with(&archive, &[], Some(&ask));
        assert!(
            matches!(res, Err(RustyRarError::Cancelled)),
            "{format:?}: {res:?}"
        );
        assert!(fx.tracker.snapshot().files_done > 0, "{format:?}");
        assert!(fx.dest() == before, "{format:?}");
    }
}

/// A TAR with 4 GB of zeros and then a small file. Going through it takes seconds.
fn big_tar(fx: &Fixture, ext: &str) -> PathBuf {
    let archive = fx.path(&format!("big.tar.{ext}"));
    let mut head = tar_file("zeros", b"");
    let mut header = tar::Header::new_ustar();
    header.as_mut_bytes().copy_from_slice(&head[..512]);
    header.set_size(4 << 30);
    header.set_cksum();
    head.copy_from_slice(header.as_bytes());
    let option = if ext == "xz" { "-cJf" } else { "-cjf" };
    let mut plain = File::create(fx.path("big")).unwrap();
    plain.write_all(&head).unwrap();
    plain.set_len(512 + (4 << 30)).unwrap();
    // One stream of 64 MB, joined 64 times, instead of compressing it all.
    let zeros = fx.path("zeros");
    File::create(&zeros).unwrap().set_len(64 << 20).unwrap();
    let mut tar = Command::new("/usr/bin/tar");
    run(tar
        .args(["--format", "raw", option])
        .arg(fx.path("part"))
        .arg("-C")
        .arg(fx.path(""))
        .arg("zeros"));
    let format = if ext == "xz" {
        ArchiveFormat::Xz
    } else {
        ArchiveFormat::Bz2
    };
    let mut data = fx.compress(format, &head);
    let part = fs::read(fx.path("part")).unwrap();
    for _ in 0..64 {
        data.extend(&part);
    }
    data.extend(fx.compress(format, &tar_of(&[tar_file("last", b"x")])));
    fs::write(&archive, data).unwrap();
    archive
}

#[test]
fn cancel_and_pause_react_while_an_entry_is_skipped() {
    for ext in ["xz", "bz2"] {
        let fx = Fixture::new();
        let archive = big_tar(&fx, ext);
        std::thread::scope(|scope| {
            let work = scope.spawn(|| {
                let res = fx.extract_with(&archive, &["last"], None);
                (res, Instant::now())
            });
            std::thread::sleep(Duration::from_millis(150));
            fx.cancel.pause();
            std::thread::sleep(Duration::from_millis(100));
            let paused_at = fx.tracker.snapshot().percent;
            std::thread::sleep(Duration::from_millis(200));
            assert_eq!(
                fx.tracker.snapshot().percent,
                paused_at,
                "{ext}: goes on while paused"
            );
            assert!(!work.is_finished(), "{ext}: finished before the cancel");
            let cancelled = Instant::now();
            fx.cancel.cancel();
            let (res, ended) = work.join().unwrap();
            assert!(
                matches!(res, Err(RustyRarError::Cancelled)),
                "{ext}: {res:?}"
            );
            let took = ended.duration_since(cancelled);
            assert!(took < Duration::from_millis(500), "{ext}: {took:?}");
        });
        assert!(!fx.path("dest").exists());
    }
}

#[test]
fn progress_moves_and_ends_at_100_percent() {
    for format in FORMATS {
        let events: Arc<Mutex<Vec<ProgressEvent>>> = Arc::default();
        let mut fx = Fixture::new();
        let archive = match format {
            // Big enough to see it move.
            ArchiveFormat::Bz2 | ArchiveFormat::Xz => {
                fx.write("t.bin", &fx.compress(format, &noise(6_000_000)).repeat(10))
            }
            _ => fx.archive(format),
        };
        let seen = events.clone();
        fx.tracker = ProgressTracker::new("extract", 0, 0, move |e| seen.lock().unwrap().push(e));
        fx.extract(&archive).unwrap();
        let events = events.lock().unwrap();
        let percents: Vec<f64> = events.iter().map(|e| e.percent).collect();
        assert!(percents.is_sorted(), "{format:?}: {percents:?}");
        assert_eq!(percents.last(), Some(&100.0), "{format:?}");
        if matches!(format, ArchiveFormat::Bz2 | ArchiveFormat::Xz) {
            let between = percents.iter().filter(|p| **p > 1.0 && **p < 99.0).count();
            assert!(between > 0, "{format:?}: {percents:?}");
        }
    }
}

#[test]
fn many_threads_can_read_at_once() {
    std::thread::scope(|scope| {
        for _ in 0..16 {
            scope.spawn(|| {
                for name in ["lha_header0.lzh", "lha_header2.lzh", "cab_3.cab"] {
                    Fixture::new().test(&sample(name)).unwrap();
                }
            });
        }
    });
}

// ---- What a listing tells ----

/// The kind and the target of the link `path`.
fn link<'a>(listing: &'a ArchiveListing, path: &str) -> (Option<LinkKind>, Option<&'a str>) {
    let entry = listing
        .entries
        .iter()
        .find(|e| e.path == path)
        .unwrap_or_else(|| panic!("no '{path}'"));
    (entry.link_kind, entry.link_target.as_deref())
}

const SYMBOLIC: Option<LinkKind> = Some(LinkKind::Symbolic);
const HARD: Option<LinkKind> = Some(LinkKind::Hard);

#[test]
fn the_size_in_a_bz2_is_unknown() {
    let fx = Fixture::new();
    let listing = list(&fx.archive(ArchiveFormat::Bz2));
    let entry = &listing.entries[0];
    assert!(entry.size_unknown && listing.sizes_incomplete);
    assert_eq!((entry.size, entry.ratio), (listing.archive_size, None));
}

#[test]
fn the_size_in_other_formats_is_known() {
    for format in FORMATS
        .into_iter()
        .filter(|format| *format != ArchiveFormat::Bz2)
    {
        let fx = Fixture::new();
        let listing = list(&fx.archive(format));
        assert!(!listing.sizes_incomplete, "{format:?}");
        assert!(
            listing.entries.iter().all(|e| !e.size_unknown),
            "{format:?}"
        );
        assert!(
            listing.entries.iter().any(|e| e.size == FILE1.len() as u64),
            "{format:?}"
        );
    }
}

#[test]
fn an_xz_tells_its_size_in_its_index() {
    let fx = Fixture::new();
    let size_of = |data: &[u8]| {
        let listing = list(&fx.write("a.xz", data));
        let entry = &listing.entries[0];
        assert_eq!(entry.size_unknown, listing.sizes_incomplete);
        assert_eq!(entry.ratio.is_none(), entry.size_unknown || entry.size == 0);
        if entry.size_unknown {
            assert_eq!(entry.size, data.len() as u64);
        }
        (!entry.size_unknown).then_some(entry.size)
    };
    let content = [vec![0; 3_000_000], noise(200_000)].concat();
    let one = fx.compress(ArchiveFormat::Xz, &content);
    let size = content.len() as u64;
    assert_eq!(size_of(&one), Some(size));
    assert_eq!(size_of(&[&one[..], &one].concat()), Some(2 * size));
    assert_eq!(
        size_of(&[&one[..], &[0; 8], &one, &[0; 4]].concat()),
        Some(2 * size)
    );
    assert_eq!(size_of(&fx.compress(ArchiveFormat::Xz, b"")), Some(0));

    // More zeros than one read takes, and more than are accepted.
    let zeros = vec![0; 1_000_000];
    assert_eq!(
        size_of(&[&one[..], &zeros, &one, &zeros].concat()),
        Some(2 * size)
    );
    assert_eq!(size_of(&[&one[..], &vec![0; 20 << 20]].concat()), None);

    // This file is from another program, and has two streams.
    let sample = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/two-streams.xz");
    let real = fx.test(&sample).unwrap().bytes_verified;
    assert_eq!(size_of(&fs::read(sample).unwrap()), Some(real));

    // What does not add up is not believed.
    assert_eq!(size_of(&[&one[..], &[0; 3]].concat()), None);
    assert_eq!(size_of(&[&one[..], b"some other data."].concat()), None);
    for len in [12, 100, one.len() / 2, one.len() - 4, one.len() - 1] {
        assert_eq!(size_of(&one[..len]), None, "{len}");
    }
    // The index is near the end, and has a checksum. So have the parts after it.
    for at in one.len() - 28..one.len() {
        let mut damaged = one.clone();
        damaged[at] ^= 1;
        assert_eq!(size_of(&damaged), None, "{at} of {}", one.len());
    }
}

/// An index that is valid by itself, for a block with 8 bytes.
#[test]
fn an_absurd_size_in_an_xz_is_not_believed() {
    let fx = Fixture::new();
    let number = |mut n: u64| {
        let mut out = Vec::new();
        while n > 0x7f {
            out.push(n as u8 | 0x80);
            n >>= 7;
        }
        out.push(n as u8);
        out
    };
    let with_crc = |data: &[u8]| [data, &crc32fast::hash(data).to_le_bytes()].concat();
    let xz = |count: u64, packed: u64, size: u64| {
        let mut index = [vec![0], number(count), number(packed), number(size)].concat();
        index.resize(index.len().next_multiple_of(4), 0);
        let index = with_crc(&index);
        let mut end = ((index.len() / 4 - 1) as u32).to_le_bytes().to_vec();
        end.extend([0, 0]);
        let crc = crc32fast::hash(&end).to_le_bytes();
        let start = [b"\xfd7zXZ\0".to_vec(), with_crc(&[0, 0])].concat();
        [start, vec![1; 8], index, crc.to_vec(), end, b"YZ".to_vec()].concat()
    };
    let is_known = |data: &[u8]| {
        let listing = list(&fx.write("a.xz", data));
        !listing.entries[0].size_unknown
    };
    assert!(is_known(&xz(1, 8, 100)), "the test itself is wrong");
    for (count, packed, size) in [
        (1, 8, 1 << 40),
        (1, 8, (1 << 63) - 1),
        (1, 4, 100),
        (1, 12, 100),
        (1, (1 << 63) - 1, 100),
        (0, 8, 100),
        (2, 8, 100),
        ((1 << 63) - 1, 8, 100),
    ] {
        assert!(
            !is_known(&xz(count, packed, size)),
            "{count} {packed} {size}"
        );
    }
}

#[test]
fn links_in_the_formats_of_macos_tell_where_they_lead() {
    use tar::EntryType::{Link, Symlink};
    let fx = Fixture::new();
    let long = "d/".repeat(2_000);
    let mut long_link = tar_entry(
        b"././@LongLink",
        tar::EntryType::GNULongLink,
        b"",
        long.as_bytes(),
    );
    long_link.extend(tar_entry(b"long", Symlink, b"cut", b""));
    let data = tar_of(&[
        tar_file("ok", b"x"),
        tar_entry(b"soft", Symlink, b"ok", b""),
        tar_entry(b"hard", Link, b"ok", b""),
        tar_entry(b"out", Symlink, b"../../etc", b""),
        long_link,
        tar_file("last", b"x"),
    ]);
    for format in [ArchiveFormat::TarBz2, ArchiveFormat::TarXz] {
        let listing = list(&fx.write(
            &format!("t.{}", format.extension()),
            &fx.compress(format, &data),
        ));
        assert_eq!(listing.entries.len(), 6);
        assert_eq!(link(&listing, "ok"), (None, None));
        assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("ok")));
        assert_eq!(link(&listing, "hard"), (HARD, Some("ok")));
        assert_eq!(link(&listing, "out"), (SYMBOLIC, Some("../../etc")));
        assert_eq!(link(&listing, "long"), (SYMBOLIC, Some(long.as_str())));
        assert!(!listing.sizes_incomplete);
    }

    let to = LhaEntry {
        name: b"soft|ok",
        method: b"-lhd-",
        data: b"",
        mode: Some(0o120_777),
    };
    let listing = list(&fx.write("t.lzh", &lha(&[lha_file(b"ok", b"x"), to])));
    assert_eq!(link(&listing, "ok"), (None, None));
    assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("ok")));

    let first = fx.write("src/a.txt", FILE1.as_bytes());
    fs::hard_link(first, fx.path("src/b.txt")).unwrap();
    symlink("../a.txt", fx.path("src/soft")).unwrap();
    let archive = fx.path("t.iso");
    let mut tar = Command::new("/usr/bin/tar");
    run(tar
        .args(["--format", "iso9660", "-cf"])
        .arg(&archive)
        .arg("-C")
        .arg(fx.path("src"))
        .arg("."));
    let listing = list(&archive);
    assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("../a.txt")));
    // Which of the two is the link depends on the program that made the disc.
    let links = [link(&listing, "a.txt"), link(&listing, "b.txt")];
    let expected = [
        [(None, None), (HARD, Some("a.txt"))],
        [(HARD, Some("b.txt")), (None, None)],
    ];
    assert!(expected.contains(&links), "{links:?}");
    assert!(!listing.sizes_incomplete);
}

#[test]
fn unsafe_paths_in_the_formats_of_macos_are_listed_apart() {
    let is_unsafe = |e: RustyRarError| matches!(e, RustyRarError::UnsafePath { .. });
    let fx = Fixture::new();
    let names = ["ok", "../x", "/abs", "C:\\w", "a/../../y", "last"];
    let tar = tar_of(&names.map(|name| tar_file(name, b"x")));
    let files = names.map(|name| lha_file(name.as_bytes(), b"x"));
    let cab_files = names.map(|name| (name.as_bytes(), 0x20, &b"x"[..]));
    for archive in [
        fx.write("t.tar.bz2", &fx.compress(ArchiveFormat::TarBz2, &tar)),
        fx.write("t.tar.xz", &fx.compress(ArchiveFormat::TarXz, &tar)),
        fx.write("t.lzh", &lha(&files)),
        fx.write("t.cab", &cab(&cab_files, 0)),
    ] {
        let case = archive.display();
        let listing = list(&archive);
        assert_eq!(names_of(&listing), ["ok", "last"], "{case}");
        // The library turns the separators of Windows around, in some formats.
        let found: Vec<String> = listing
            .unsafe_entries
            .iter()
            .map(|p| p.replace('\\', "/"))
            .collect();
        assert_eq!(found, ["../x", "/abs", "C:/w", "a/../../y"], "{case}");
        assert_eq!(listing.unsafe_entry_count, 4, "{case}");

        assert!(is_unsafe(fx.extract(&archive).unwrap_err()), "{case}");
        assert!(
            is_unsafe(fx.extract_with(&archive, &["ok"], None).unwrap_err()),
            "{case}"
        );
        assert!(is_unsafe(fx.test(&archive).unwrap_err()), "{case}");
        let dest = fx.path("dest");
        let one = extract_entry_to(&archive, "ok", None, &dest, &fx.tracker, &fx.cancel);
        assert!(is_unsafe(one.unwrap_err()), "{case}");
        assert!(!dest.exists() || tree(&dest).is_empty(), "{case}");
    }
}

/// In the order of the archive.
fn names_of(listing: &ArchiveListing) -> Vec<&str> {
    listing.entries.iter().map(|e| e.path.as_str()).collect()
}

#[test]
fn a_listing_in_the_formats_of_macos_can_be_cancelled() {
    let cancelled = CancelToken::new();
    cancelled.cancel();
    for format in FORMATS {
        let fx = Fixture::new();
        let archive = fx.archive(format);
        // It looks at the token by itself.
        let result = libarchive_fmt::list(&archive, format, &cancelled);
        assert!(
            format == ArchiveFormat::Bz2 || result.is_err(),
            "{format:?}"
        );
        let result = list_archive_cancellable(&archive, None, NameEncoding::Auto, &cancelled);
        assert!(
            matches!(result, Err(RustyRarError::Cancelled)),
            "{format:?}: {result:?}"
        );
    }
    for ext in ["xz", "bz2"] {
        let fx = Fixture::new();
        let archive = big_tar(&fx, ext);
        std::thread::scope(|scope| {
            let work = scope.spawn(|| {
                (
                    list_archive_cancellable(&archive, None, NameEncoding::Auto, &fx.cancel),
                    Instant::now(),
                )
            });
            std::thread::sleep(Duration::from_millis(150));
            assert!(!work.is_finished(), "{ext}: finished before the cancel");
            let cancelled = Instant::now();
            fx.cancel.cancel();
            let (result, ended) = work.join().unwrap();
            assert!(
                matches!(result, Err(RustyRarError::Cancelled)),
                "{ext}: {result:?}"
            );
            let took = ended.duration_since(cancelled);
            assert!(took < Duration::from_millis(500), "{ext}: {took:?}");
        });
    }
}
