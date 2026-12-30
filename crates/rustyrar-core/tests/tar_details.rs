//! What a TAR can hold besides plain files: sparse files, and data after its end.

use rustyrar_core::{
    ArchiveFormat, CancelToken, ExtractOptions, ExtractTarget, OperationSummary, PreviewContent,
    ProgressTracker, RustyRarError, detect_format, extract_archive, list_archive, preview_entry,
    test_archive,
};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

struct Fixture(TempDir);

impl Fixture {
    fn new() -> Self {
        Self(TempDir::new().unwrap())
    }

    fn path(&self, name: &str) -> PathBuf {
        self.0.path().join(name)
    }

    fn write(&self, name: &str, content: &[u8]) -> PathBuf {
        fs::write(self.path(name), content).unwrap();
        self.path(name)
    }

    fn extract(
        &self,
        archive: &Path,
        selected: &[&str],
    ) -> Result<OperationSummary, RustyRarError> {
        let opts = ExtractOptions {
            archive_path: archive.to_path_buf(),
            target: ExtractTarget::Custom(self.path("dest")),
            password: None,
            selected_entries: selected.iter().map(|s| (*s).to_owned()).collect(),
            overwrite: true,
            name_encoding: Default::default(),
        };
        extract_archive(
            &opts,
            0,
            &ProgressTracker::noop("extract"),
            &CancelToken::new(),
        )
    }

    fn test(&self, archive: &Path) -> Result<u64, RustyRarError> {
        let tracker = ProgressTracker::noop("test");
        test_archive(archive, None, &tracker, &CancelToken::new()).map(|s| s.bytes_verified)
    }

    /// What a test says about an archive that is fine.
    fn test_notes(&self, archive: &Path) -> Vec<rustyrar_core::SkippedEntry> {
        let tracker = ProgressTracker::noop("test");
        let summary = test_archive(archive, None, &tracker, &CancelToken::new()).unwrap();
        assert!(summary.ok);
        summary.skipped
    }

    /// Neither tested nor extracted, and nothing stays behind.
    fn assert_refused(&self, tar: &[u8], case: &str) -> RustyRarError {
        let archive = self.write("bad.tar", tar);
        let error = self.extract(&archive, &[]).expect_err(case);
        assert!(self.test(&archive).is_err(), "{case}");
        assert!(preview_entry(&archive, "s", None).is_err(), "{case}");
        assert!(!self.path("dest").exists(), "{case}");
        error
    }
}

fn block(name: &str, kind: tar::EntryType, data: &[u8]) -> Vec<u8> {
    let mut header = tar::Header::new_ustar();
    header.set_path(name).unwrap();
    header.set_entry_type(kind);
    header.set_size(data.len() as u64);
    header.set_mode(0o644);
    header.set_mtime(1_000_000_000);
    header.set_cksum();
    let mut out = header.as_bytes().to_vec();
    out.extend(data);
    out.resize(out.len().next_multiple_of(512), 0);
    out
}

fn file(name: &str, data: &[u8]) -> Vec<u8> {
    block(name, tar::EntryType::Regular, data)
}

/// A PAX header for the next entry.
fn pax(records: &[(&str, &str)]) -> Vec<u8> {
    let mut data = String::new();
    for (key, value) in records {
        let rest = key.len() + value.len() + 3;
        let len = (rest + 1..)
            .find(|len| len.to_string().len() + rest == *len)
            .unwrap();
        data += &format!("{len} {key}={value}\n");
    }
    block("PaxHeader/x", tar::EntryType::XHeader, data.as_bytes())
}

fn tar_of(entries: &[Vec<u8>]) -> Vec<u8> {
    let mut out = entries.concat();
    out.resize(out.len() + 1024, 0);
    out
}

/// A sparse file as macOS and current GNU tar store it, with the map in front of the data.
fn sparse_1_0(size: &str, map: &str, data: &[u8]) -> Vec<u8> {
    let records = [
        ("GNU.sparse.major", "1"),
        ("GNU.sparse.minor", "0"),
        ("GNU.sparse.name", "s"),
        ("GNU.sparse.realsize", size),
    ];
    let mut stored = map.as_bytes().to_vec();
    stored.resize(stored.len().next_multiple_of(512), 0);
    stored.extend(data);
    [pax(&records), file("GNUSparseFile.0/s", &stored)].concat()
}

fn sparse_0_1(size: &str, map: &str, data: &[u8]) -> Vec<u8> {
    let count = (map.split(',').count() / 2).to_string();
    let records = [
        ("GNU.sparse.size", size),
        ("GNU.sparse.numblocks", &count),
        ("GNU.sparse.name", "s"),
        ("GNU.sparse.map", map),
    ];
    [pax(&records), file("GNUSparseFile.0/s", data)].concat()
}

/// The name `name` packed by the function for its suffix.
fn packed(fx: &Fixture, suffix: &str, tar: &[u8]) -> PathBuf {
    let data = match suffix {
        "tar.gz" => {
            let mut gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
            gz.write_all(tar).unwrap();
            gz.finish().unwrap()
        }
        "tar.zst" => zstd::encode_all(tar, 1).unwrap(),
        _ => tar.to_vec(),
    };
    fx.write(&format!("t.{suffix}"), &data)
}

const SUFFIXES: [&str; 3] = ["tar", "tar.gz", "tar.zst"];

#[test]
fn reads_all_pax_forms_of_sparse_files() {
    // Text at 3 and 1000, and a hole at the end.
    let mut expected = vec![0; 3000];
    expected[3..8].copy_from_slice(b"hello");
    expected[1000..1005].copy_from_slice(b"world");
    let form_0_0 = [
        pax(&[
            ("GNU.sparse.size", "3000"),
            ("GNU.sparse.numblocks", "3"),
            ("GNU.sparse.offset", "3"),
            ("GNU.sparse.numbytes", "5"),
            ("GNU.sparse.offset", "1000"),
            ("GNU.sparse.numbytes", "5"),
            ("GNU.sparse.offset", "3000"),
            ("GNU.sparse.numbytes", "0"),
        ]),
        file("s", b"helloworld"),
    ];
    for (form, entry) in [
        ("0.0", form_0_0.concat()),
        (
            "0.1",
            sparse_0_1("3000", "3,5,1000,5,3000,0", b"helloworld"),
        ),
        (
            "1.0",
            sparse_1_0("3000", "3\n3\n5\n1000\n5\n3000\n0\n", b"helloworld"),
        ),
        ("only a hole", sparse_1_0("3000", "0\n", b"")),
    ] {
        let expected = if form == "only a hole" {
            vec![0; 3000]
        } else {
            expected.clone()
        };
        for suffix in SUFFIXES {
            let fx = Fixture::new();
            let tar = tar_of(&[file("before", b"1"), entry.clone(), file("after", b"2")]);
            let archive = packed(&fx, suffix, &tar);
            let listing = list_archive(&archive, None).unwrap();
            let listed: Vec<_> = listing
                .entries
                .iter()
                .map(|e| (&e.path[..], e.size))
                .collect();
            assert_eq!(
                listed,
                [("before", 1), ("s", 3000), ("after", 1)],
                "{form} {suffix}"
            );
            assert_eq!(fx.test(&archive).unwrap(), 3002, "{form} {suffix}");
            let summary = fx.extract(&archive, &[]).unwrap();
            assert_eq!(summary.skipped, []);
            assert!(
                fs::read(fx.path("dest/s")).unwrap() == expected,
                "{form} {suffix}"
            );
            assert_eq!(fs::read(fx.path("dest/after")).unwrap(), b"2");
            match preview_entry(&archive, "s", None).unwrap() {
                PreviewContent::Binary { size, .. } => assert_eq!(size, 3000),
                other => panic!("{form}: {other:?}"),
            }
        }
        // The samples are made by hand, so see that the system reads them in the same way.
        #[cfg(target_os = "macos")]
        {
            let fx = Fixture::new();
            let archive = fx.write("t.tar", &tar_of(std::slice::from_ref(&entry)));
            let mut tar = std::process::Command::new("/usr/bin/tar");
            let status = tar
                .arg("-xf")
                .arg(&archive)
                .arg("-C")
                .arg(fx.path(""))
                .status();
            assert!(status.unwrap().success(), "{form}");
            assert!(fs::read(fx.path("s")).unwrap() == expected, "{form}");
        }
        // The name can be selected.
        let fx = Fixture::new();
        let archive = fx.write("t.tar", &tar_of(&[file("a", b"1"), entry]));
        fx.extract(&archive, &["s"]).unwrap();
        assert_eq!(fs::read_dir(fx.path("dest")).unwrap().count(), 1);
    }
}

/// A map with more entries than fit in one block of the TAR.
#[test]
fn reads_a_long_sparse_map() {
    let (mut map, mut expected) = ("500\n".to_owned(), vec![0; 100_000]);
    for i in 0..500 {
        map += &format!("{}\n1\n", i * 200);
        expected[i * 200] = b'x';
    }
    let fx = Fixture::new();
    let entry = sparse_1_0("100000", &map, &[b'x'; 500]);
    fx.extract(&fx.write("t.tar", &tar_of(&[entry])), &[])
        .unwrap();
    assert!(fs::read(fx.path("dest/s")).unwrap() == expected);
}

#[test]
fn damaged_sparse_maps_are_refused() {
    let fx = Fixture::new();
    let max = u64::MAX.to_string();
    for (case, size, map) in [
        ("overlap", "100", "2\n0\n6\n5\n4\n"),
        ("order", "100", "2\n50\n5\n10\n5\n"),
        ("past the end", "12", "1\n5\n10\n"),
        ("too little data", "100", "1\n0\n11\n"),
        ("too much data", "100", "1\n0\n9\n"),
        ("overflow", &max, &format!("2\n0\n10\n{max}\n{max}\n")),
        ("no number", "100", "1\n0\nx\n"),
        ("empty number", "100", "1\n\n10\n"),
        ("negative", "100", "1\n-1\n10\n"),
        ("huge count", "100", "99999999999\n0\n10\n"),
        ("count past the data", "100", "9000\n0\n10\n"),
        ("no size", "", "1\n0\n10\n"),
    ] {
        let tar = tar_of(&[file("a", b"1"), sparse_1_0(size, map, b"0123456789")]);
        let of_1_0 = fx.assert_refused(&tar, case);
        let mut numbers: Vec<&str> = map.trim_end().split('\n').skip(1).collect();
        if case.contains("count") {
            numbers.pop();
        }
        let tar = tar_of(&[sparse_0_1(size, &numbers.join(","), b"0123456789")]);
        for error in [of_1_0, fx.assert_refused(&tar, &format!("{case}, 0.1"))] {
            assert!(
                matches!(error, RustyRarError::Damaged(_)),
                "{case}: {error:?}"
            );
        }
    }
    // The archive ends inside the map or the data.
    let whole = tar_of(&[sparse_1_0("100", "1\n0\n10\n", b"0123456789")]);
    for len in [1536 + 100, 2048 + 5] {
        let error = fx.assert_refused(&whole[..len], "cut off");
        assert!(matches!(error, RustyRarError::Damaged(_)), "{error:?}");
    }
}

#[test]
fn unknown_sparse_forms_are_refused() {
    let fx = Fixture::new();
    for records in [
        &[
            ("GNU.sparse.major", "2"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "s"),
        ][..],
        &[("GNU.sparse.major", "1"), ("GNU.sparse.realsize", "5")],
        &[("GNU.sparse.name", "s")],
        &[("GNU.sparse.something", "s")],
        &[("SUN.holesdata", " 0 5 10")],
        &[("SCHILY.realsize", "3000")],
    ] {
        let tar = tar_of(&[file("a", b"1"), pax(records), file("s", b"hello")]);
        let error = fx.assert_refused(&tar, &format!("{records:?}"));
        assert!(
            matches!(error, RustyRarError::UnsupportedFormat(_)),
            "{error:?}"
        );
        let error = error.to_string();
        assert!(error.contains("sparse") && error.contains("'s'"), "{error}");
        // The rest of the archive can be read.
        let archive = fx.path("bad.tar");
        assert_eq!(list_archive(&archive, None).unwrap().entries.len(), 2);
        fx.extract(&archive, &["a"]).unwrap();
        fs::remove_dir_all(fx.path("dest")).unwrap();
    }
}

/// The reader of the `tar` crate stops at an empty line, which a binary attribute can have.
#[test]
fn an_attribute_with_empty_lines_does_not_hide_the_holes() {
    let mut expected = vec![0; 100];
    expected[7..12].copy_from_slice(b"hello");
    for attribute in [
        "1\n\n2",
        "\n",
        "\n\n\n",
        &"\n".repeat(3000),
        "1\n\n2\n\n\n3\n",
    ] {
        let new = [
            ("SCHILY.xattr.a", attribute),
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "s"),
            ("SCHILY.xattr.b", attribute),
            ("GNU.sparse.realsize", "100"),
        ];
        let data = [&b"1\n7\n5\n"[..], &[0; 506], b"hello"].concat();
        // Nothing but the records shows that this one has holes.
        let old = [
            ("SCHILY.xattr.a", attribute),
            ("GNU.sparse.size", "100"),
            ("GNU.sparse.numblocks", "1"),
            ("GNU.sparse.offset", "7"),
            ("GNU.sparse.numbytes", "5"),
        ];
        for entry in [
            [pax(&new), file("GNUSparseFile.0/s", &data)].concat(),
            [pax(&old), file("s", b"hello")].concat(),
        ] {
            let fx = Fixture::new();
            let archive = fx.write("t.tar", &tar_of(&[entry]));
            assert_eq!(list_archive(&archive, None).unwrap().entries[0].size, 100);
            assert_eq!(fx.test(&archive).unwrap(), 100);
            fx.extract(&archive, &[]).unwrap();
            assert!(
                fs::read(fx.path("dest/s")).unwrap() == expected,
                "{} bytes",
                attribute.len()
            );
        }
    }
}

#[test]
fn an_unsafe_name_of_a_sparse_file_is_refused() {
    let fx = Fixture::new();
    let mut tar = tar_of(&[sparse_1_0("100", "1\n0\n10\n", b"0123456789")]);
    // The same length, so that the record stays valid.
    let at = tar
        .windows(17)
        .position(|w| w == b"GNU.sparse.name=s")
        .unwrap();
    tar[at + 16] = b'/';
    assert!(fx.extract(&fx.write("t.tar", &tar), &[]).is_err());
}

/// The form that `tar` itself knows. Its real size must be listed too.
/// A sparse file of the old form: four parts are in its header, and 21 in each block after it.
fn old_sparse(parts: &[(u64, u64)], size: u64, data: &[u8]) -> Vec<u8> {
    let mut header = tar::Header::new_gnu();
    header.set_path("s").unwrap();
    header.set_entry_type(tar::EntryType::GNUSparse);
    header.set_size(data.len() as u64);
    header.set_mode(0o644);
    header.set_mtime(1);
    let field = |number: u64| format!("{number:011o}\0").into_bytes();
    let fields: Vec<u8> = parts
        .iter()
        .flat_map(|(start, len)| [field(*start), field(*len)].concat())
        .collect();
    let (first, rest) = fields.split_at(fields.len().min(96));
    let bytes = header.as_mut_bytes();
    bytes[386..386 + first.len()].copy_from_slice(first);
    bytes[482] = u8::from(!rest.is_empty());
    bytes[483..495].copy_from_slice(&field(size));
    header.set_cksum();
    let mut entry = header.as_bytes().to_vec();
    let mut blocks = rest.chunks(504).peekable();
    while let Some(block) = blocks.next() {
        entry.extend(block);
        entry.resize(entry.len().next_multiple_of(512) - 8, 0);
        entry.push(u8::from(blocks.peek().is_some()));
        entry.resize(entry.len().next_multiple_of(512), 0);
    }
    entry.extend(data);
    entry.resize(entry.len().next_multiple_of(512), 0);
    entry
}

#[test]
fn reads_old_sparse_files_with_many_parts() {
    // Each part is a block after a hole of the same size.
    let mut parts: Vec<_> = (0..60u64).map(|i| (1024 * i + 512, 512)).collect();
    // GNU tar ends the list like this if the file ends with a hole.
    parts.push((60 * 1024 + 100, 0));
    let data: Vec<u8> = (0..60 * 512).map(|i| (i / 512) as u8 + 1).collect();
    let mut expected = vec![0; 60 * 1024 + 100];
    for i in 0..60 {
        expected[1024 * i + 512..1024 * (i + 1)].fill(i as u8 + 1);
    }
    let fx = Fixture::new();
    let tar = tar_of(&[
        file("a", b"1"),
        old_sparse(&parts, 60 * 1024 + 100, &data),
        file("z", b"26"),
    ]);
    for suffix in SUFFIXES {
        let archive = packed(&fx, suffix, &tar);
        let sizes: Vec<_> = list_archive(&archive, None)
            .unwrap()
            .entries
            .iter()
            .map(|e| e.size)
            .collect();
        assert_eq!(sizes, [1, 60 * 1024 + 100, 2], "{suffix}");
        fx.extract(&archive, &[]).unwrap();
        assert!(fs::read(fx.path("dest/s")).unwrap() == expected, "{suffix}");
        assert_eq!(fs::read(fx.path("dest/z")).unwrap(), b"26", "{suffix}");
        assert_eq!(
            fx.test(&archive).unwrap(),
            expected.len() as u64 + 3,
            "{suffix}"
        );
        fs::remove_dir_all(fx.path("dest")).unwrap();
    }
}

/// The `tar` crate takes the parts from the front of a list, which takes longer for each one.
#[test]
fn an_old_sparse_file_with_very_many_parts_is_read_quickly() {
    const PARTS: u64 = 300_000;
    let parts: Vec<_> = (1..=PARTS).map(|i| (512 * i, 0)).collect();
    let fx = Fixture::new();
    let archive = packed(
        &fx,
        "tar.gz",
        &tar_of(&[old_sparse(&parts, 512 * PARTS, &[]), file("z", b"26")]),
    );
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let tracker = ProgressTracker::noop("test");
        sender.send(
            test_archive(&archive, None, &tracker, &CancelToken::new()).map(|s| s.bytes_verified),
        )
    });
    let tested = receiver
        .recv_timeout(std::time::Duration::from_secs(8))
        .expect("it takes too long");
    assert_eq!(tested.unwrap(), 512 * PARTS + 2);
}

/// A long list is kept in memory while its file is read, and stays there for a while afterwards.
#[test]
fn all_long_lists_of_old_sparse_files_have_a_limit() {
    const PARTS: u64 = 200_000;
    let parts: Vec<_> = (1..=PARTS).map(|i| (512 * i, 0)).collect();
    let sparse = old_sparse(&parts, 512 * PARTS, &[]);
    let fx = Fixture::new();
    let build = |count: usize| {
        let mut packer = zstd::Encoder::new(Vec::new(), 1).unwrap();
        (0..count).for_each(|_| packer.write_all(&sparse).unwrap());
        packer.write_all(&[0; 1024]).unwrap();
        fx.write("t.tar.zst", &packer.finish().unwrap())
    };
    let archive = build(40);
    assert_eq!(list_archive(&archive, None).unwrap().entries.len(), 40);
    let archive = build(42);
    for error in [
        list_archive(&archive, None).map(|_| ()).unwrap_err(),
        fx.test(&archive).unwrap_err(),
    ] {
        assert!(
            matches!(error, RustyRarError::UnsupportedFormat(_)),
            "{error:?}"
        );
        assert!(error.to_string().contains("more than 128 MB"), "{error}");
    }
}

#[test]
fn damaged_old_sparse_maps_are_refused() {
    let fx = Fixture::new();
    for (case, parts, size) in [
        ("overlap", &[(0, 6), (5, 4)][..], 100),
        ("order", &[(50, 5), (10, 5)], 100),
        ("past the end", &[(5, 10)], 12),
        ("too little data", &[(0, 11)], 100),
        ("too much data", &[(0, 9)], 100),
        // The first part would need a block of its own.
        ("not a whole block", &[(0, 5), (50, 5)], 100),
    ] {
        let tar = tar_of(&[file("a", b"1"), old_sparse(parts, size, b"0123456789")]);
        let error = fx.assert_refused(&tar, case);
        assert!(
            matches!(error, RustyRarError::Damaged(_)),
            "{case}: {error:?}"
        );
        assert!(
            error.to_string().contains("sparse file 's'"),
            "{case}: {error}"
        );
    }
    // Both forms for one file.
    let records = [
        ("GNU.sparse.size", "10"),
        ("GNU.sparse.numblocks", "1"),
        ("GNU.sparse.map", "0,10"),
    ];
    let tar = tar_of(&[pax(&records), old_sparse(&[(0, 10)], 10, b"0123456789")]);
    let error = fx.assert_refused(&tar, "both forms");
    assert!(matches!(error, RustyRarError::Damaged(_)), "{error:?}");
}

#[test]
fn lists_the_real_size_of_old_gnu_sparse_files() {
    let mut header = tar::Header::new_gnu();
    header.set_path("s").unwrap();
    header.set_entry_type(tar::EntryType::GNUSparse);
    header.set_size(5);
    header.set_mode(0o644);
    header.set_mtime(1);
    let gnu = header.as_gnu_mut().unwrap();
    gnu.sparse[0].set_offset(1000);
    gnu.sparse[0].set_length(5);
    gnu.set_real_size(1005);
    header.set_cksum();
    let mut entry = header.as_bytes().to_vec();
    entry.extend(b"hello");
    entry.resize(1024, 0);
    let fx = Fixture::new();
    let archive = fx.write("t.tar", &tar_of(&[entry]));
    assert_eq!(list_archive(&archive, None).unwrap().entries[0].size, 1005);
    fx.extract(&archive, &[]).unwrap();
    assert_eq!(fs::read(fx.path("dest/s")).unwrap().len(), 1005);
    assert_eq!(fx.test(&archive).unwrap(), 1005);
}

#[test]
fn data_after_the_end_is_reported() {
    let first = tar_of(&[file("a.txt", b"a")]);
    let second = tar_of(&[file("b.txt", b"b")]);
    for suffix in SUFFIXES {
        for (rest, reports) in [(&second[..], 1), (b"junk", 1), (&[0; 9000], 0), (b"", 0)] {
            let fx = Fixture::new();
            let archive = packed(&fx, suffix, &[&first[..], rest].concat());
            let summary = fx.extract(&archive, &[]).unwrap();
            assert_eq!(summary.files_processed, 1);
            assert_eq!(
                summary.skipped.len(),
                reports,
                "{suffix}: {:?}",
                summary.skipped
            );
            assert!(
                summary
                    .skipped
                    .iter()
                    .all(|s| s.path == format!("t.{suffix}"))
            );
            assert_eq!(fx.test_notes(&archive), summary.skipped);
        }
    }
    // Once, even if there is such data in the TAR and after the GZIP.
    let fx = Fixture::new();
    let archive = packed(&fx, "tar.gz", &[&first[..], &second].concat());
    fs::OpenOptions::new()
        .append(true)
        .open(&archive)
        .unwrap()
        .write_all(b"junk")
        .unwrap();
    assert_eq!(fx.extract(&archive, &[]).unwrap().skipped.len(), 1);
}

/// Such a TAR ends exactly between two entries. It can be cut off there, but some programs write no end.
#[test]
fn a_missing_end_mark_is_reported() {
    let entries = [
        file("a.txt", b"a"),
        file("b.txt", b"b"),
        block("d/", tar::EntryType::Directory, b""),
    ];
    for suffix in SUFFIXES {
        for count in 0..=entries.len() {
            if count == 0 && suffix == "tar" {
                continue; // An empty file is recognised by its name, and is below.
            }
            let whole = entries[..count].concat();
            for (zeros, reports) in [(0, 1), (512, 0), (1024, 0), (10_240, 0)] {
                let fx = Fixture::new();
                let archive = packed(&fx, suffix, &[&whole[..], &vec![0; zeros]].concat());
                let summary = fx.extract(&archive, &[]).unwrap();
                let case = format!(
                    "{suffix}, {count} entries, {zeros} zeros: {:?}",
                    summary.skipped
                );
                assert_eq!(summary.files_processed, count.min(2) as u64, "{case}");
                assert_eq!(summary.skipped.len(), reports, "{case}");
                for note in &summary.skipped {
                    assert_eq!(note.path, format!("t.{suffix}"));
                    assert!(note.reason.contains("no end mark"), "{case}");
                }
                assert_eq!(fx.test_notes(&archive), summary.skipped, "{case}");
            }
        }
    }
    let fx = Fixture::new();
    let archive = fx.write("t.tar", b"");
    assert_eq!(fx.extract(&archive, &[]).unwrap().skipped.len(), 1);
}

/// The first entry's name is at the start, where other formats have their mark.
#[test]
fn names_do_not_change_the_format() {
    let names = [
        "BZhang/notes.txt",
        "BZh9.txt",
        "MSCF_2026.txt",
        "MSCF",
        "a -lh5-.txt",
        "a -lz5-.txt",
    ];
    for name in names {
        let ustar = tar_of(&[file(name, b"x")]);
        let mut old = tar::Header::new_old();
        old.set_path(name).unwrap();
        old.set_size(0);
        old.set_mode(0o644);
        old.set_mtime(1);
        old.set_cksum();
        for tar in [ustar, tar_of(&[old.as_bytes().to_vec()])] {
            let fx = Fixture::new();
            // Whatever the file is called.
            for file in ["t.tar", "t"] {
                let archive = fx.write(file, &tar);
                assert_eq!(
                    detect_format(&archive).unwrap(),
                    ArchiveFormat::Tar,
                    "{name} {file}"
                );
                assert_eq!(list_archive(&archive, None).unwrap().entries[0].path, name);
            }
        }
    }
    let fx = Fixture::new();
    // Not enough of a mark, so the extension decides.
    for start in ["BZh", "BZh9", "BZh0\x31AY&SY", "MSCF", "MSCFabcd"] {
        let archive = fx.write("t.tar", start.as_bytes());
        assert_eq!(
            detect_format(&archive).unwrap(),
            ArchiveFormat::Tar,
            "{start}"
        );
    }
}

/// Files with holes, packed by the system's own tar and compared with what it extracts.
#[cfg(target_os = "macos")]
#[test]
fn sparse_files_of_macos_come_out_whole() {
    use std::io::{Seek, SeekFrom};
    use std::process::Command;
    const MB: u64 = 1024 * 1024;
    let fx = Fixture::new();
    fs::create_dir_all(fx.path("src/sub")).unwrap();
    let make = |name: &str, len: u64, parts: &[u64]| {
        let mut file = fs::File::create(fx.path("src").join(name)).unwrap();
        for at in parts {
            file.seek(SeekFrom::Start(*at)).unwrap();
            file.write_all(&at.to_le_bytes().repeat(700)).unwrap();
        }
        file.set_len(len).unwrap();
    };
    make("middle", 128 * MB, &[32 * MB, 64 * MB]);
    make("sub/ends with data", 64 * MB + 5600, &[1, 64 * MB]);
    make("sub/empty", 64 * MB, &[]);
    make("plain", 5600, &[0]);
    let run = |args: &[&str]| {
        let done = Command::new("/usr/bin/tar")
            .current_dir(fx.path(""))
            .args(args)
            .output();
        assert!(done.unwrap().status.success(), "{args:?}");
    };
    run(&["--format", "pax", "-cf", "t.tar", "-C", "src", "."]);
    assert!(
        fs::metadata(fx.path("t.tar")).unwrap().len() < MB,
        "not sparse"
    );
    run(&["-czf", "t.tar.gz", "-C", "src", "."]);
    zstd::stream::copy_encode(
        fs::File::open(fx.path("t.tar")).unwrap(),
        fs::File::create(fx.path("t.tar.zst")).unwrap(),
        1,
    )
    .unwrap();
    fs::create_dir(fx.path("system")).unwrap();
    run(&["-xf", "t.tar", "-C", "system"]);
    for suffix in SUFFIXES {
        let archive = fx.path(&format!("t.{suffix}"));
        let listing = list_archive(&archive, None).unwrap();
        assert_eq!(listing.total_uncompressed, 256 * MB + 2 * 5600, "{suffix}");
        assert_eq!(fx.test(&archive).unwrap(), 256 * MB + 2 * 5600, "{suffix}");
        let summary = fx.extract(&archive, &[]).unwrap();
        assert_eq!(
            (summary.files_processed, summary.skipped.len()),
            (4, 0),
            "{suffix}"
        );
        let same = Command::new("/usr/bin/diff")
            .arg("-r")
            .args([fx.path("system"), fx.path("dest")])
            .status();
        assert!(same.unwrap().success(), "{suffix}");
        fs::remove_dir_all(fx.path("dest")).unwrap();
    }
}
