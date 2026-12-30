//! Names of ZIP entries in old encodings follow the same rules as all others: in the listing, when they
//! are extracted, alone or together, and in a copy with UTF-8 names.

use rustyrar_core::{
    CancelToken, ConflictChoice, ExtractOptions, ExtractTarget, NameEncoding, OperationSummary,
    PreviewContent, ProgressTracker, RustyRarError, extract_archive, extract_archive_with,
    extract_entry_to, list_archive, list_archive_with, preview_entry, save_with_utf8_names,
    test_archive,
};
use std::fs;
use std::io::{Cursor, Write};
use std::path::{Path, PathBuf};
use tempfile::TempDir;
use zip::ZipWriter;
use zip::write::SimpleFileOptions;

/// Enough text to be recognised as Big5 on any system. The second byte of 功 is a backslash.
const LONG: &str = "會議紀錄報價單使用說明";

fn big5(name: &str) -> Vec<u8> {
    let (bytes, _, has_errors) = encoding_rs::BIG5.encode(name);
    assert!(!has_errors, "{name}");
    bytes.into_owned()
}

enum Entry {
    File(&'static str),
    #[cfg(unix)]
    Link(&'static str),
    Folder,
}

/// A ZIP with these names in Big5, without a mark that tells the encoding.
fn legacy_zip(path: &Path, entries: &[(&str, Entry)]) {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let options = SimpleFileOptions::default();
    let mut names = Vec::new();
    for (i, (name, entry)) in entries.iter().enumerate() {
        let raw = big5(name);
        // The library writes a mark for such a name, so another of the same length goes first.
        let mut placeholder = char::from(b'A' + i as u8).to_string().repeat(raw.len());
        match entry {
            Entry::File(text) => {
                zip.start_file(&placeholder, options).unwrap();
                zip.write_all(text.as_bytes()).unwrap();
            }
            #[cfg(unix)]
            Entry::Link(target) => zip.add_symlink(&placeholder, *target, options).unwrap(),
            Entry::Folder => {
                placeholder.replace_range(raw.len() - 1.., "/");
                zip.add_directory(&placeholder, options).unwrap();
            }
        }
        names.push((placeholder, raw));
    }
    let mut bytes = zip.finish().unwrap().into_inner();
    for (placeholder, raw) in names {
        let mut count = 0;
        while let Some(at) = bytes
            .windows(raw.len())
            .position(|w| w == placeholder.as_bytes())
        {
            bytes[at..at + raw.len()].copy_from_slice(&raw);
            count += 1;
        }
        assert_eq!(count, 2);
    }
    fs::write(path, bytes).unwrap();
}

fn options(archive: &Path, dest: &Path) -> ExtractOptions {
    ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Custom(dest.to_owned()),
        password: None,
        selected_entries: Vec::new(),
        overwrite: false,
        name_encoding: NameEncoding::Auto,
    }
}

fn extract(archive: &Path, dest: &Path) -> Result<OperationSummary, RustyRarError> {
    let tracker = ProgressTracker::noop("extract");
    extract_archive(&options(archive, dest), 2, &tracker, &CancelToken::new())
}

fn below(folder: &Path) -> Vec<PathBuf> {
    let entries = walkdir::WalkDir::new(folder)
        .sort_by_file_name()
        .into_iter()
        .flatten();
    entries
        .map(|e| e.path().strip_prefix(folder).unwrap().to_owned())
        .skip(1)
        .collect()
}

/// A folder is one by its decoded name. The library takes a file for one if its last byte is a
/// backslash, and would leave out its content.
#[test]
fn a_file_whose_last_byte_is_a_backslash_is_no_folder() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("a.zip");
    let (folder, file) = (format!("{LONG}/"), format!("{LONG}/成功"));
    assert_eq!(big5(&file).last(), Some(&b'\\'));
    legacy_zip(
        &archive,
        &[(&folder, Entry::Folder), (&file, Entry::File("content"))],
    );

    let listing = list_archive(&archive, None).unwrap();
    assert_eq!(listing.name_encoding, Some(NameEncoding::Big5));
    let found: Vec<_> = listing
        .entries
        .iter()
        .map(|e| (e.path.as_str(), e.is_dir, e.size))
        .collect();
    assert_eq!(found, [(LONG, true, 0), (file.as_str(), false, 7)]);

    let dest = tmp.path().join("all");
    assert_eq!(extract(&archive, &dest).unwrap().files_processed, 1);
    assert_eq!(fs::read(dest.join(&file)).unwrap(), b"content");

    let (tracker, cancel) = (ProgressTracker::noop("one"), CancelToken::new());
    let one = tmp.path().join("one");
    let got = extract_entry_to(&archive, &file, None, &one, &tracker, &cancel).unwrap();
    assert_eq!(fs::read(got.path).unwrap(), b"content");

    let tested = test_archive(&archive, None, &tracker, &cancel).unwrap();
    assert_eq!((tested.files_tested, tested.bytes_verified), (1, 7));
    let preview = preview_entry(&archive, &file, None).unwrap();
    assert!(!matches!(preview, PreviewContent::Image { .. }));

    let copy = tmp.path().join("copy.zip");
    save_with_utf8_names(
        &archive,
        &copy,
        NameEncoding::Auto,
        false,
        &tracker,
        &cancel,
    )
    .unwrap();
    let copied = list_archive(&copy, None).unwrap();
    assert_eq!(copied.name_encoding, None);
    let again: Vec<_> = copied
        .entries
        .iter()
        .map(|e| (e.path.as_str(), e.is_dir, e.size))
        .collect();
    assert_eq!(again, found);
}

#[test]
fn unsafe_names_are_listed_apart_and_not_extracted() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("a.zip");
    let (good, bad) = (format!("{LONG}.txt"), format!("../{LONG}.txt"));
    let back = format!("好\\..\\..\\{LONG}");
    let entries = [
        (&*good, Entry::File("1")),
        (&*bad, Entry::File("2")),
        (&*back, Entry::File("3")),
    ];
    legacy_zip(&archive, &entries);

    let listing = list_archive(&archive, None).unwrap();
    assert_eq!(
        listing.entries.iter().map(|e| &e.path).collect::<Vec<_>>(),
        [&good]
    );
    assert_eq!(listing.unsafe_entries, [bad, back]);
    let dest = tmp.path().join("in/dest");
    assert!(matches!(
        extract(&archive, &dest),
        Err(RustyRarError::UnsafePath { .. })
    ));
    assert_eq!(below(tmp.path()), [Path::new("a.zip")]);
}

/// The person is asked with the name that they see in the listing.
#[test]
fn a_file_that_is_there_is_asked_about_by_its_decoded_name() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("a.zip");
    let name = format!("{LONG}.txt");
    legacy_zip(&archive, &[(&name, Entry::File("new"))]);
    let dest = tmp.path().join("dest");
    fs::create_dir(&dest).unwrap();
    fs::write(dest.join(&name), "mine").unwrap();

    assert!(matches!(
        extract(&archive, &dest),
        Err(RustyRarError::AlreadyExists(_))
    ));
    let asked = std::sync::Mutex::new(Vec::new());
    let ask = |path: &Path| {
        asked
            .lock()
            .unwrap()
            .push(path.file_name().unwrap().to_owned());
        ConflictChoice::KeepBoth
    };
    let (tracker, cancel) = (ProgressTracker::noop("extract"), CancelToken::new());
    extract_archive_with(&options(&archive, &dest), 1, &tracker, &cancel, Some(&ask)).unwrap();
    assert_eq!(*asked.lock().unwrap(), [&*name]);
    assert_eq!(fs::read(dest.join(&name)).unwrap(), b"mine");
    assert_eq!(below(&dest).len(), 2);
}

/// An entry is chosen by the name in a listing with the same encoding.
#[test]
fn a_chosen_encoding_is_used_for_chosen_entries() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("a.zip");
    // Without 會: its second byte is a `|`, which no file name on Windows can have.
    let (one, two) = ("紀錄報價單1.txt", "紀錄報價單2.txt");
    legacy_zip(
        &archive,
        &[(one, Entry::File("1")), (two, Entry::File("2"))],
    );
    let listing = list_archive_with(&archive, None, NameEncoding::Cp437).unwrap();
    let garbled = listing.entries[1].path.clone();
    assert_ne!(garbled, two);
    let dest = tmp.path().join("dest");
    let opts = ExtractOptions {
        selected_entries: vec![garbled.clone()],
        name_encoding: NameEncoding::Cp437,
        ..options(&archive, &dest)
    };
    let tracker = ProgressTracker::noop("extract");
    extract_archive(&opts, 1, &tracker, &CancelToken::new()).unwrap();
    assert_eq!(below(&dest), [Path::new(&garbled)]);
}

#[cfg(unix)]
#[test]
fn links_with_legacy_names_cannot_lead_out() {
    let tmp = TempDir::new().unwrap();
    let archive = tmp.path().join("a.zip");
    let (file, good, bad) = (
        format!("{LONG}.txt"),
        format!("{LONG}一"),
        format!("{LONG}二"),
    );
    let entries = [
        (&*file, Entry::File("x")),
        (&*good, Entry::Link("x.txt")),
        (&*bad, Entry::Link("../../x")),
    ];
    legacy_zip(&archive, &entries);
    let listing = list_archive(&archive, None).unwrap();
    assert_eq!(
        listing.entries[1].link_kind,
        Some(rustyrar_core::LinkKind::Symbolic)
    );
    let dest = tmp.path().join("dest");
    let summary = extract(&archive, &dest).unwrap();
    assert_eq!(summary.skipped.len(), 1);
    assert_eq!(summary.skipped[0].path, bad);
    assert!(dest.join(good).is_symlink() && dest.join(file).is_file());
    assert_eq!(below(&dest).len(), 2);
}
