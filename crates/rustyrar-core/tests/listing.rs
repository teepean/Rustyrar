//! What a listing tells about sizes, links and unsafe paths, and that it can be cancelled. The
//! formats that only macOS reads are in `more_formats.rs`.

use flate2::Compression;
use flate2::write::GzEncoder;
use rustyrar_core::{
    ArchiveEntry, ArchiveFormat, ArchiveListing, CancelToken, ExtractOptions, ExtractTarget,
    LinkKind, NameEncoding, OperationSummary, ProgressTracker, RustyRarError, extract_archive,
    extract_entry_to, formats, list_archive, list_archive_cancellable, test_archive,
    zip_bomb_ratio,
};
use sevenz_rust2::{ArchiveEntry as SevenZEntry, ArchiveWriter, SourceReader};
use std::fs::{self, File};
use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tempfile::TempDir;
use zip::write::SimpleFileOptions;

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

    fn extract_entry(&self, archive: &Path, entry: &str) -> Result<PathBuf, RustyRarError> {
        let (tracker, cancel) = (ProgressTracker::noop("extract"), CancelToken::new());
        extract_entry_to(archive, entry, None, &self.path("dest"), &tracker, &cancel)
            .map(|e| e.path)
    }

    /// Extracting anything of this archive, and testing it, is refused because of an unsafe path.
    fn assert_refused(&self, archive: &Path) {
        let is_unsafe = |e: RustyRarError| matches!(e, RustyRarError::UnsafePath { .. });
        let case = archive.display();
        assert!(is_unsafe(self.extract(archive, &[]).unwrap_err()), "{case}");
        assert!(
            is_unsafe(self.extract(archive, &["ok"]).unwrap_err()),
            "{case}"
        );
        assert!(
            is_unsafe(self.extract_entry(archive, "ok").unwrap_err()),
            "{case}"
        );
        let tracker = ProgressTracker::noop("test");
        let result = test_archive(archive, None, &tracker, &CancelToken::new());
        assert!(is_unsafe(result.unwrap_err()), "{case}");
        let left = fs::read_dir(self.path("dest")).map_or(0, |entries| entries.count());
        assert_eq!(left, 0, "{case}");
    }
}

fn list(archive: &Path) -> ArchiveListing {
    list_archive(archive, None).unwrap()
}

fn paths(listing: &ArchiveListing) -> Vec<&str> {
    listing.entries.iter().map(|e| e.path.as_str()).collect()
}

fn entry<'a>(listing: &'a ArchiveListing, path: &str) -> &'a ArchiveEntry {
    listing
        .entries
        .iter()
        .find(|e| e.path == path)
        .unwrap_or_else(|| panic!("no '{path}'"))
}

/// The kind and the target of the link `path`.
fn link<'a>(listing: &'a ArchiveListing, path: &str) -> (Option<LinkKind>, Option<&'a str>) {
    let entry = entry(listing, path);
    (entry.link_kind, entry.link_target.as_deref())
}

const SYMBOLIC: Option<LinkKind> = Some(LinkKind::Symbolic);
const HARD: Option<LinkKind> = Some(LinkKind::Hard);

/// The paths that every format refuses.
const UNSAFE: [&str; 5] = ["../x", "/abs", "C:\\w", "a/../../y", "\\\\host\\share"];

fn assert_unsafe_listed(archive: &Path, expected: &[&str]) {
    let listing = list(archive);
    let case = archive.display();
    assert_eq!(paths(&listing), ["ok", "last"], "{case}");
    assert_eq!(listing.unsafe_entries, expected, "{case}");
    assert_eq!(listing.unsafe_entry_count, expected.len(), "{case}");
    assert_eq!(listing.entry_count, 2, "{case}");
    assert!(!listing.sizes_incomplete, "{case}");
}

// ---- Archives ----

fn gz(data: &[u8]) -> Vec<u8> {
    let mut gz = GzEncoder::new(Vec::new(), Compression::fast());
    gz.write_all(data).unwrap();
    gz.finish().unwrap()
}

/// The size is in the header of the frame.
fn zst(data: &[u8]) -> Vec<u8> {
    zstd::bulk::compress(data, 3).unwrap()
}

/// A TAR in each of its forms.
fn tars(fx: &Fixture, data: &[u8]) -> [PathBuf; 3] {
    [
        fx.write("t.tar", data),
        fx.write("t.tar.gz", &gz(data)),
        fx.write("t.tar.zst", &zstd::encode_all(data, 1).unwrap()),
    ]
}

fn tar_entry(name: &[u8], kind: tar::EntryType, link: &[u8], data: &[u8]) -> Vec<u8> {
    let mut header = tar::Header::new_ustar();
    header.as_old_mut().name[..name.len()].copy_from_slice(name);
    header.as_old_mut().linkname[..link.len()].copy_from_slice(link);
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

fn tar_file(name: &str) -> Vec<u8> {
    tar_entry(name.as_bytes(), tar::EntryType::Regular, b"", b"data")
}

fn tar_of(entries: &[Vec<u8>]) -> Vec<u8> {
    let mut out = entries.concat();
    out.resize(out.len() + 1024, 0);
    out
}

fn zip_of(fx: &Fixture, names: &[&str]) -> PathBuf {
    let path = fx.path("t.zip");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    for name in names {
        zip.start_file(*name, SimpleFileOptions::default()).unwrap();
        zip.write_all(b"data").unwrap();
    }
    zip.finish().unwrap();
    path
}

/// The attributes are those of 7-Zip on Unix.
#[cfg(unix)]
fn sevenz_link(name: &str) -> SevenZEntry {
    let mut entry = SevenZEntry::new_file(name);
    entry.has_windows_attributes = true;
    entry.windows_attributes = 0x8000 | 0o120_777 << 16;
    entry
}

/// A 7Z where each list of entries is one solid block.
fn sevenz_of(
    fx: &Fixture,
    blocks: Vec<Vec<(SevenZEntry, Vec<u8>)>>,
    password: Option<&str>,
) -> PathBuf {
    let path = fx.path("t.7z");
    let mut writer = ArchiveWriter::create(&path).unwrap();
    writer.set_encrypt_header(false);
    if let Some(password) = password {
        let aes = sevenz_rust2::encoder_options::AesEncoderOptions::new(password.into());
        writer.set_content_methods(vec![aes.into(), sevenz_rust2::EncoderMethod::LZMA2.into()]);
    }
    for block in blocks {
        let (entries, data): (Vec<_>, Vec<_>) = block.into_iter().unzip();
        let data = data
            .into_iter()
            .map(|data| SourceReader::new(Cursor::new(data)))
            .collect();
        writer.push_archive_entries(entries, data).unwrap();
    }
    writer.finish().unwrap();
    path
}

fn vint(mut n: u64) -> Vec<u8> {
    let mut out = Vec::new();
    while n > 0x7f {
        out.push(n as u8 | 0x80);
        n >>= 7;
    }
    out.push(n as u8);
    out
}

/// A file of a RAR 5, stored without compression.
#[derive(Clone, Copy)]
struct RarFile<'a> {
    name: &'a str,
    /// What the header says.
    size: u64,
    /// The flag for a size that was not known when the header was written.
    size_unknown: bool,
    /// Kind and target.
    redirect: Option<(u64, &'a str)>,
}

fn rar_file(name: &str) -> RarFile<'_> {
    RarFile {
        name,
        size: 4,
        size_unknown: false,
        redirect: None,
    }
}

fn rar(files: &[RarFile<'_>]) -> Vec<u8> {
    let block = |header: &[u8]| {
        let body = [vint(header.len() as u64), header.to_vec()].concat();
        [crc32fast::hash(&body).to_le_bytes().to_vec(), body].concat()
    };
    let mut out = b"Rar!\x1a\x07\x01\x00".to_vec();
    out.extend(block(&[1, 0, 0]));
    for file in files {
        let mut extra = Vec::new();
        let mut data: &[u8] = b"data";
        if let Some((kind, target)) = file.redirect {
            data = b"";
            let len = vint(target.len() as u64);
            let record = [
                vec![5],
                vint(kind),
                vec![0],
                len,
                target.as_bytes().to_vec(),
            ]
            .concat();
            extra = [vint(record.len() as u64), record].concat();
        }
        let header = [
            vec![2, 3],
            vint(extra.len() as u64),
            vint(data.len() as u64),
            vec![4 | u8::from(file.size_unknown) << 3],
            vint(if file.redirect.is_some() {
                0
            } else {
                file.size
            }),
            vint(0o100_644),
            crc32fast::hash(data).to_le_bytes().to_vec(),
            vec![0, 1],
            vint(file.name.len() as u64),
            file.name.as_bytes().to_vec(),
            extra,
        ];
        out.extend(block(&header.concat()));
        out.extend(data);
    }
    out.extend(block(&[5, 0, 0]));
    out
}

// ---- Sizes ----

#[test]
fn an_ordinary_size_is_known() {
    let fx = Fixture::new();
    let tar = tar_of(&[tar_file("ok")]);
    let mut archives = tars(&fx, &tar).to_vec();
    archives.push(zip_of(&fx, &["ok"]));
    archives.push(sevenz_of(
        &fx,
        vec![vec![(SevenZEntry::new_file("ok"), b"data".to_vec())]],
        None,
    ));
    archives.push(fx.write("t.rar", &rar(&[rar_file("ok")])));
    for archive in archives {
        let listing = list(&archive);
        let entry = entry(&listing, "ok");
        assert_eq!(
            (entry.size, entry.size_unknown),
            (4, false),
            "{}",
            archive.display()
        );
        assert_eq!((entry.link_kind, &entry.link_target), (None, &None));
        assert!(!listing.sizes_incomplete);
        assert_eq!(
            (listing.unsafe_entries.len(), listing.unsafe_entry_count),
            (0, 0)
        );
    }
}

/// The number at the end of a GZ has 32 bits, and is that of the last member only.
#[test]
fn the_size_in_a_gz_is_unknown() {
    let fx = Fixture::new();
    let archive = fx.write("a.txt.gz", &gz(&[7; 100_000]));
    let listing = list(&archive);
    let entry = entry(&listing, "a.txt");
    assert!(entry.size_unknown && listing.sizes_incomplete);
    assert_eq!(entry.ratio, None);
    // As before.
    assert_eq!(entry.size, listing.archive_size);
}

fn assert_zst(fx: &Fixture, data: &[u8], expected: Option<u64>, case: &str) {
    let listing = list(&fx.write("a.txt.zst", data));
    let entry = entry(&listing, "a.txt");
    assert_eq!(entry.size_unknown, expected.is_none(), "{case}");
    assert_eq!(listing.sizes_incomplete, expected.is_none(), "{case}");
    assert_eq!(entry.size, expected.unwrap_or(data.len() as u64), "{case}");
    // An empty file has none either.
    assert_eq!(entry.ratio.is_none(), expected.unwrap_or(0) == 0, "{case}");
}

#[test]
fn a_zst_tells_its_size_if_all_frames_do() {
    let fx = Fixture::new();
    // More than one block, and content of each kind: repeated bytes, noise and text.
    let mut data = vec![7; 300_000];
    let mut state = 1u32;
    data.extend((0..300_000).map(|_| {
        state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
        (state >> 24) as u8
    }));
    data.extend("some text ".repeat(30_000).bytes());
    let size = data.len() as u64;
    let known = zst(&data);
    // This writer does not know the size when it starts.
    let unknown = zstd::encode_all(&data[..], 3).unwrap();
    let skippable = [
        &0x184d_2a53u32.to_le_bytes()[..],
        &5u32.to_le_bytes(),
        b"other",
    ]
    .concat();
    let mut checked = zstd::stream::Encoder::new(Vec::new(), 3).unwrap();
    checked.include_checksum(true).unwrap();
    checked.set_pledged_src_size(Some(size)).unwrap();
    checked.write_all(&data).unwrap();
    let checked = checked.finish().unwrap();
    for (parts, expected, case) in [
        (vec![&known], Some(size), "one frame"),
        (vec![&checked], Some(size), "a checksum"),
        (vec![&known, &checked], Some(2 * size), "two frames"),
        (
            vec![&known, &skippable, &known],
            Some(2 * size),
            "a skippable frame",
        ),
        (vec![&unknown], None, "no size"),
        (vec![&known, &unknown], None, "no size in the second frame"),
        (
            vec![&known, &b"junk".to_vec()],
            None,
            "other data at the end",
        ),
    ] {
        let archive: Vec<u8> = parts.into_iter().flatten().copied().collect();
        assert_zst(&fx, &archive, expected, case);
    }
    assert_zst(&fx, &zst(b""), Some(0), "empty");
    for len in [5, 10, 20, known.len() / 2, known.len() - 1] {
        assert_zst(
            &fx,
            &known[..len],
            None,
            &format!("cut off after {len} bytes"),
        );
    }
}

#[test]
fn an_absurd_size_in_a_zst_is_not_believed() {
    let fx = Fixture::new();
    // One segment, a size of 8 bytes, and one block with the text "data".
    let frame = |size: u64| {
        [
            &[0x28, 0xb5, 0x2f, 0xfd, 0xe0][..],
            &size.to_le_bytes(),
            &[0x21, 0, 0],
            b"data",
        ]
        .concat()
    };
    assert_zst(&fx, &frame(4), Some(4), "right");
    for size in [0, 3, 5, 1 << 40, 1 << 63, u64::MAX - 2, u64::MAX] {
        assert_zst(&fx, &frame(size), None, &size.to_string());
    }
    // A block that says that it is longer than the file.
    let mut long = frame(1 << 20);
    long[13..16].copy_from_slice(&[0xf9, 0xff, 0x7f]);
    assert_zst(&fx, &long, None, "a long block");
}

/// Then the warning about bombs works for a ZST too.
#[test]
fn a_zst_bomb_is_noticed() {
    let fx = Fixture::new();
    let listing = list(&fx.write("a.zst", &zst(&vec![0; 100 << 20])));
    assert!(
        zip_bomb_ratio(&listing).is_some_and(|ratio| ratio > 1000),
        "{listing:?}"
    );
}

/// A frame of one segment, with its size in 8 bytes.
fn zst_frame(size: u64, blocks: impl Iterator<Item = Vec<u8>>) -> Vec<u8> {
    let mut frame = [&[0x28, 0xb5, 0x2f, 0xfd, 0xe0][..], &size.to_le_bytes()].concat();
    let mut last = frame.len();
    for block in blocks {
        last = frame.len();
        frame.extend(block);
    }
    frame[last] |= 1;
    frame
}

/// `size` is what the header of the block says.
fn zst_block(kind: u32, size: u32, data: &[u8]) -> Vec<u8> {
    [&(kind << 1 | size << 3).to_le_bytes()[..3], data].concat()
}

#[test]
fn a_large_zst_tells_its_size_too() {
    let fx = Fixture::new();
    const BLOCK: u32 = 128 << 10;
    // One byte that is repeated.
    let zeros = |count: u64| (0..count).map(|_| zst_block(1, BLOCK, &[0]));
    for blocks in [24 << 10, 1 << 20] {
        let size = blocks * u64::from(BLOCK);
        let listing = list(&fx.write("a.zst", &zst_frame(size, zeros(blocks))));
        assert_eq!(
            (listing.entries[0].size, listing.sizes_incomplete),
            (size, false)
        );
        assert!(zip_bomb_ratio(&listing).is_some_and(|ratio| ratio > 30_000));
    }
}

/// That size is not certain, but still good enough for a warning. `zstd_fmt` tests where it comes
/// from, as that takes a file of more than 1 GB.
#[test]
fn a_zst_with_too_many_blocks_can_be_a_bomb() {
    let fx = Fixture::new();
    // Without a size in its header, because the encoder does not see the end in time.
    let mut encoder = zstd::Encoder::new(Vec::new(), 3).unwrap();
    encoder.write_all(&[7; 100_000]).unwrap();
    encoder.flush().unwrap();
    let mut listing = list(&fx.write("a.zst", &encoder.finish().unwrap()));
    assert!(listing.sizes_incomplete);
    assert_eq!((listing.size_hint, zip_bomb_ratio(&listing)), (None, None));
    listing.size_hint = Some(8 << 30);
    assert_eq!(
        zip_bomb_ratio(&listing),
        Some((8 << 30) / listing.archive_size)
    );
    listing.size_hint = Some(5000);
    assert_eq!(zip_bomb_ratio(&listing), None);
}

#[test]
fn a_rar_can_leave_a_size_open() {
    let fx = Fixture::new();
    let files = [
        rar_file("ok"),
        RarFile {
            size_unknown: true,
            ..rar_file("open")
        },
    ];
    let listing = list(&fx.write("t.rar", &rar(&files)));
    assert!(!entry(&listing, "ok").size_unknown);
    assert!(entry(&listing, "open").size_unknown && listing.sizes_incomplete);
    assert_eq!(entry(&listing, "open").ratio, None);
    // It has a huge number in its place, which says nothing about a bomb.
    assert_eq!(zip_bomb_ratio(&listing), None);
    let files = [
        RarFile {
            size: 1 << 40,
            ..rar_file("ok")
        },
        files[1],
        files[1],
        files[1],
    ];
    let listing = list(&fx.write("t.rar", &rar(&files)));
    assert_eq!(
        zip_bomb_ratio(&listing),
        Some((1 << 40) / listing.archive_size)
    );
}

/// They are what the archive says, and nothing is reserved for them.
#[test]
fn absurd_sizes_do_not_fail_a_listing() {
    let fx = Fixture::new();
    let files = [
        RarFile {
            size: 1 << 62,
            ..rar_file("a")
        },
        RarFile {
            size: (1 << 62) + 1,
            ..rar_file("b")
        },
        rar_file("c"),
    ];
    let listing = list(&fx.write("t.rar", &rar(&files)));
    assert_eq!(
        (entry(&listing, "a").size, paths(&listing).len()),
        (1 << 62, 3)
    );

    // The 32 bits of a ZIP, in its index.
    let archive = zip_of(&fx, &["a", "b"]);
    let mut bytes = fs::read(&archive).unwrap();
    let at = bytes.windows(4).position(|w| w == b"PK\x01\x02").unwrap();
    bytes[at + 24..at + 28].copy_from_slice(&0xffff_fffeu32.to_le_bytes());
    let listing = list(&fx.write("t.zip", &bytes));
    assert_eq!(entry(&listing, "a").size, 0xffff_fffe);

    // More than the file has.
    let mut header = tar::Header::new_ustar();
    header.set_path("a").unwrap();
    header.set_size(1 << 60);
    header.set_cksum();
    let error = list_archive(&fx.write("t.tar", header.as_bytes()), None).unwrap_err();
    assert!(matches!(error, RustyRarError::Damaged(_)), "{error:?}");
}

/// The real size is in a description that is damaged. What is stored is only a part.
#[test]
fn a_sparse_file_without_its_real_size_is_unknown() {
    let fx = Fixture::new();
    let record = |key: &str, value: &str| {
        let rest = format!(" {key}={value}\n");
        let len = rest.len() + 2;
        format!("{len}{rest}").into_bytes()
    };
    for size in ["100", "1x0"] {
        let pax = [
            record("GNU.sparse.major", "1"),
            record("GNU.sparse.minor", "0"),
            record("GNU.sparse.realsize", size),
        ];
        let map = b"1\n0\n4\n";
        let mut data = map.to_vec();
        data.resize(512, 0);
        data.extend(b"data");
        let tar = tar_of(&[
            tar_entry(b"pax", tar::EntryType::XHeader, b"", &pax.concat()),
            tar_entry(b"s", tar::EntryType::Regular, b"", &data),
        ]);
        for archive in tars(&fx, &tar) {
            let listing = list(&archive);
            let entry = entry(&listing, "s");
            assert_eq!(entry.size_unknown, size != "100", "{size}");
            assert_eq!(listing.sizes_incomplete, size != "100", "{size}");
            assert!(entry.size_unknown || entry.size == 100);
        }
    }
}

/// Without the password too, the index of a ZIP has the sizes.
#[test]
fn an_encrypted_zip_has_sizes() {
    let fx = Fixture::new();
    let path = fx.path("t.zip");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    let options = SimpleFileOptions::default().with_aes_encryption(zip::AesMode::Aes256, "right");
    zip.start_file("a", options).unwrap();
    zip.write_all(b"data").unwrap();
    zip.finish().unwrap();
    let listing = list(&path);
    assert_eq!(
        (entry(&listing, "a").size, listing.sizes_incomplete),
        (4, false)
    );
}

// ---- Links ----

#[test]
fn a_tar_tells_where_links_lead() {
    use tar::EntryType::{Link, Symlink};
    let fx = Fixture::new();
    let long_link = |target: &[u8], kind| {
        let mut long = tar_entry(b"././@LongLink", tar::EntryType::GNULongLink, b"", target);
        long.extend(tar_entry(
            if kind == Link { b"long-hard" } else { b"long" },
            kind,
            b"cut",
            b"",
        ));
        long
    };
    let long = "d/".repeat(5_000);
    let tar = tar_of(&[
        tar_file("ok"),
        tar_entry(b"soft", Symlink, b"ok", b""),
        tar_entry(b"hard", Link, b"ok", b""),
        tar_entry(b"out", Symlink, b"../../etc/passwd", b""),
        tar_entry(b"bytes", Symlink, b"a\xff", b""),
        tar_entry(b"none", Symlink, b"", b""),
        long_link(long.as_bytes(), Symlink),
        long_link(long.as_bytes(), Link),
        tar_file("last"),
    ]);
    for archive in tars(&fx, &tar) {
        let listing = list(&archive);
        assert_eq!(paths(&listing).len(), 9);
        assert_eq!(link(&listing, "ok"), (None, None));
        assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("ok")));
        assert_eq!(link(&listing, "hard"), (HARD, Some("ok")));
        assert_eq!(link(&listing, "out"), (SYMBOLIC, Some("../../etc/passwd")));
        assert_eq!(link(&listing, "bytes"), (SYMBOLIC, Some("a\u{fffd}")));
        assert_eq!(link(&listing, "none"), (SYMBOLIC, None));
        assert_eq!(link(&listing, "long"), (SYMBOLIC, Some(long.as_str())));
        assert_eq!(link(&listing, "long-hard"), (HARD, Some(long.as_str())));
        assert!(!listing.sizes_incomplete);
    }
}

/// So many long targets that they would fill the memory. The entries are there all the same.
#[test]
fn all_targets_together_have_a_limit() {
    let fx = Fixture::new();
    let mut long = tar_entry(
        b"././@LongLink",
        tar::EntryType::GNULongLink,
        b"",
        &[b'x'; 60_000],
    );
    long.extend(tar_entry(b"link", tar::EntryType::Symlink, b"cut", b""));
    let listing = list(&fx.write("t.tar.gz", &gz(&tar_of(&vec![long; 1000]))));
    assert_eq!(listing.entries.len(), 1000);
    assert!(listing.entries.iter().all(|e| e.link_kind == SYMBOLIC));
    let known = listing
        .entries
        .iter()
        .filter(|e| e.link_target.is_some())
        .count();
    assert!((100..500).contains(&known), "{known}");
}

#[test]
#[cfg(unix)]
fn a_zip_tells_where_links_lead() {
    let fx = Fixture::new();
    let path = fx.path("t.zip");
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    let options = SimpleFileOptions::default();
    let locked = options.with_aes_encryption(zip::AesMode::Aes256, "right");
    let long = "d/".repeat(5_000);
    zip.add_symlink("soft", "ok", options).unwrap();
    zip.add_symlink("out", "../secret", options).unwrap();
    zip.add_symlink("long", long.as_str(), options).unwrap();
    zip.add_symlink("absurd", "x".repeat(50 << 20), options)
        .unwrap();
    zip.add_symlink("locked", "ok", locked).unwrap();
    zip.start_file("last", options).unwrap();
    zip.finish().unwrap();
    for password in [None, Some("right")] {
        let listing = list_archive(&path, password).unwrap();
        assert_eq!(listing.entries.len(), 6);
        assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("ok")));
        assert_eq!(link(&listing, "out"), (SYMBOLIC, Some("../secret")));
        assert_eq!(link(&listing, "long"), (SYMBOLIC, Some(long.as_str())));
        assert_eq!(link(&listing, "locked"), (SYMBOLIC, password.map(|_| "ok")));
        assert_eq!(link(&listing, "last"), (None, None));
        assert_eq!(entry(&listing, "soft").size, 2);
    }

    // The content of a link is damaged, or no text.
    let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
    let stored = options.compression_method(zip::CompressionMethod::Stored);
    zip.add_symlink("damaged", "somewhere", stored).unwrap();
    zip.add_symlink("noise", "elsewhere", stored).unwrap();
    zip.finish().unwrap();
    let mut bytes = fs::read(&path).unwrap();
    let at = bytes.windows(9).position(|w| w == b"somewhere").unwrap();
    bytes[at] ^= 1;
    let listing = list(&fx.write("t.zip", &bytes));
    assert_eq!(link(&listing, "damaged"), (SYMBOLIC, None));
    assert_eq!(link(&listing, "noise"), (SYMBOLIC, Some("elsewhere")));
}

/// A name, the method, the packed data, and the stated size and checksum of a link.
#[cfg(unix)]
type SharedLink<'a> = (String, u16, &'a [u8], u32, u32);

/// A ZIP from Unix with only links. Links with the same data share it.
#[cfg(unix)]
fn zip_of_links(links: &[SharedLink<'_>]) -> Vec<u8> {
    let (mut out, mut index) = (Vec::new(), Vec::new());
    let mut starts = std::collections::HashMap::new();
    for (name, method, data, size, crc) in links {
        let numbers = |name: &str| {
            let sizes = [
                crc.to_le_bytes(),
                (data.len() as u32).to_le_bytes(),
                size.to_le_bytes(),
            ];
            let head = [
                &[20, 0, 0, 0][..],
                &method.to_le_bytes(),
                &[0, 0, 0x21, 0x50],
            ]
            .concat();
            [
                head,
                sizes.concat(),
                (name.len() as u16).to_le_bytes().to_vec(),
                vec![0; 2],
            ]
            .concat()
        };
        let start = *starts.entry((data.as_ptr(), *size)).or_insert_with(|| {
            let start = out.len() as u32;
            out.extend([b"PK\x03\x04", &numbers("x")[..], b"x", data].concat());
            start
        });
        let mode = 0o120_777u32 << 16;
        index.extend([b"PK\x01\x02\x14\x03", &numbers(name)[..], &[0; 6]].concat());
        index.extend(
            [
                &mode.to_le_bytes()[..],
                &start.to_le_bytes(),
                name.as_bytes(),
            ]
            .concat(),
        );
    }
    let count = (links.len() as u16).to_le_bytes();
    let (len, start) = (index.len() as u32, out.len() as u32);
    out.extend(index);
    out.extend([&b"PK\x05\x06\0\0\0\0"[..], &count, &count].concat());
    out.extend([&len.to_le_bytes()[..], &start.to_le_bytes(), &[0, 0]].concat());
    out
}

/// The packed data of a ZIP entry with this content.
#[cfg(unix)]
fn packed(content: &[u8], method: zip::CompressionMethod) -> Vec<u8> {
    use std::io::Read;
    let options = SimpleFileOptions::default().compression_method(method);
    let mut zip = zip::ZipWriter::new(Cursor::new(Vec::new()));
    zip.start_file("a", options).unwrap();
    zip.write_all(content).unwrap();
    let mut zip = zip::ZipArchive::new(zip.finish().unwrap()).unwrap();
    let mut data = Vec::new();
    zip.by_index_raw(0).unwrap().read_to_end(&mut data).unwrap();
    data
}

/// A few bytes can take much work, again and again if the entries share them.
#[test]
#[cfg(unix)]
fn a_zip_is_not_unpacked_for_long_for_its_links() {
    let fx = Fixture::new();
    // To get the first byte of BZip2, a whole block of 900,000 bytes has to be unpacked.
    let block = packed(&vec![7; 40_000_000], zip::CompressionMethod::Bzip2);
    let small = |name: &str| (name.to_owned(), 0, &b"to"[..], 2, crc32fast::hash(b"to"));
    for stated in [2, 60_000] {
        let mut links = vec![small("first")];
        links.extend((0..500).map(|i| (format!("bad{i}"), 12, &block[..], stated, 0)));
        links.push(small("last"));
        let listing = list(&fx.write("t.zip", &zip_of_links(&links)));
        assert_eq!(listing.entries.len(), 502);
        assert!(listing.entries.iter().all(|e| e.link_kind == SYMBOLIC));
        assert_eq!(link(&listing, "first"), (SYMBOLIC, Some("to")));
        assert_eq!(link(&listing, "last"), (SYMBOLIC, None), "{stated}");
    }
    // Those that cannot be a target cost nothing.
    let mut links: Vec<_> = (0..500)
        .map(|i| (format!("bad{i}"), 12, &block[..], 900_000, 0))
        .collect();
    links.push(small("last"));
    let listing = list(&fx.write("t.zip", &zip_of_links(&links)));
    assert_eq!(link(&listing, "last"), (SYMBOLIC, Some("to")));

    // Once there are too many targets, none is read any more.
    let long = vec![b'x'; 60_000];
    let data = packed(&long, zip::CompressionMethod::Deflated);
    let crc = crc32fast::hash(&long);
    let mut links: Vec<_> = (0..400)
        .map(|i| (format!("{i}"), 8, &data[..], 60_000, crc))
        .collect();
    links.push(small("last"));
    let listing = list(&fx.write("t.zip", &zip_of_links(&links)));
    let known = listing
        .entries
        .iter()
        .filter(|e| e.link_target.is_some())
        .count();
    assert_eq!(known, (16 << 20) / 60_000);
    assert_eq!(link(&listing, "last"), (SYMBOLIC, None));
}

/// Zstandard blocks for a few bytes that all bring their own tables take the longest to unpack.
#[test]
#[cfg(unix)]
fn a_zip_is_not_unpacked_for_long_for_many_small_blocks() {
    let fx = Fixture::new();
    let tables = [
        &[0x12, 0, 2][..],
        // The lengths of 12 codes, and two of them.
        &[139, 0x11, 0x23, 0x45, 0x67, 0x89, 0xab, 3],
        // One sequence, with three tables.
        &[1, 0xa8, 0xf4, 0x3f, 0xf3, 0x1f, 0xf4, 0x3f, 0, 0, 0, 4],
    ]
    .concat();
    let mut data = [
        &[0x28, 0xb5, 0x2f, 0xfd, 0, 80][..],
        &zst_block(0, 8, b"abcdefgh"),
    ]
    .concat();
    for _ in 0..16_000 {
        data.extend(zst_block(2, tables.len() as u32, &tables));
    }
    data.extend(
        zst_block(0, 0, b"")
            .iter()
            .zip([1, 0, 0])
            .map(|(a, b)| a | b),
    );
    let content = zstd::decode_all(&data[..]).unwrap();
    assert_eq!(content.len(), 64_008);
    let crc = crc32fast::hash(&content);
    let links: Vec<_> = (0..1000)
        .map(|i| (format!("{i}"), 93, &data[..], content.len() as u32, crc))
        .collect();
    let listing = list(&fx.write("t.zip", &zip_of_links(&links)));
    let known = listing
        .entries
        .iter()
        .filter(|e| e.link_target.is_some())
        .count();
    // Each takes about 0.2 s without optimization, and a tenth of it with.
    assert!((1..5).contains(&known), "{known}");
}

#[test]
#[cfg(unix)]
fn a_zip_with_many_ordinary_links_has_all_targets() {
    use zip::CompressionMethod::{Bzip2, Deflated, Lzma, Stored, Zstd};
    let fx = Fixture::new();
    for (method, count) in [
        (Stored, 30_000),
        (Deflated, 30_000),
        (Bzip2, 500),
        (Lzma, 500),
        (Zstd, 500),
    ] {
        let path = fx.path("t.zip");
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        let options = SimpleFileOptions::default().compression_method(method);
        for i in 0..count {
            zip.add_symlink(format!("{i}"), format!("../folder/{i}"), options)
                .unwrap();
        }
        zip.finish().unwrap();
        let listing = list(&path);
        for (i, entry) in listing.entries.iter().enumerate() {
            assert_eq!(
                entry.link_target,
                Some(format!("../folder/{i}")),
                "{method:?}"
            );
        }
        assert_eq!(listing.entries.len(), count);
    }
}

/// Its name ends like that of a folder, and it is extracted as one.
#[test]
#[cfg(unix)]
fn a_folder_in_a_zip_is_no_link() {
    let fx = Fixture::new();
    let data = b"to";
    let links =
        ["link", "folder/"].map(|name| (name.to_owned(), 0, &data[..], 2, crc32fast::hash(data)));
    let archive = fx.write("t.zip", &zip_of_links(&links));
    let listing = list(&archive);
    assert_eq!(link(&listing, "link"), (SYMBOLIC, Some("to")));
    assert!(entry(&listing, "folder").is_dir);
    assert_eq!(link(&listing, "folder"), (None, None));
    fx.extract(&archive, &["folder"]).unwrap();
    assert!(fx.path("dest/folder").symlink_metadata().unwrap().is_dir());
}

#[test]
#[cfg(unix)]
fn a_7z_is_not_unpacked_for_long_for_small_blocks() {
    let fx = Fixture::new();
    let archive = fx.path("t.7z");
    // As in a ZIP, each can take the work of a whole block, or fill a large memory.
    for method in [
        sevenz_rust2::EncoderMethod::BZIP2,
        sevenz_rust2::EncoderMethod::PPMD,
    ] {
        let mut writer = ArchiveWriter::create(&archive).unwrap();
        writer.set_content_methods(vec![method.into()]);
        for i in 0..100 {
            writer
                .push_archive_entry(sevenz_link(&format!("link{i}")), Some(&b"to"[..]))
                .unwrap();
        }
        writer.finish().unwrap();
        let listing = list(&archive);
        assert_eq!(link(&listing, "link0"), (SYMBOLIC, Some("to")));
        assert_eq!(link(&listing, "link99"), (SYMBOLIC, None));
    }
}

#[test]
#[cfg(unix)]
fn a_7z_tells_where_links_lead() {
    let fx = Fixture::new();
    let file = |name: &str, len: usize| (SevenZEntry::new_file(name), vec![7; len]);
    let soft = |name: &str, target: &str| (sevenz_link(name), target.as_bytes().to_vec());
    let blocks = || {
        vec![
            vec![
                file("a", 100_000),
                soft("soft", "a"),
                file("b", 9),
                soft("out", "../x"),
                file("c", 9),
            ],
            vec![soft("alone", "b")],
            vec![soft("absurd", &"x".repeat(100_000)), soft("after", "c")],
        ]
    };
    for password in [None, Some("right")] {
        let archive = sevenz_of(&fx, blocks(), password);
        let listing = list_archive(&archive, password).unwrap();
        assert_eq!(listing.entries.len(), 8);
        assert_eq!(link(&listing, "a"), (None, None));
        assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("a")));
        assert_eq!(link(&listing, "out"), (SYMBOLIC, Some("../x")));
        assert_eq!(link(&listing, "alone"), (SYMBOLIC, Some("b")));
        assert_eq!(link(&listing, "after"), (SYMBOLIC, Some("c")));
    }
    // Each of these has its own block.
    let links = (0..100)
        .map(|i| vec![soft(&format!("link{i}"), &format!("to{i}"))])
        .collect();
    let listing = list_archive(&sevenz_of(&fx, links, Some("right")), Some("right")).unwrap();
    for i in 0..100 {
        assert_eq!(
            link(&listing, &format!("link{i}")).1,
            Some(format!("to{i}").as_str())
        );
    }
    // The names can be read, but not the targets.
    let archive = sevenz_of(&fx, blocks(), Some("right"));
    for password in [None, Some("wrong")] {
        let listing = list_archive(&archive, password).unwrap();
        for name in ["soft", "out", "alone", "after"] {
            assert_eq!(link(&listing, name), (SYMBOLIC, None), "{password:?}");
        }
    }
    // Damaged content is no reason to fail.
    let archive = sevenz_of(&fx, vec![vec![soft("soft", "somewhere")]], None);
    let mut bytes = fs::read(&archive).unwrap();
    bytes[36] ^= 1;
    assert_eq!(
        link(&list(&fx.write("t.7z", &bytes)), "soft"),
        (SYMBOLIC, None)
    );
}

/// To read a target, everything before it in the block has to be unpacked.
#[test]
#[cfg(unix)]
fn a_7z_is_not_unpacked_for_a_target() {
    let fx = Fixture::new();
    let archive = fx.path("t.7z");
    let mut writer = ArchiveWriter::create(&archive).unwrap();
    // Any compression would take long here.
    writer.set_content_methods(vec![sevenz_rust2::EncoderMethod::COPY.into()]);
    let entries = vec![
        sevenz_link("early"),
        SevenZEntry::new_file("large"),
        sevenz_link("late"),
    ];
    let data = [b"a".to_vec(), vec![0; 40 << 20], b"a".to_vec()];
    let data = data
        .into_iter()
        .map(|data| SourceReader::new(Cursor::new(data)))
        .collect();
    writer.push_archive_entries(entries, data).unwrap();
    writer.finish().unwrap();
    let listing = list(&archive);
    assert_eq!(link(&listing, "early"), (SYMBOLIC, Some("a")));
    assert_eq!(link(&listing, "late"), (SYMBOLIC, None));
}

#[test]
fn a_rar_tells_where_links_lead() {
    let fx = Fixture::new();
    let redirect = |name, kind, target| RarFile {
        redirect: Some((kind, target)),
        ..rar_file(name)
    };
    let long = "d/".repeat(900);
    let listing = list(&fx.write(
        "t.rar",
        &rar(&[
            rar_file("ok"),
            redirect("soft", 1, "ok"),
            redirect("windows", 2, "../ok"),
            redirect("junction", 3, "/??/C:/x"),
            redirect("hard", 4, "ok"),
            // Extracted neither as a link nor as a file.
            redirect("copy", 5, "ok"),
            redirect("long", 1, &long),
            rar_file("last"),
        ]),
    ));
    assert_eq!(listing.entries.len(), 8);
    assert_eq!(link(&listing, "ok"), (None, None));
    assert_eq!(link(&listing, "soft"), (SYMBOLIC, Some("ok")));
    assert_eq!(link(&listing, "windows"), (SYMBOLIC, Some("../ok")));
    assert_eq!(link(&listing, "junction"), (SYMBOLIC, Some("/??/C:/x")));
    assert_eq!(link(&listing, "hard"), (HARD, Some("ok")));
    assert_eq!(link(&listing, "copy"), (None, None));
    assert_eq!(link(&listing, "long"), (SYMBOLIC, Some(long.as_str())));
}

// ---- Unsafe paths ----

#[test]
fn unsafe_paths_of_a_tar_are_listed_apart() {
    let fx = Fixture::new();
    let mut entries = vec![tar_file("ok"), tar_file(".")];
    entries.extend(UNSAFE.map(tar_file));
    entries.push(tar_file("last"));
    for archive in tars(&fx, &tar_of(&entries)) {
        assert_unsafe_listed(&archive, &UNSAFE);
        fx.assert_refused(&archive);
    }
}

#[test]
fn unsafe_paths_of_a_zip_are_listed_apart() {
    let fx = Fixture::new();
    let names = [&["ok"], &UNSAFE[..], &["last"]].concat();
    let archive = zip_of(&fx, &names);
    assert_unsafe_listed(&archive, &UNSAFE);
    fx.assert_refused(&archive);

    // Also of what is encrypted.
    let mut zip = zip::ZipWriter::new(File::create(&archive).unwrap());
    let options = SimpleFileOptions::default().with_aes_encryption(zip::AesMode::Aes256, "right");
    for name in names {
        zip.start_file(name, options).unwrap();
    }
    zip.finish().unwrap();
    assert_unsafe_listed(&archive, &UNSAFE);
}

#[test]
fn unsafe_paths_of_a_7z_are_listed_apart() {
    let fx = Fixture::new();
    let names = [&["ok"], &UNSAFE[..], &["last"]].concat();
    let entries = names
        .iter()
        .map(|name| (SevenZEntry::new_file(name), b"data".to_vec()))
        .collect();
    let archive = sevenz_of(&fx, vec![entries], None);
    assert_unsafe_listed(&archive, &UNSAFE);
    fx.assert_refused(&archive);
}

#[test]
#[cfg(unix)]
fn unsafe_paths_of_a_rar_are_listed_apart() {
    let fx = Fixture::new();
    // In a RAR from Unix, a backslash is a part of the name, and the library replaces it.
    let names = [
        "ok",
        "../x",
        "/abs",
        "C:/w",
        "a/../../y",
        "//host/share",
        "last",
    ];
    let archive = fx.write("t.rar", &rar(&names.map(rar_file)));
    assert_unsafe_listed(&archive, &names[1..6]);
    fx.assert_refused(&archive);
}

#[test]
fn only_so_many_unsafe_paths_are_kept() {
    let fx = Fixture::new();
    let names: Vec<String> = (0..1500).map(|i| format!("../{i}")).collect();
    let mut entries: Vec<Vec<u8>> = names.iter().map(|name| tar_file(name)).collect();
    entries.push(tar_file("ok"));
    let listing = list(&fx.write("t.tar", &tar_of(&entries)));
    assert_eq!(paths(&listing), ["ok"]);
    assert_eq!(listing.unsafe_entries, names[..1000]);
    assert_eq!(listing.unsafe_entry_count, 1500);

    // Long ones could fill the memory, so only their start and end are kept.
    let long = |name: String| {
        let mut long = tar_entry(
            b"././@LongLink",
            tar::EntryType::GNULongName,
            b"",
            name.as_bytes(),
        );
        long.extend(tar_file("cut"));
        long
    };
    let mut entries = vec![long(format!("../{}/end", "ä".repeat(30_000))); 100];
    entries.push(long(format!("../x{}/end", "ä".repeat(30_000))));
    entries.push(tar_file("../short"));
    let listing = list(&fx.write("t.tar.gz", &gz(&tar_of(&entries))));
    assert_eq!(
        (listing.unsafe_entries.len(), listing.unsafe_entry_count),
        (102, 102)
    );
    for path in &listing.unsafe_entries[..101] {
        assert!(path.len() <= 1100 && path.starts_with("../"), "{path}");
        assert!(path.contains("ä…ä") && path.ends_with("ä/end"), "{path}");
    }
    assert_eq!(listing.unsafe_entries[101], "../short");
}

/// The name of the only file comes from that of the archive.
#[test]
#[cfg(unix)]
fn a_single_file_can_have_an_unsafe_name() {
    let fx = Fixture::new();
    for (name, data) in [("C:x.gz", gz(b"data")), ("C:x.zst", zst(b"data"))] {
        let archive = fx.write(name, &data);
        let listing = list(&archive);
        assert_eq!((listing.entries.len(), listing.unsafe_entry_count), (0, 1));
        assert_eq!(listing.unsafe_entries, ["C:x"]);
        fx.assert_refused_alone(&archive);
    }
}

impl Fixture {
    #[cfg(unix)]
    fn assert_refused_alone(&self, archive: &Path) {
        for result in [
            self.extract(archive, &[]).err(),
            self.extract_entry(archive, "ok").err(),
        ] {
            assert!(
                matches!(result, Some(RustyRarError::UnsafePath { .. })),
                "{result:?}"
            );
        }
    }
}

// ---- Cancelling ----

/// Cancel a listing after `delay`, and return how long it went on after that.
fn cancel_after(archive: &Path, delay: Duration) -> Duration {
    let cancel = CancelToken::new();
    std::thread::scope(|scope| {
        let work = scope.spawn(|| {
            (
                list_archive_cancellable(archive, None, NameEncoding::Auto, &cancel),
                Instant::now(),
            )
        });
        std::thread::sleep(delay);
        assert!(
            !work.is_finished(),
            "{}: finished before the cancel",
            archive.display()
        );
        let cancelled = Instant::now();
        cancel.cancel();
        let (result, ended) = work.join().unwrap();
        assert!(
            matches!(result, Err(RustyRarError::Cancelled)),
            "{result:?}"
        );
        ended.duration_since(cancelled)
    })
}

/// A TAR with one huge file, which has to be unpacked to find its end.
#[test]
fn a_listing_that_unpacks_can_be_cancelled() {
    let fx = Fixture::new();
    const PART: usize = 8 << 20;
    const SIZE: u64 = 16 << 30;
    let mut header = tar::Header::new_ustar();
    header.set_path("zeros").unwrap();
    header.set_size(SIZE);
    header.set_cksum();
    let zeros = vec![0; PART];
    for (name, head, part) in [
        ("t.tar.gz", gz(header.as_bytes()), gz(&zeros)),
        ("t.tar.zst", zst(header.as_bytes()), zst(&zeros)),
    ] {
        let mut file = std::io::BufWriter::new(File::create(fx.path(name)).unwrap());
        file.write_all(&head).unwrap();
        for _ in 0..SIZE / PART as u64 {
            file.write_all(&part).unwrap();
        }
        file.into_inner().unwrap();
        let took = cancel_after(&fx.path(name), Duration::from_millis(150));
        assert!(took < Duration::from_millis(500), "{name}: {took:?}");
    }
}

/// A listing waits while its token is paused, so it can be cancelled there wherever it looks.
#[test]
fn a_paused_listing_can_be_cancelled() {
    let fx = Fixture::new();
    let archive = zip_of(&fx, &["ok"]);
    let cancel = CancelToken::new();
    cancel.pause();
    std::thread::scope(|scope| {
        let work =
            scope.spawn(|| list_archive_cancellable(&archive, None, NameEncoding::Auto, &cancel));
        std::thread::sleep(Duration::from_millis(100));
        assert!(!work.is_finished());
        cancel.cancel();
        assert!(matches!(
            work.join().unwrap(),
            Err(RustyRarError::Cancelled)
        ));
    });
    // With another token it works as always.
    assert_eq!(
        list_archive_cancellable(&archive, None, NameEncoding::Auto, &CancelToken::new())
            .unwrap()
            .entries
            .len(),
        1
    );
}

/// Each format looks at the token by itself, and not only before it starts.
#[test]
fn every_format_looks_at_the_token() {
    let fx = Fixture::new();
    let tar = tar_of(&[tar_file("ok")]);
    let [tar, tar_gz, tar_zst] = tars(&fx, &tar);
    let zip = zip_of(&fx, &["ok"]);
    let sevenz = sevenz_of(
        &fx,
        vec![vec![(SevenZEntry::new_file("ok"), b"data".to_vec())]],
        None,
    );
    let rar_archive = fx.write("t.rar", &rar(&[rar_file("ok")]));
    let halves = rar(&[rar_file("ok")]);
    let split = fx.write("s.rar.001", &halves[..30]);
    fx.write("s.rar.002", &halves[30..]);
    assert_eq!(list(&split).entries.len(), 1);
    let zst = fx.write("a.zst", &zst(b"data"));
    let cancel = CancelToken::new();
    cancel.cancel();
    use formats::{rar_fmt, sevenz_fmt, tar_fmt, zip_fmt, zstd_fmt};
    for (name, result) in [
        (
            "zip",
            zip_fmt::list_zip(&zip, None, NameEncoding::Auto, &cancel),
        ),
        ("7z", sevenz_fmt::list_7z(&sevenz, None, &cancel)),
        ("rar", rar_fmt::list_rar(&rar_archive, None, &cancel)),
        ("split rar", rar_fmt::list_rar(&split, None, &cancel)),
        ("tar", tar_fmt::list_tar(&tar, ArchiveFormat::Tar, &cancel)),
        (
            "tar.gz",
            tar_fmt::list_tar(&tar_gz, ArchiveFormat::TarGz, &cancel),
        ),
        (
            "tar.zst",
            tar_fmt::list_tar(&tar_zst, ArchiveFormat::TarZst, &cancel),
        ),
        ("zst", zstd_fmt::list_zst(&zst, &cancel)),
    ] {
        assert!(result.is_err(), "{name}");
    }
    for archive in [zip, sevenz, rar_archive, split, tar, tar_gz, tar_zst, zst] {
        let result = list_archive_cancellable(&archive, None, NameEncoding::Auto, &cancel);
        assert!(
            matches!(result, Err(RustyRarError::Cancelled)),
            "{}",
            archive.display()
        );
    }
}

// ---- The interface ----

/// Listings that were stored before these fields existed can still be read.
#[test]
fn the_new_fields_have_defaults_and_names() {
    let fx = Fixture::new();
    let tar = tar_of(&[
        tar_file("ok"),
        tar_entry(b"soft", tar::EntryType::Symlink, b"ok", b""),
        tar_file("../x"),
    ]);
    let mut json = serde_json::to_value(list(&fx.write("t.tar", &tar))).unwrap();
    assert_eq!(json["sizesIncomplete"], false);
    assert_eq!(json["unsafeEntries"], serde_json::json!(["../x"]));
    assert_eq!(json["unsafeEntryCount"], 1);
    assert_eq!(json["entries"][0]["sizeUnknown"], false);
    assert_eq!(json["entries"][0].get("linkKind"), None);
    assert_eq!(json["entries"][0].get("linkTarget"), None);
    assert_eq!(json["entries"][1]["linkKind"], "symbolic");
    assert_eq!(json["entries"][1]["linkTarget"], "ok");
    for name in ["sizesIncomplete", "unsafeEntries", "unsafeEntryCount"] {
        json.as_object_mut().unwrap().remove(name);
    }
    for entry in json["entries"].as_array_mut().unwrap() {
        for name in ["sizeUnknown", "linkKind", "linkTarget"] {
            entry.as_object_mut().unwrap().remove(name);
        }
    }
    let old: ArchiveListing = serde_json::from_value(json).unwrap();
    assert!(!old.sizes_incomplete && !old.entries[0].size_unknown);
    assert_eq!(
        (old.unsafe_entry_count, old.entries[1].link_kind),
        (0, None)
    );
}
