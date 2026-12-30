//! RAR 5 archives that are cut off, such as by a download that was interrupted. UnRAR takes most of
//! them for complete.

use rustyrar_core::{
    CancelToken, ExtractOptions, ExtractTarget, OperationSummary, ProgressTracker, RustyRarError,
    TestSummary, extract_archive, extract_entry_to, list_archive, test_archive,
};
use std::fs;
use std::path::{Path, PathBuf};
use tempfile::TempDir;

const TOO_EARLY: &str = "the archive ends too early, files may be missing";

struct Fixture(TempDir);

impl Fixture {
    fn new() -> Self {
        Self(TempDir::new().unwrap())
    }

    fn write(&self, name: &str, content: &[u8]) -> PathBuf {
        let path = self.0.path().join(name);
        fs::write(&path, content).unwrap();
        path
    }

    /// Extract into a new folder, and return it with the names in it.
    fn extract(
        &self,
        archive: &Path,
        selected: &[&str],
    ) -> (Result<OperationSummary, RustyRarError>, Vec<String>) {
        let out = TempDir::new_in(self.0.path()).unwrap();
        let opts = ExtractOptions {
            archive_path: archive.to_owned(),
            target: ExtractTarget::Custom(out.path().to_owned()),
            password: None,
            selected_entries: selected.iter().map(|name| (*name).to_owned()).collect(),
            overwrite: false,
            name_encoding: Default::default(),
        };
        let result = extract_archive(&opts, 1, &ProgressTracker::noop("x"), &CancelToken::new());
        let mut names: Vec<_> = fs::read_dir(out.path())
            .map(|dir| {
                dir.map(|e| e.unwrap().file_name().into_string().unwrap())
                    .collect()
            })
            .unwrap_or_default();
        names.sort();
        (result, names)
    }

    #[track_caller]
    fn assert_whole(&self, archive: &Path, names: &[&str]) {
        assert_eq!(test(archive).unwrap().files_tested, names.len() as u64);
        let (result, extracted) = self.extract(archive, &[]);
        assert!(result.unwrap().skipped.is_empty());
        assert_eq!(extracted, names);
    }

    /// The archive has the files `names`, but no end.
    #[track_caller]
    fn assert_cut(&self, archive: &Path, names: &[&str]) {
        assert_too_early(test(archive));
        assert_eq!(
            list_archive(archive, None).unwrap().entries.len(),
            names.len()
        );
        let (result, extracted) = self.extract(archive, &[]);
        assert_eq!(notes(&result.unwrap()), [(name_of(archive), TOO_EARLY)]);
        assert_eq!(extracted, names);
    }
}

fn test(archive: &Path) -> Result<TestSummary, RustyRarError> {
    test_archive(
        archive,
        None,
        &ProgressTracker::noop("test"),
        &CancelToken::new(),
    )
}

fn name_of(path: &Path) -> &str {
    path.file_name().unwrap().to_str().unwrap()
}

fn notes(summary: &OperationSummary) -> Vec<(&str, &str)> {
    summary
        .skipped
        .iter()
        .map(|s| (s.path.as_str(), s.reason.as_str()))
        .collect()
}

#[track_caller]
fn assert_too_early<T: std::fmt::Debug>(result: Result<T, RustyRarError>) {
    match result {
        Err(RustyRarError::Damaged(text)) => assert_eq!(text, TOO_EARLY),
        other => panic!("{other:?}"),
    }
}

#[track_caller]
fn assert_next_is_missing<T: std::fmt::Debug>(result: Result<T, RustyRarError>) {
    match result {
        Err(RustyRarError::Rar(text)) => {
            assert_eq!(
                text,
                "cannot open the archive, or its next volume is missing"
            );
        }
        other => panic!("{other:?}"),
    }
}

// ---- Archives ----

const SIGNATURE: &[u8] = b"Rar!\x1a\x07\x01\0";
const MAIN: [u8; 3] = [1, 0, 0];
const END: [u8; 3] = [5, 0, 0];
const FILE: u8 = 2;
const SERVICE: u8 = 3;

/// All numbers here are below 128, so each takes one byte.
fn block(header: &[u8]) -> Vec<u8> {
    let body = [&[header.len() as u8][..], header].concat();
    [&crc32fast::hash(&body).to_le_bytes()[..], &body].concat()
}

/// A block with data. `split` is 8 or 16 if a part of it is in the volume before or after.
fn stored(kind: u8, name: &str, split: u8, part: &[u8], whole: &[u8]) -> Vec<u8> {
    let checked = if split & 16 == 0 { whole } else { part };
    let header = [
        &[kind, 2 | split, part.len() as u8, 4, whole.len() as u8, 0][..],
        &crc32fast::hash(checked).to_le_bytes(),
        &[0, 1, name.len() as u8],
        name.as_bytes(),
    ]
    .concat();
    [block(&header), part.to_vec()].concat()
}

fn file(name: &str) -> Vec<u8> {
    stored(FILE, name, 0, b"some data", b"some data")
}

fn whole() -> Vec<u8> {
    [
        SIGNATURE,
        &block(&MAIN),
        &file("a"),
        &file("b"),
        &block(&END),
    ]
    .concat()
}

#[test]
fn whole_archives_are_fine() {
    let fx = Fixture::new();
    let plain = whole();
    fx.assert_whole(&fx.write("t.rar", &plain), &["a", "b"]);
    fx.assert_whole(
        &fx.write("trailing.rar", &[&plain[..], b"and more"].concat()),
        &["a", "b"],
    );
    fx.assert_whole(
        &fx.write("zeros.rar", &[&plain[..], &[0; 5000]].concat()),
        &["a", "b"],
    );
    // A program in front, with things that look a bit like the start of an archive.
    let program = [&b"MZ Rar! Rar!\x1a\x07"[..], &[7; 100_000], b"RE~^"].concat();
    fx.assert_whole(
        &fx.write("program.rar", &[&program, &plain[..]].concat()),
        &["a", "b"],
    );
    // A comment, and a record of an unknown kind at the end.
    let comment = stored(SERVICE, "CMT", 0, b"a comment\0", b"a comment\0");
    let other = [block(&[77, 2 | 4, 5]), b"12345".to_vec()].concat();
    let parts = [
        SIGNATURE,
        &block(&MAIN),
        &comment,
        &file("a"),
        &other,
        &block(&END),
    ];
    fx.assert_whole(&fx.write("blocks.rar", &parts.concat()), &["a"]);
}

#[test]
fn a_cut_anywhere_is_found() {
    let fx = Fixture::new();
    let comment = stored(SERVICE, "CMT", 0, b"a comment\0", b"a comment\0");
    let start = [SIGNATURE, &block(&MAIN), &comment].concat();
    let whole = [&start[..], &file("a"), &file("b"), &block(&END)].concat();
    let program = [7; 1000];
    for (name, before) in [("t.rar", &[][..]), ("program.rar", &program)] {
        let bytes = [before, &whole].concat();
        for len in 0..bytes.len() {
            if len > 20 && len + 20 < before.len() {
                continue;
            }
            let archive = fx.write(name, &bytes[..len]);
            assert!(test(&archive).is_err(), "{name} {len}");
            let (result, names) = fx.extract(&archive, &[]);
            match result {
                Ok(summary) => assert_eq!(notes(&summary), [(name, TOO_EARLY)], "{len}"),
                Err(_) => assert!(names.is_empty(), "{name} {len}"),
            }
        }
        fx.assert_whole(&fx.write(name, &bytes), &["a", "b"]);
    }
    // After the first file, in the header of the second, and in the last record.
    let after_a = start.len() + file("a").len();
    for (len, names) in [
        (after_a, &["a"][..]),
        (after_a + 5, &["a"]),
        (after_a + 15, &["a"]),
        (after_a + file("b").len(), &["a", "b"]),
        (whole.len() - 1, &["a", "b"]),
    ] {
        fx.assert_cut(&fx.write("t.rar", &whole[..len]), names);
    }
}

#[test]
fn a_chosen_entry_that_was_cut_off_is_damage() {
    let fx = Fixture::new();
    let bytes = whole();
    let len = SIGNATURE.len() + block(&MAIN).len() + file("a").len();
    let archive = fx.write("t.rar", &bytes[..len]);
    let entry = |archive: &Path, name: &str| {
        let out = fx.0.path().join("entry");
        let tracker = ProgressTracker::noop("x");
        extract_entry_to(archive, name, None, &out, &tracker, &CancelToken::new())
    };
    let found = entry(&archive, "a").unwrap();
    assert_eq!(fs::read(&found.path).unwrap(), b"some data");
    assert_eq!(
        (found.skipped.len(), found.skipped[0].reason.as_str()),
        (1, TOO_EARLY)
    );
    assert_too_early(entry(&archive, "b"));

    let (result, names) = fx.extract(&archive, &["a"]);
    assert_eq!(notes(&result.unwrap()), [("t.rar", TOO_EARLY)]);
    assert_eq!(names, ["a"]);
    let (result, names) = fx.extract(&archive, &["a", "b"]);
    assert_too_early(result);
    assert!(names.is_empty());

    // In a whole archive it is just not there.
    let result = entry(&fx.write("whole.rar", &bytes), "c");
    assert!(
        matches!(result, Err(RustyRarError::EntryNotFound(_))),
        "{result:?}"
    );
}

#[test]
fn every_volume_needs_its_end() {
    let fx = Fixture::new();
    let first = [SIGNATURE, &block(&[1, 0, 1]), &file("a")].concat();
    let second = [SIGNATURE, &block(&[1, 0, 3, 1]), &file("b")].concat();
    let (goes_on, last) = (block(&[5, 0, 1]), block(&END));
    let write = |first_end: &[u8], second_end: &[u8]| {
        fx.write("v.part2.rar", &[&second, second_end].concat());
        fx.write("v.part1.rar", &[&first, first_end].concat())
    };
    fx.assert_whole(&write(&goes_on, &last), &["a", "b"]);
    // The library does not look for the second volume.
    fx.assert_cut(&write(b"", &last), &["a"]);
    fx.assert_cut(&write(&goes_on[..5], &last), &["a"]);
    fx.assert_cut(&write(&goes_on, b""), &["a", "b"]);
    // One more should follow.
    let archive = write(&goes_on, &goes_on);
    assert_next_is_missing(test(&archive));
    assert_next_is_missing(fx.extract(&archive, &[]).0);

    // With a file in both.
    let part = |split, data| stored(FILE, "s", split, data, b"some data");
    let first = [SIGNATURE, &block(&[1, 0, 1]), &part(16, b"some"), &goes_on].concat();
    let second = [SIGNATURE, &block(&[1, 0, 3, 1]), &part(8, b" data")].concat();
    let archive = fx.write("s.part1.rar", &first);
    fx.write("s.part2.rar", &[&second[..], &last].concat());
    fx.assert_whole(&archive, &["s"]);
    fx.write("s.part2.rar", &second);
    fx.assert_cut(&archive, &["s"]);
}

/// The library finds more names than `resolve_volume_set` knows.
#[test]
fn volumes_with_other_names_are_followed() {
    let part = |split, data| stored(FILE, "s", split, data, b"some data");
    let (main, goes_on, last) = (block(&[1, 0, 1]), block(&[5, 0, 1]), block(&END));
    let first = [SIGNATURE, &main, &file("a"), &part(16, b"some"), &goes_on].concat();
    // Nothing starts in the third one.
    let middle = [
        SIGNATURE,
        &block(&[1, 0, 3, 1]),
        &part(8 | 16, b" "),
        &goes_on,
    ]
    .concat();
    let third = [SIGNATURE, &block(&[1, 0, 3, 2]), &part(8, b"data")].concat();
    for names in [
        ["vol1.rar", "vol2.rar", "vol3.rar"],
        ["v.part1of3.rar", "v.part2of3.rar", "v.part3of3.rar"],
        ["työ 1.rar", "työ 2.rar", "työ 3.rar"],
    ] {
        let fx = Fixture::new();
        let archive = fx.write(names[0], &first);
        assert_next_is_missing(test(&archive));
        fx.write(names[1], &middle);
        fx.write(names[2], &[&third[..], &last].concat());
        fx.assert_whole(&archive, &["a", "s"]);
        fx.write(names[2], &third);
        fx.assert_cut(&archive, &["a", "s"]);

        // From the second one, only what starts there or later is seen.
        let whole = [SIGNATURE, &main, &file("a"), &goes_on].concat();
        let archive = fx.write(names[0], &whole);
        let rest = [SIGNATURE, &block(&[1, 0, 3, 1]), &file("b")].concat();
        let from_second = fx.write(names[1], &[&rest[..], &last].concat());
        fx.assert_whole(&archive, &["a", "b"]);
        fx.assert_whole(&from_second, &["b"]);
        fx.write(names[1], &rest);
        fx.assert_cut(&archive, &["a", "b"]);
        fx.assert_cut(&from_second, &["b"]);
    }
}

#[test]
fn archives_with_any_name_are_read() {
    let whole = whole();
    let first = [
        SIGNATURE,
        &block(&[1, 0, 1]),
        &file("a"),
        &block(&[5, 0, 1]),
    ]
    .concat();
    let second = [SIGNATURE, &block(&[1, 0, 3, 1]), &file("b"), &block(&END)].concat();
    for name in [
        "ä",
        "a\u{308}",
        "家",
        "é.rar",
        "🎉",
        ".rar\u{200D}.rar",
        ".001İPartiso.rar",
    ] {
        let fx = Fixture::new();
        fs::create_dir(fx.0.path().join(name)).unwrap();
        fx.assert_whole(&fx.write(&format!("{name}/{name}"), &whole), &["a", "b"]);
        fx.assert_whole(
            &fx.write(&format!("{name}/{name}.RAR"), &whole),
            &["a", "b"],
        );
        // Both ways to name the volumes, opened from any of them.
        for (one, two) in [("x.part1.rar", "x.part2.rar"), ("y.rar", "y.r00")] {
            let one = fx.write(&format!("{name}/{name}{one}"), &first);
            let two = fx.write(&format!("{name}/{name}{two}"), &second);
            fx.assert_whole(&one, &["a", "b"]);
            fx.assert_whole(&two, &["a", "b"]);
        }
    }
}

/// There the record at the end is optional.
#[test]
fn the_older_format_is_not_checked() {
    let block = |body: &[u8]| [&crc32fast::hash(body).to_le_bytes()[..2], body].concat();
    let data = b"some data";
    let size = (data.len() as u32).to_le_bytes();
    let file = [
        &[0x74, 0, 0x80, 33, 0][..],
        &size,
        &size,
        &[3],
        &crc32fast::hash(data).to_le_bytes(),
        &[0, 0, 0x21, 0x50, 29, 0x30, 1, 0, 0xa4, 0x81, 0, 0, b'a'],
    ]
    .concat();
    let main = block(&[0x73, 0, 0, 13, 0, 0, 0, 0, 0, 0, 0]);
    let fx = Fixture::new();
    let bytes = [&b"Rar!\x1a\x07\0"[..], &main, &block(&file), data].concat();
    fx.assert_whole(&fx.write("old.rar", &bytes), &["a"]);
}

/// Two volumes whose names only the library puts together, with the files `vol2.rar` and `b`.
#[cfg(unix)]
fn oddly_named(fx: &Fixture) -> [PathBuf; 2] {
    let first = [
        SIGNATURE,
        &block(&[1, 0, 1]),
        &file("vol2.rar"),
        &block(&[5, 0, 1]),
    ]
    .concat();
    let second = [SIGNATURE, &block(&[1, 0, 3, 1]), &file("b"), &block(&END)].concat();
    [fx.write("vol1.rar", &first), fx.write("vol2.rar", &second)]
}

#[cfg(unix)]
fn extract_here(archive: &Path, overwrite: bool) -> OperationSummary {
    let opts = ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Here,
        password: None,
        selected_entries: Vec::new(),
        overwrite,
        name_encoding: Default::default(),
    };
    extract_archive(&opts, 1, &ProgressTracker::noop("x"), &CancelToken::new()).unwrap()
}

#[cfg(unix)]
#[test]
fn a_volume_that_only_the_library_finds_is_not_replaced() {
    let fx = Fixture::new();
    let [first, second] = oddly_named(&fx);
    let before = fs::read(&second).unwrap();
    let summary = extract_here(&first, true);
    assert_eq!(fs::read(&second).unwrap(), before);
    assert!(fx.0.path().join("vol2 2.rar").is_file() && fx.0.path().join("b").is_file());
    let told = notes(&summary);
    assert!(
        told.len() == 1 && told[0].0 == "vol2.rar" && told[0].1.contains("'vol2 2.rar'"),
        "{told:?}"
    );
}

#[cfg(target_os = "macos")]
#[test]
fn the_mark_of_a_volume_that_only_the_library_finds_counts() {
    const NAME: &str = "com.apple.quarantine";
    let fx = Fixture::new();
    let [first, second] = oddly_named(&fx);
    xattr::set(&second, NAME, b"0083;00000000;Test;").unwrap();
    let opts = ExtractOptions {
        archive_path: first,
        target: ExtractTarget::ToFolder,
        password: None,
        selected_entries: Vec::new(),
        overwrite: false,
        name_encoding: Default::default(),
    };
    let tracker = ProgressTracker::noop("x");
    let summary = extract_archive(&opts, 1, &tracker, &CancelToken::new()).unwrap();
    assert!(summary.skipped.is_empty(), "{:?}", summary.skipped);
    for name in ["", "vol2.rar", "b"] {
        let path = summary.output_path.join(name);
        assert_eq!(
            xattr::get(&path, NAME).unwrap().as_deref(),
            Some(&b"0083;00000000;Test;"[..]),
            "'{name}'"
        );
    }
}
