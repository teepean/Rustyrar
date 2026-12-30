//! ISO files that are small, but whose lists of files point to the same data again and again.
//! libarchive would read it each time, in one call that cannot be cancelled.
#![cfg(target_os = "macos")]

use rustyrar_core::{
    ArchiveEntry, CancelToken, ExtractOptions, ExtractTarget, LinkKind, OperationSummary,
    ProgressTracker, RustyRarError, SkippedEntry, TestSummary, extract_archive_with, list_archive,
    preview_entry, test_archive,
};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::time::{Duration, Instant};
use tempfile::TempDir;

const BLOCK: usize = 2048;
/// Where the root folder is. The block before it has the data of a file.
const ROOT: u32 = 21;
const DIR: u32 = 0o40_755;
const FILE: u32 = 0o100_644;
const LINK: u32 = 0o120_777;
/// Marks that the additions of Rock Ridge follow.
const START: [u8; 7] = *b"SP\x07\x01\xbe\xef\0";

/// A number in both byte orders.
fn both(number: u32) -> Vec<u8> {
    [number.to_le_bytes(), number.to_be_bytes()].concat()
}

fn both_short(number: u16) -> Vec<u8> {
    [number.to_le_bytes(), number.to_be_bytes()].concat()
}

/// An entry of a folder. The last flag is for what has more than one part.
fn record(block: u32, size: usize, flags: u8, name: &[u8], extra: &[u8]) -> Vec<u8> {
    let mut record = [
        &[0, 0][..],
        &both(block),
        &both(size as u32),
        &[126, 1, 1, 0, 0, 0, 0],
    ]
    .concat();
    record.extend(
        [
            &[flags, 0, 0][..],
            &both_short(1),
            &[name.len() as u8],
            name,
        ]
        .concat(),
    );
    record.resize(record.len().next_multiple_of(2), 0);
    record.extend(extra);
    record.resize(record.len().next_multiple_of(2), 0);
    record[0] = u8::try_from(record.len()).unwrap();
    record
}

/// Rock Ridge: what kind of file it is.
fn mode(mode: u32) -> Vec<u8> {
    [
        &b"PX\x24\x01"[..],
        &both(mode),
        &both(1),
        &both(0),
        &both(0),
    ]
    .concat()
}

/// Rock Ridge: more is at another place.
fn more(block: u32, start: u32, len: usize) -> Vec<u8> {
    [
        &b"CE\x1c\x01"[..],
        &both(block),
        &both(start),
        &both(len as u32),
    ]
    .concat()
}

/// Records do not cross the end of a block.
fn blocks(records: &[Vec<u8>]) -> Vec<u8> {
    let mut data = Vec::new();
    for record in records {
        if data.len() % BLOCK + record.len() > BLOCK {
            data.resize(data.len().next_multiple_of(BLOCK), 0);
        }
        data.extend(record);
    }
    data.resize(data.len().next_multiple_of(BLOCK), 0);
    data
}

/// A folder at `block` that is in the root folder.
fn folder(block: u32, entries: &[Vec<u8>]) -> Vec<u8> {
    let with = |len| {
        let own = [
            record(block, len, 2, b"\0", &[&START[..], &mode(DIR)].concat()),
            record(ROOT, BLOCK, 2, b"\x01", &mode(DIR)),
        ];
        blocks(&[&own[..], entries].concat())
    };
    with(with(0).len())
}

/// An image with this root folder and what follows it.
fn image(root: &[u8], rest: &[u8]) -> Vec<u8> {
    let table = |location: [u8; 4], parent: [u8; 2]| {
        let mut table = [&[1, 0][..], &location, &parent, &[0, 0]].concat();
        table.resize(BLOCK, 0);
        table
    };
    let count = ROOT + ((root.len() + rest.len()) / BLOCK) as u32 + 16;
    let mut volume = [
        &b"\x01CD001\x01\0"[..],
        &[b' '; 64],
        &[0; 8],
        &both(count),
        &[0; 32],
    ]
    .concat();
    volume.extend(
        [
            both_short(1),
            both_short(1),
            both_short(BLOCK as u16),
            both(10),
        ]
        .concat(),
    );
    volume.extend([18u32, 0].map(u32::to_le_bytes).concat());
    volume.extend([19u32, 0].map(u32::to_be_bytes).concat());
    volume.extend(record(ROOT, root.len(), 2, b"\0", &[]));
    volume.resize(813, b' ');
    volume.extend([&[b'0'; 16][..], &[0]].concat().repeat(4));
    volume.extend([1, 0]);
    volume.resize(BLOCK, 0);
    let mut end = b"\xffCD001\x01".to_vec();
    end.resize(BLOCK, 0);

    let mut image = vec![0; 16 * BLOCK];
    image.extend([volume, end].concat());
    image.extend(table(ROOT.to_le_bytes(), 1u16.to_le_bytes()));
    image.extend(table(ROOT.to_be_bytes(), 1u16.to_be_bytes()));
    image.extend([b'd'; BLOCK]);
    image.extend([root, rest].concat());
    image.resize(image.len() + 16 * BLOCK, 0);
    assert_eq!(image.len(), count as usize * BLOCK);
    image
}

/// Blocks with `text` as often as it fits, each of which points to the next one.
fn chain(first: u32, count: u32, text: &[u8]) -> Vec<u8> {
    let mut data = Vec::new();
    for i in 0..count {
        let mut block = text.repeat((BLOCK - 28) / text.len());
        if i + 1 < count {
            block.extend(more(first + i + 1, 0, BLOCK));
        }
        block.resize(BLOCK, 0);
        data.extend(block);
    }
    data
}

/// Much longer than any of this takes, also on a slow and busy computer.
const FOREVER: Duration = Duration::from_secs(600);

/// Do something that would never end if a check were missing. How fast it is does not matter here:
/// whether libarchive was spared the work shows in the result, and that is what the tests look at.
fn ends<T: Send + 'static>(what: &str, work: impl FnOnce() -> T + Send + 'static) -> T {
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || sender.send(work()));
    receiver
        .recv_timeout(FOREVER)
        .unwrap_or_else(|_| panic!("{what} does not end"))
}

fn write(tmp: &TempDir, data: &[u8]) -> PathBuf {
    let path = tmp.path().join("t.iso");
    fs::write(&path, data).unwrap();
    path
}

fn test(archive: &Path) -> Result<TestSummary, RustyRarError> {
    test_archive(
        archive,
        None,
        &ProgressTracker::noop("test"),
        &CancelToken::new(),
    )
}

fn extract(archive: &Path, dest: &Path) -> Result<(), RustyRarError> {
    extract_all(archive, dest).map(|_| ())
}

/// Nothing works with this image, and the error has this text.
fn assert_refused(case: &str, data: &[u8], text: &str) {
    assert!(data.len() < 1 << 20, "{case} is too large to show anything");
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    let dest = tmp.path().join("dest");
    type Work = fn(&Path, &Path) -> Option<RustyRarError>;
    let works: [(&str, Work); 4] = [
        ("list", |archive, _| list_archive(archive, None).err()),
        ("test", |archive, _| test(archive).err()),
        ("extract", |archive, dest| extract(archive, dest).err()),
        ("preview", |archive, _| {
            preview_entry(archive, "missing", None).err()
        }),
    ];
    for (name, work) in works {
        let (archive, dest) = (archive.clone(), dest.clone());
        let error = ends(&format!("{case}: {name}"), move || work(&archive, &dest));
        let error = error.unwrap_or_else(|| panic!("{case}: {name} works"));
        let is_expected = matches!(
            error,
            RustyRarError::Damaged(_) | RustyRarError::UnsupportedFormat(_)
        );
        assert!(
            is_expected && error.to_string().contains(text),
            "{case}: {name}: {error:?}"
        );
    }
    assert!(!dest.exists(), "{case}");
}

fn entries(data: &[u8]) -> Vec<ArchiveEntry> {
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    ends("list", move || list_archive(&archive, None))
        .unwrap()
        .entries
}

const REPEATS: &str = "repeats itself";
const LABEL: &str = "without its Rock Ridge part";

/// Everything works with this image, but only with the plain names, and it says so.
fn assert_plain(case: &str, data: &[u8], count: usize) {
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    let path = archive.clone();
    let listing = ends(&format!("{case}: list"), move || list_archive(&path, None)).unwrap();
    assert!(
        listing.format_label.contains(LABEL),
        "{case}: {}",
        listing.format_label
    );
    assert_eq!(listing.entries.len(), count, "{case}");
    assert!(
        listing
            .entries
            .iter()
            .all(|entry| entry.link_kind != Some(LinkKind::Symbolic)),
        "{case}"
    );
    let path = archive.clone();
    let tested = ends(&format!("{case}: test"), move || test(&path)).unwrap();
    assert!(
        tested
            .skipped
            .iter()
            .any(|note| note.reason.contains("Rock Ridge")),
        "{case}"
    );
    let dest = tmp.path().join("dest");
    let extracted = ends(&format!("{case}: extract"), move || {
        extract_all(&archive, &dest)
    })
    .unwrap();
    assert!(
        tested
            .skipped
            .iter()
            .all(|note| extracted.skipped.contains(note)),
        "{case}"
    );
}

/// A record that libarchive steps over by its length, although it is too short.
fn short_record() -> Vec<u8> {
    let mut record = vec![0; 34];
    (record[0], record[32], record[33]) = (33, 1, 1);
    record
}

/// A link whose additions go on at `block`.
fn link(name: &str, block: u32, len: usize) -> Vec<u8> {
    record(
        0,
        0,
        0,
        name.as_bytes(),
        &[mode(LINK), more(block, 0, len)].concat(),
    )
}

#[test]
fn entries_that_share_a_long_chain_lose_their_additions() {
    let short = b"SL\x0f\x01\0\0\x08xxxxxxxx";
    // The text of all links together would take 600 MB.
    let long = [&b"SL\xfa\x01\x01\x01\xf3"[..], &[b'x'; 243]].concat();
    for (case, text) in [("time", &short[..]), ("memory", &long)] {
        let links = |chain_at| {
            let links: Vec<_> = (0..1000)
                .map(|i| link(&format!("F{i:06}"), chain_at, BLOCK))
                .collect();
            folder(ROOT, &links)
        };
        let chain_at = ROOT + (links(0).len() / BLOCK) as u32;
        assert_plain(
            case,
            &image(&links(chain_at), &chain(chain_at, 300, text)),
            1000,
        );
    }
    // Also if it is only a little.
    let root = folder(ROOT, &[link("A", ROOT + 1, 9), link("B", ROOT + 1, 9)]);
    let mut block = b"SL\x09\x01\0\0\x02to".to_vec();
    block.resize(BLOCK, 0);
    assert_plain("little", &image(&root, &block), 2);
}

/// A block whose additions go on in the same block.
fn endless(at: u32) -> Vec<u8> {
    let mut block = more(at, 0, 28);
    block.resize(BLOCK, 0);
    block
}

#[test]
fn a_chain_that_does_not_end_is_not_followed() {
    let at = ROOT + 1;
    let to_itself = folder(ROOT, &[link("L", at, 28)]);
    assert_plain("itself", &image(&to_itself, &endless(at)), 1);

    // Two ways in each block make 2 ^ 40 in all.
    let root = folder(ROOT, &[link("L", at, 56)]);
    let mut two = Vec::new();
    for i in 0..40 {
        two.extend(more(at + i + 1, 0, 56).repeat(2));
        two.resize((i as usize + 1) * BLOCK, 0);
    }
    two.extend(mode(LINK));
    two.resize(41 * BLOCK, 0);
    assert_plain("two ways", &image(&root, &two), 1);
}

/// libarchive goes on after such a record, so an endless chain could hide there.
#[test]
fn a_record_that_is_too_short_is_refused() {
    let at = ROOT + 1;
    for hidden in [link("L", at, 28), record(0, 0, 0, b"A", &mode(FILE))] {
        let root = folder(ROOT, &[short_record(), hidden]);
        assert_refused("short", &image(&root, &endless(at)), "wrong length");
    }
}

/// With Rock Ridge, a folder is what its mode says. Without, it is what its flag says.
#[test]
fn folders_that_share_their_data_are_refused() {
    // The data of the file is before the folders, so libarchive goes back between them.
    let mut kids = vec![record(ROOT - 1, 4, 0, b"A", &mode(FILE))];
    kids.extend((0..5000).map(|i| record(0, 0, 0, format!("{i:06}").as_bytes(), &mode(FILE))));
    let build = |flags, kind, first: &[Vec<u8>]| {
        let root = |at| {
            let len = folder(at, &kids).len();
            let entry = |i: u32| record(at, len, flags, format!("D{i:05}").as_bytes(), &mode(kind));
            folder(
                ROOT,
                &[first, &(0..60).map(entry).collect::<Vec<_>>()].concat(),
            )
        };
        let at = ROOT + (root(0).len() / BLOCK) as u32;
        image(&root(at), &folder(at, &kids))
    };
    // After the end of the additions, libarchive would ignore those of all other entries.
    let end = record(0, 0, 0, b"0", &[&mode(FILE)[..], b"ST\x04\x01"].concat());
    assert_refused("both", &build(2, DIR, &[]), REPEATS);
    assert_refused("only the flag", &build(2, FILE, &[]), REPEATS);
    assert_refused(
        "the flag, after an end",
        &build(2, FILE, std::slice::from_ref(&end)),
        REPEATS,
    );
    // These are files then.
    assert_plain("only the mode", &build(0, DIR, &[]), 60);
    assert_plain("only the mode, after an end", &build(0, DIR, &[end]), 61);
}

/// The other volume has names in UTF-16, and only its root folder has the start of Rock Ridge.
#[test]
fn additions_that_start_in_the_second_volume_are_not_used() {
    let at = ROOT + 1;
    let main = blocks(&[
        record(ROOT, BLOCK, 2, b"\0", &[]),
        record(ROOT, BLOCK, 2, b"\x01", &[]),
    ]);
    let build = |flags, kind, extra: Vec<u8>, kids: &[u8]| {
        let own = [
            record(at, BLOCK, 2, b"\0", &[&START[..], &mode(DIR)].concat()),
            record(at, BLOCK, 2, b"\x01", &mode(DIR)),
        ];
        let extra = [mode(kind), extra].concat();
        let entries = (0..15u8).map(|i| record(at + 1, kids.len(), flags, &[0, b'A' + i], &extra));
        let second = blocks(&own.into_iter().chain(entries).collect::<Vec<_>>());
        with_volume(image(&main, &[&second, kids].concat()), 2, at)
    };
    let kids = blocks(
        &(0..40_000)
            .map(|i| record(0, 0, 0, &u32::to_be_bytes(i), &[]))
            .collect::<Vec<_>>(),
    );
    assert_refused(
        "folders",
        &build(2, FILE, Vec::new(), &kids[..400 * BLOCK]),
        REPEATS,
    );
    // They are never followed, and without a start in the main volume nothing is missing.
    let data = build(0, LINK, more(at + 1, 0, 28), &endless(at + 1));
    let names: Vec<_> = entries(&data).into_iter().map(|entry| entry.path).collect();
    assert_eq!(names.concat(), "ABCDEFGHIJKLMNO");
}

/// Each of these makes libarchive read the rest in another way than the simple form.
#[test]
fn unusual_additions_are_not_used() {
    let file = |extra: &[u8]| vec![record(0, 0, 0, b"A", extra)];
    let with_mode = |extra: &[u8]| file(&[&mode(FILE)[..], extra].concat());
    let at = ROOT + 1;
    for (case, entries) in [
        ("none", file(&[])),
        ("end", with_mode(b"ST\x04\x01")),
        ("second start", with_mode(&START)),
        ("rest", with_mode(b"xxxx")),
        ("too long", with_mode(b"NM\x40\x01\0abc")),
        ("wrong mode", file(&mode(DIR))),
        ("over the end of a block", with_mode(&more(at, 2040, 28))),
        ("empty", with_mode(&more(at, 0, 0))),
        ("behind the file", with_mode(&more(1 << 20, 0, 28))),
        ("behind any file", with_mode(&more(u32::MAX, 0, BLOCK))),
        (
            "overlap",
            [
                with_mode(&more(at, 0, 28)),
                vec![record(0, 0, 0, b"B", &more(at, 9, 9))],
            ]
            .concat(),
        ),
    ] {
        let count = entries.len();
        let block = b"NM\x09\x01\0long".repeat(BLOCK / 9 + 1);
        assert_plain(
            case,
            &image(&folder(ROOT, &entries), &block[..BLOCK]),
            count,
        );
    }
}

/// libarchive goes through all folders above each entry.
#[test]
fn folders_that_are_too_deep_are_refused() {
    let build = |count: u32| {
        let kids = |at: u32| match at - ROOT {
            i if i < count => vec![record(at + 1, BLOCK, 2, b"D", &mode(DIR))],
            _ => Vec::new(),
        };
        let mut all = (ROOT..=ROOT + count).map(|at| folder(at, &kids(at)));
        image(&all.next().unwrap(), &all.collect::<Vec<_>>().concat())
    };
    assert_eq!(entries(&build(400)).len(), 400);
    assert_refused("deep", &build(450), "too deep");
}

#[test]
fn volumes_with_different_blocks_are_refused() {
    let mut data = image(&folder(ROOT, &[]), &[]);
    data.copy_within(16 * BLOCK..18 * BLOCK, 17 * BLOCK);
    data[17 * BLOCK + 128..17 * BLOCK + 132].copy_from_slice(&both_short(512));
    assert_refused("sizes", &data, "different sizes");
}

#[test]
fn an_iso_with_a_very_long_name_for_many_files_is_refused() {
    let text = [&b"NM\xfa\x01\x01"[..], &[b'n'; 245]].concat();
    // A folder whose name has 500,000 characters, and one with 59,000 and enough files.
    for (blocks, files, refusal) in [(256, 300, "more than 64 KB"), (30, 2300, "128 MB of names")] {
        let names = chain(ROOT + 1, blocks, &text);
        let at = ROOT + 1 + blocks;
        let kids: Vec<_> = (0..files)
            .map(|i| record(0, 0, 0, format!("{i:06}").as_bytes(), &mode(FILE)))
            .collect();
        let kids = folder(at, &kids);
        let extra = [mode(DIR), more(ROOT + 1, 0, BLOCK)].concat();
        let root = folder(ROOT, &[record(at, kids.len(), 2, b"D", &extra)]);
        let data = image(&root, &[names, kids].concat());
        if files < 1000 {
            assert_refused("names", &data, refusal);
            continue;
        }
        // Only what keeps all names in memory has a limit for all of them: a preview keeps none.
        let tmp = TempDir::new().unwrap();
        let archive = write(&tmp, &data);
        let dest = tmp.path().join("dest");
        let errors = [
            list_archive(&archive, None).err(),
            test(&archive).err(),
            extract(&archive, &dest).err(),
        ];
        for error in errors {
            let error = error.expect("it works");
            assert!(
                matches!(error, RustyRarError::UnsupportedFormat(_)),
                "{error:?}"
            );
            assert!(error.to_string().contains(refusal), "{error}");
        }
        assert!(!dest.exists());
        let preview = preview_entry(&archive, "missing", None);
        assert!(matches!(preview, Err(RustyRarError::EntryNotFound(_))));
    }
}

/// Rock Ridge: a folder that was moved here, and the place where it belongs.
const MOVED: &[u8] = b"RE\x04\x01";

fn place(block: u32) -> Vec<u8> {
    [&b"CL\x0c\x01"[..], &both(block)].concat()
}

/// The entry of a folder with one block at `block`.
fn dir(name: &str, block: u32, extra: &[u8]) -> Vec<u8> {
    record(
        block,
        BLOCK,
        2,
        name.as_bytes(),
        &[&mode(DIR)[..], extra].concat(),
    )
}

/// The entry that marks where the moved folder at `block` belongs. It has no data of its own.
fn placed(name: &str, block: u32) -> Vec<u8> {
    record(
        0,
        0,
        0,
        name.as_bytes(),
        &[mode(DIR), place(block)].concat(),
    )
}

/// An image with these folders. The first is the root folder, and the second holds the moved ones.
fn folders(all: &[Vec<Vec<u8>>]) -> Vec<u8> {
    let mut all = (ROOT..).zip(all).map(|(at, entries)| {
        let data = folder(at, entries);
        assert_eq!(data.len(), BLOCK, "folder {at}");
        data
    });
    image(&all.next().unwrap(), &all.collect::<Vec<_>>().concat())
}

/// The folder that holds the moved ones, as common programs name it.
fn holder(block: u32, size: usize) -> Vec<u8> {
    record(
        block,
        size,
        2,
        b"RR_MOVED",
        &[&mode(DIR)[..], b"NM\x0d\x01\0rr_moved"].concat(),
    )
}

/// Moved folders that are inside each other: each has a folder `s`, and in it the place of the next
/// one. The innermost has `kids` folders, and the place of the outermost is in the folder `S`.
fn nested(levels: u32, kids: u32) -> Vec<u8> {
    let name = |i: u32| format!("{i:06}");
    let inner =
        |first: u32| -> Vec<_> { (0..kids).map(|i| dir(&name(i), first + i, &[])).collect() };
    let inner_len = folder(0, &inner(0)).len();
    let held = |at: &dyn Fn(u32) -> u32| -> Vec<_> {
        let extra = [mode(DIR), MOVED.to_vec()].concat();
        let size = |i| if i == 0 { inner_len } else { BLOCK };
        (0..levels)
            .map(|i| record(at(i), size(i), 2, name(i).as_bytes(), &extra))
            .collect()
    };
    let held_len = folder(0, &held(&|_| 0)).len();
    // The root folder, the holder, the innermost with its folders, two for each other level, `S`.
    let holder_at = ROOT + 1;
    let inner_at = holder_at + (held_len / BLOCK) as u32;
    let kids_at = inner_at + (inner_len / BLOCK) as u32;
    let level_at = |i: u32| {
        if i == 0 {
            inner_at
        } else {
            kids_at + kids + (i - 1) * 2
        }
    };
    let top_at = level_at(levels);

    let root = folder(ROOT, &[holder(holder_at, held_len), dir("S", top_at, &[])]);
    assert_eq!(root.len(), BLOCK);
    let mut rest = folder(holder_at, &held(&level_at));
    rest.extend(folder(inner_at, &inner(kids_at)));
    (0..kids).for_each(|i| rest.extend(folder(kids_at + i, &[])));
    for i in 1..levels {
        rest.extend(folder(level_at(i), &[dir("s", level_at(i) + 1, &[])]));
        rest.extend(folder(level_at(i) + 1, &[placed("c", level_at(i - 1))]));
    }
    rest.extend(folder(top_at, &[placed("c", level_at(levels - 1))]));
    image(&root, &rest)
}

/// How many entries `nested` has without Rock Ridge.
fn nested_plain(levels: usize, kids: usize) -> usize {
    1 + levels + kids + 2 * (levels - 1) + 2
}

fn paths(data: &[u8]) -> Vec<String> {
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    let listing = ends("list", move || list_archive(&archive, None)).unwrap();
    assert!(
        !listing.format_label.contains(LABEL),
        "{}",
        listing.format_label
    );
    listing
        .entries
        .into_iter()
        .map(|entry| entry.path)
        .collect()
}

/// Folders that are deeper than the format allows are stored in a folder of their own, and a mark is
/// where they belong.
#[test]
fn moved_folders_are_shown_where_they_belong() {
    let all = paths(&nested(3, 2));
    let inner = "S/000002/s/000001/s/000000";
    let expected = [
        "S",
        "S/000002",
        "S/000002/s",
        "S/000002/s/000001",
        "S/000002/s/000001/s",
        inner,
    ];
    let kids = [format!("{inner}/000000"), format!("{inner}/000001")];
    assert_eq!(all, [&expected.map(str::to_owned)[..], &kids].concat());

    // Many of them, in one folder and inside each other.
    let moved: Vec<_> = (0..20)
        .map(|i| dir(&format!("M{i}"), ROOT + 3 + i, MOVED))
        .collect();
    let places: Vec<_> = (0..20)
        .map(|i| placed(&format!("P{i}"), ROOT + 3 + i))
        .collect();
    let mut all = vec![
        vec![holder(ROOT + 1, BLOCK), dir("D", ROOT + 2, &[])],
        moved,
        places,
    ];
    all.extend((0..20).map(|i| vec![record(0, 0, 0, format!("F{i}").as_bytes(), &mode(FILE))]));
    let all = paths(&folders(&all));
    assert_eq!(all.len(), 1 + 20 + 20, "{all:?}");
    assert!(all.contains(&"D/M7/F7".to_owned()), "{all:?}");
    assert_eq!(paths(&nested(60, 300)).len(), 1 + 60 + 59 + 300);
}

/// libarchive looks for the folder above a moved one that is not connected yet, without an end.
#[test]
fn moved_folders_in_a_ring_are_not_used() {
    let (holder_at, a, in_a, b) = (ROOT + 1, ROOT + 2, ROOT + 3, ROOT + 4);
    let ring = folders(&[
        vec![holder(holder_at, BLOCK)],
        vec![dir("A", a, MOVED), dir("B", b, MOVED)],
        vec![dir("s", in_a, &[])],
        vec![placed("c", b)],
        vec![placed("c", a)],
    ]);
    assert_plain("ring", &ring, 6);
}

/// libarchive moves all folders in a moved one again for each one around it, and goes through the
/// folders above each of them.
#[test]
fn moved_folders_that_are_too_much_work_are_not_used() {
    assert_plain("deep", &nested(2000, 1), nested_plain(2000, 1));
    assert_plain("deep and wide", &nested(150, 4000), nested_plain(150, 4000));
    // More levels than any system can have in a path.
    assert_plain("levels", &nested(210, 1), nested_plain(210, 1));
}

/// libarchive would refuse them, show them twice, or leave them where they are stored.
#[test]
fn moved_folders_without_the_usual_form_are_not_used() {
    let at = ROOT + 1;
    let root = |more: Vec<u8>| vec![holder(at, BLOCK), dir("D", at + 1, &[]), more];
    let file = record(0, 0, 0, b"F", &mode(FILE));
    for (case, all, count) in [
        (
            "no place",
            vec![
                root(file.clone()),
                vec![dir("M", at + 2, MOVED)],
                vec![file.clone()],
                vec![],
            ],
            5,
        ),
        (
            "no folder",
            vec![
                root(file.clone()),
                vec![],
                vec![placed("P", at + 2)],
                vec![],
            ],
            4,
        ),
        (
            "two places",
            vec![
                root(file.clone()),
                vec![dir("M", at + 2, MOVED)],
                vec![placed("P", at + 2), placed("Q", at + 2)],
                vec![],
            ],
            6,
        ),
        (
            "outside",
            vec![
                root(dir("M", at + 2, MOVED)),
                vec![],
                vec![placed("P", at + 2)],
                vec![],
            ],
            4,
        ),
        (
            "in the root folder",
            vec![
                root(placed("P", at + 2)),
                vec![dir("M", at + 2, MOVED)],
                vec![],
                vec![],
            ],
            4,
        ),
        (
            "in the holder",
            vec![
                root(file.clone()),
                vec![dir("M", at + 2, MOVED), placed("P", at + 2)],
                vec![],
                vec![],
            ],
            5,
        ),
        (
            "deeper",
            vec![
                root(file.clone()),
                vec![dir("N", at + 2, &[])],
                vec![placed("P", at + 3)],
                vec![dir("M", at + 3, MOVED)],
                vec![],
            ],
            6,
        ),
        (
            "both",
            vec![
                root(file),
                vec![dir("M", at + 2, &[MOVED, &place(at + 2)[..]].concat())],
                vec![],
                vec![],
            ],
            4,
        ),
    ] {
        assert_plain(case, &folders(&all), count);
    }
}

/// Make the main volume of an image the first of two. The other one has the root folder at `root`.
fn with_volume(mut data: Vec<u8>, kind: u8, root: u32) -> Vec<u8> {
    // The end of the list of volumes moves by one block, to where the first path table was.
    let end = data[17 * BLOCK..18 * BLOCK].to_vec();
    let mut volume = data[16 * BLOCK..17 * BLOCK].to_vec();
    volume[0] = kind;
    if kind == 2 {
        // Names in UTF-16.
        volume[88..91].copy_from_slice(b"%/E");
    }
    volume[158..166].copy_from_slice(&both(root));
    data[17 * BLOCK..18 * BLOCK].copy_from_slice(&volume);
    data[18 * BLOCK..19 * BLOCK].copy_from_slice(&end);
    data
}

/// Then it is not clear which volume libarchive takes, so it gets none of the additions.
#[test]
fn additions_that_are_not_used_because_of_another_volume_are_reported() {
    let long = record(
        0,
        0,
        0,
        b"A",
        &[&mode(FILE)[..], b"NM\x09\x01\0long"].concat(),
    );
    let data = image(
        &folder(ROOT, std::slice::from_ref(&long)),
        &folder(ROOT + 1, &[long]),
    );
    assert_plain("two main volumes", &with_volume(data, 1, ROOT + 1), 1);

    // The root folder of the main volume has nothing that a system would show, as `hdiutil` writes
    // it. The other volume has no additions at all.
    let link = record(
        0,
        0,
        0,
        b"L",
        &[&mode(LINK)[..], b"SL\x09\x01\0\0\x02to"].concat(),
    );
    let mut main = folder(ROOT, &[link]);
    main[41..43].copy_from_slice(b"ER");
    let own = |name: &[u8]| record(ROOT + 1, BLOCK, 2, name, &[]);
    let other = blocks(&[own(b"\0"), own(b"\x01"), record(0, 0, 0, &[0, b'L'], &[])]);
    assert_plain(
        "only in the main volume",
        &with_volume(image(&main, &other), 2, ROOT + 1),
        1,
    );
}

/// The content of a file as zisofs stores it: blocks of 32 KB, each compressed on its own.
fn zisofs(content: &[u8]) -> Vec<u8> {
    use std::io::Write;
    let parts: Vec<Vec<u8>> = content
        .chunks(1 << 15)
        .map(|part| {
            let mut packer =
                flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
            packer.write_all(part).unwrap();
            packer.finish().unwrap()
        })
        .collect();
    let size = (content.len() as u32).to_le_bytes();
    let mut data = [
        &[0x37, 0xe4, 0x53, 0x96, 0xc9, 0xdb, 0xd6, 0x07][..],
        &size,
        &[4, 15, 0, 0],
    ]
    .concat();
    // Where each block starts, and where the last one ends.
    let mut at = data.len() + 4 * (parts.len() + 1);
    for part in &parts {
        data.extend((at as u32).to_le_bytes());
        at += part.len();
    }
    data.extend((at as u32).to_le_bytes());
    data.extend(parts.concat());
    data
}

fn extract_all(archive: &Path, dest: &Path) -> Result<OperationSummary, RustyRarError> {
    let options = ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Custom(dest.to_owned()),
        password: None,
        selected_entries: Vec::new(),
        overwrite: true,
        name_encoding: Default::default(),
    };
    let tracker = ProgressTracker::noop("extract");
    extract_archive_with(&options, 0, &tracker, &CancelToken::new(), None)
}

/// Only Rock Ridge tells that a file is compressed. Without it, libarchive gives the stored bytes.
#[test]
fn a_compressed_file_is_not_written_as_it_is_stored() {
    let content: Vec<u8> = (0..70_000u32).flat_map(|i| (i / 7).to_le_bytes()).collect();
    let stored = zisofs(&content);
    assert!(stored.len() < content.len() / 2);
    let build = |extra: &[u8]| {
        let packed = [&b"ZF\x10\x01pz\x04\x0f"[..], &both(content.len() as u32)].concat();
        let root = folder(
            ROOT,
            &[
                record(
                    ROOT + 1,
                    stored.len(),
                    0,
                    b"A",
                    &[mode(FILE), packed].concat(),
                ),
                record(ROOT - 1, 4, 0, b"B", &[&mode(FILE)[..], extra].concat()),
            ],
        );
        let mut rest = stored.clone();
        rest.resize(rest.len().next_multiple_of(BLOCK), 0);
        image(&root, &rest)
    };
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, &build(&[]));
    let dest = tmp.path().join("simple");
    let summary = extract_all(&archive, &dest).unwrap();
    assert_eq!(summary.skipped, []);
    assert!(fs::read(dest.join("A")).unwrap() == content);
    assert_eq!(
        test(&archive).unwrap().bytes_verified,
        content.len() as u64 + 4
    );

    // With an end mark, the additions are not used.
    let archive = write(&tmp, &build(b"ST\x04\x01"));
    let dest = tmp.path().join("unusual");
    let summary = extract_all(&archive, &dest).unwrap();
    assert_eq!(fs::read(dest.join("B")).unwrap(), b"dddd");
    assert!(!dest.join("A").exists());
    let reported = |entry: &SkippedEntry| entry.path == "A" && entry.reason.contains("compressed");
    assert!(
        summary.skipped.iter().any(reported),
        "{:?}",
        summary.skipped
    );
    let error = test(&archive).unwrap_err();
    assert!(
        matches!(error, RustyRarError::UnsupportedFormat(_)),
        "{error:?}"
    );
    assert!(error.to_string().contains("compressed"), "{error}");
    let preview = preview_entry(&archive, "A", None);
    assert!(preview.is_err_and(|error| error.to_string().contains("compressed")));
}

/// libarchive uses what stands in the entry when it takes the entry from its queue, and what
/// stands elsewhere only later, or never. So nothing that decides about the tree may be there twice.
#[test]
fn additions_that_are_there_twice_are_not_used() {
    // The first places make a ring, the second ones a tree.
    let (a, in_a, b, c, top, areas) = (ROOT + 2, ROOT + 3, ROOT + 4, ROOT + 5, ROOT + 6, ROOT + 7);
    let twice = |first: u32, part: u32| {
        let extra = [mode(DIR), place(first), more(areas, part * 12, 12)].concat();
        record(0, 0, 0, b"c", &extra)
    };
    let ring = folders(&[
        vec![holder(ROOT + 1, BLOCK), dir("S", top, &[])],
        vec![dir("A", a, MOVED), dir("B", b, MOVED), dir("C", c, MOVED)],
        vec![dir("s", in_a, &[])],
        vec![twice(b, 0)],
        vec![twice(a, 1)],
        vec![],
        vec![twice(c, 2)],
    ]);
    let mut later = [place(b), place(c), place(a)].concat();
    later.resize(BLOCK, 0);
    assert_plain(
        "places",
        &[&ring[..ring.len() - 16 * BLOCK], &later, &[0; 15 * BLOCK]].concat(),
        9,
    );

    // A file by its flag and by the mode that is read later, but a folder by the first mode.
    let inner = folder(ROOT + 1, &[record(0, 0, 0, b"F", &mode(FILE))]);
    let hidden = record(
        ROOT + 1,
        BLOCK,
        0,
        b"X",
        &[mode(DIR), more(ROOT + 2, 0, 36)].concat(),
    );
    let mut later = mode(FILE);
    later.resize(BLOCK, 0);
    assert_plain(
        "modes",
        &image(&folder(ROOT, &[hidden]), &[inner, later].concat()),
        1,
    );

    let file = |extra: &[u8]| vec![record(0, 0, 0, b"A", &[&mode(FILE)[..], extra].concat())];
    assert_plain(
        "two modes",
        &image(&folder(ROOT, &file(&mode(FILE))), &[0; BLOCK]),
        1,
    );
}

/// libarchive has no use for `ER` and `PL`, wherever and however often they are. xorriso writes
/// two `ER` for the root folder if it stores access lists or attributes.
#[test]
fn additions_that_libarchive_ignores_can_be_there_twice() {
    let note = |name: &[u8]| {
        [
            &[
                b'E',
                b'R',
                8 + name.len() as u8,
                1,
                name.len() as u8,
                0,
                0,
                1,
            ][..],
            name,
        ]
        .concat()
    };
    let mut area = [note(b"RRIP_1991A"), note(b"AAIP_0200")].concat();
    let own = |len| {
        let extra = [&START[..], &mode(DIR), &more(ROOT + 1, 0, len)].concat();
        record(ROOT, BLOCK, 2, b"\0", &extra)
    };
    let name = "a long name ".repeat(10);
    let other = [&b"PL\x0c\x01"[..], &both(ROOT)].concat().repeat(2);
    let named = [
        &[b'N', b'M', 5 + name.len() as u8, 1, 0][..],
        name.as_bytes(),
    ]
    .concat();
    let link = [mode(LINK), other, named, b"SL\x09\x01\0\0\x02to".to_vec()].concat();
    let root = blocks(&[
        own(area.len()),
        record(ROOT, BLOCK, 2, b"\x01", &mode(DIR)),
        record(0, 0, 0, b"L", &link),
    ]);
    area.resize(BLOCK, 0);
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, &image(&root, &area));
    let listing = list_archive(&archive, None).unwrap();
    assert!(
        !listing.format_label.contains(LABEL),
        "{}",
        listing.format_label
    );
    let entry = &listing.entries[0];
    assert_eq!(
        (entry.path.as_str(), entry.link_target.as_deref()),
        (name.as_str(), Some("to"))
    );
}

/// A place or a moved folder that is told outside of the entry comes too late for libarchive.
#[test]
fn moved_folders_that_are_told_elsewhere_are_not_used() {
    let at = ROOT + 1;
    let build = |moved: &[u8], placed: &[u8], area: &[u8]| {
        let mut later = area.to_vec();
        later.resize(BLOCK, 0);
        let all = folders(&[
            vec![holder(at, BLOCK), dir("D", at + 1, &[])],
            vec![dir("M", at + 2, moved)],
            vec![record(0, 0, 0, b"P", &[&mode(DIR)[..], placed].concat())],
            vec![record(0, 0, 0, b"F", &mode(FILE))],
        ]);
        [&all[..all.len() - 16 * BLOCK], &later, &[0; 15 * BLOCK]].concat()
    };
    let area = at + 3;
    let names: Vec<_> = entries(&build(MOVED, &place(at + 2), &[]))
        .into_iter()
        .map(|e| e.path)
        .collect();
    assert_eq!(names, ["D", "D/M", "D/M/F"]);
    assert_plain(
        "place",
        &build(MOVED, &more(area, 0, 12), &place(at + 2)),
        5,
    );
    assert_plain("moved", &build(&more(area, 0, 4), &place(at + 2), MOVED), 5);
    assert_plain(
        "moved twice",
        &build(&MOVED.repeat(2), &place(at + 2), &[]),
        5,
    );
    assert_plain(
        "two places",
        &build(MOVED, &place(at + 2).repeat(2), &[]),
        5,
    );
}

/// What does not decide about the tree can be told elsewhere, as programs do for long names.
#[test]
fn a_mode_and_a_long_name_can_be_told_elsewhere() {
    let name = "a long name ".repeat(15);
    let first = [&b"NM\x64\x01\x01"[..], &name.as_bytes()[..95]].concat();
    let rest = [&b"NM\x5a\x01\x00"[..], &name.as_bytes()[95..]].concat();
    let area = [
        &rest[..],
        &mode(LINK),
        b"SL\x08\x01\x01\x01\x01t",
        b"SL\x08\x01\x00\x00\x01o",
    ]
    .concat();
    let entry = record(
        0,
        0,
        0,
        b"L",
        &[first, more(ROOT + 1, 0, area.len())].concat(),
    );
    let mut later = area;
    later.resize(BLOCK, 0);
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, &image(&folder(ROOT, &[entry]), &later));
    let listing = list_archive(&archive, None).unwrap();
    assert!(
        !listing.format_label.contains(LABEL),
        "{}",
        listing.format_label
    );
    let entry = &listing.entries[0];
    assert_eq!(
        (entry.path.as_str(), entry.link_target.as_deref()),
        (name.as_str(), Some("to"))
    );
}

/// libarchive knows the folder with the moved ones by its name, and refuses any other.
#[test]
fn moved_folders_in_a_folder_with_another_name_are_not_used() {
    let at = ROOT + 1;
    for (case, name) in [
        ("other", &b"NM\x0c\x01\0moved"[..]),
        ("none", &[]),
        ("later", &more(at + 3, 0, 13)),
    ] {
        let mut later = b"NM\x0d\x01\0rr_moved".to_vec();
        later.resize(BLOCK, 0);
        let all = folders(&[
            vec![
                record(at, BLOCK, 2, b"RR_MOVED", &[&mode(DIR)[..], name].concat()),
                dir("D", at + 1, &[]),
            ],
            vec![dir("M", at + 2, MOVED)],
            vec![placed("P", at + 2)],
            vec![],
        ]);
        assert_plain(
            case,
            &[&all[..all.len() - 16 * BLOCK], &later, &[0; 15 * BLOCK]].concat(),
            4,
        );
    }
    // A place in a moved folder itself: libarchive would show the other one at a wrong place.
    let all = folders(&[
        vec![holder(at, BLOCK), dir("D", at + 1, &[])],
        vec![dir("M", at + 2, MOVED), dir("N", at + 3, MOVED)],
        vec![placed("P", at + 2)],
        vec![placed("Q", at + 3)],
        vec![],
    ]);
    assert_plain("in a moved folder", &all, 6);
}

/// libarchive needs most of the time for a listing, after the check of the image.
#[test]
fn a_listing_stops_between_two_entries() {
    let files: Vec<_> = (0..60_000)
        .map(|i| record(0, 0, 0, format!("{i:05}").as_bytes(), &[]))
        .collect();
    let own = [
        record(ROOT, 0, 2, b"\0", &[]),
        record(ROOT, 0, 2, b"\x01", &[]),
    ];
    let mut root = blocks(&[&own[..], &files].concat());
    let len = both(root.len() as u32);
    root[10..18].copy_from_slice(&len);
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, &image(&root, &[]));
    // Without a look at the cancel, it would go on to the end, each time. On a busy computer, one try
    // can take long for other reasons.
    let mut times = Vec::new();
    for _ in 0..5 {
        let start = Instant::now();
        assert_eq!(list_archive(&archive, None).unwrap().entries.len(), 60_000);
        let whole = start.elapsed();

        let cancel = CancelToken::new();
        let (stop, path) = (cancel.clone(), archive.clone());
        let start = Instant::now();
        let listing = std::thread::spawn(move || {
            rustyrar_core::list_archive_cancellable(&path, None, Default::default(), &stop)
        });
        std::thread::sleep(whole / 4);
        cancel.cancel();
        let result = listing.join().unwrap();
        times.push((start.elapsed(), whole));
        if matches!(result, Err(RustyRarError::Cancelled)) && start.elapsed() < whole * 7 / 10 {
            return;
        }
    }
    panic!("a cancelled listing against a whole one: {times:?}");
}

/// Simple random numbers, always the same ones.
struct Random(u64);

impl Random {
    fn below(&mut self, end: u32) -> u32 {
        self.0 = self
            .0
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1_442_695_040_888_963_407);
        ((self.0 >> 33) % u64::from(end)) as u32
    }

    fn pick<T: Clone>(&mut self, from: &[T]) -> T {
        from[self.below(from.len() as u32) as usize].clone()
    }

    /// Whether something with this chance, of 1000, happens.
    fn chance(&mut self, of_1000: u32) -> bool {
        self.below(1000) < of_1000
    }
}

const FOLDERS: u32 = 8;
const AREAS: u32 = 8;

/// An image with all kinds of entries and additions, of which `odd` in 1000 are unusual.
fn random_image(random: &mut Random, odd: u32) -> Vec<u8> {
    let first_area = ROOT + FOLDERS;
    let mut next_area = 0;
    let mut place = |random: &mut Random| {
        if random.chance(odd) {
            let start = random.pick(&[0, 9, 28, 56, 2020, 2040, 5000]);
            let len = random.pick(&[0, 9, 28, 64, 256, BLOCK]);
            return more(ROOT + random.below(FOLDERS + AREAS + 2), start, len);
        }
        // Each has its own part.
        next_area += 1;
        let at = next_area % (AREAS * 8);
        more(first_area + at / 8, at % 8 * 256, 256)
    };
    let mut additions = |random: &mut Random, is_dir: bool| {
        let is_dir = is_dir != random.chance(odd);
        let mut all = mode(if is_dir {
            DIR
        } else {
            random.pick(&[FILE, LINK])
        });
        for _ in 0..random.below(3) {
            all.extend(match random.below(4) {
                0 => b"SL\x09\x01\0\0\x02to".to_vec(),
                1 => b"TF\x05\x01\0".to_vec(),
                _ => format!("NM\x09\x01\0{:04}", random.below(10_000)).into_bytes(),
            });
        }
        if random.chance(odd) {
            let number = both(ROOT + random.below(FOLDERS));
            all.extend(match random.below(9) {
                0 => b"ST\x04\x01".to_vec(),
                1 => START.to_vec(),
                2 => [&b"CL\x0c\x01"[..], &number].concat(),
                3 => b"RE\x04\x01".to_vec(),
                4 => [&b"PL\x0c\x01"[..], &number].concat(),
                5 => b"NM\x05\x01\x02".to_vec(),
                6 => b"\0\0".to_vec(),
                7 => b"NM\xf0\x01\0a".to_vec(),
                _ => mode(random.pick(&[DIR, FILE, LINK, 0])),
            });
        }
        if random.chance(200) {
            all.extend(place(random));
        }
        all
    };
    let mut parts = Vec::new();
    let mut next_folder = 1;
    for i in 0..FOLDERS {
        // Otherwise nothing would lead to it.
        next_folder = next_folder.max(i + 1);
        let mut entries = Vec::new();
        for j in 0..random.below(12) {
            if random.chance(odd / 30) {
                entries.push(short_record());
            }
            let is_shared = random.chance(odd / 2);
            let leads_on = is_shared || next_folder < FOLDERS && random.chance(300);
            let to = match leads_on {
                true if is_shared => ROOT + random.below(FOLDERS),
                true => {
                    next_folder += 1;
                    ROOT + next_folder - 1
                }
                false => ROOT - 1,
            };
            let flags = match random.chance(odd / 4) {
                true => random.pick(&[0, 0, 2, 2, 2, 0x80, 0x82]),
                false => u8::from(leads_on) * 2,
            };
            let size = if leads_on {
                BLOCK * (1 + usize::from(random.chance(odd)))
            } else {
                0
            };
            let name = match random.chance(odd) {
                true => random
                    .pick(&[&b"\0"[..], b"\x01", b"RR_MOVED", b"\0A\0B", b"x;1"])
                    .to_vec(),
                false => format!("N{j}").into_bytes(),
            };
            let mut entry = record(to, size, flags, &name, &additions(random, leads_on));
            if random.chance(odd / 30) {
                entry[0] = entry[0].wrapping_add(random.pick(&[1, 2, 250, 255]));
            }
            if random.chance(odd / 30) {
                entry[32] = random.pick(&[0, 1, 5, 200]);
            }
            entries.push(entry);
        }
        let mut data = folder(ROOT + i, &entries);
        if i == 0 && random.chance(odd / 2) {
            // Without the start.
            data[34] = b'X';
        }
        if i == 0 && random.chance(300) {
            // Without its mode, so that libarchive prefers the second volume.
            data[41..43].copy_from_slice(b"ER");
        }
        data.resize(BLOCK, 0);
        parts.push(data);
    }
    for i in 0..AREAS {
        let mut block = Vec::new();
        for j in 0..8 {
            let mut area = format!("NM\x09\x01\0{i}{j:03}").into_bytes();
            if random.chance(odd) {
                area.extend(more(
                    first_area + random.below(AREAS),
                    random.below(8) * 256,
                    256,
                ));
            }
            if random.chance(odd) {
                area.extend(random.pick(&[
                    &b"ST\x04\x01"[..],
                    &START,
                    &mode(DIR),
                    &mode(FILE),
                    b"??",
                ]));
            }
            area.resize(256, 0);
            assert_eq!(block.len(), j * 256, "{i}");
            block.extend(area);
        }
        parts.push(block);
    }
    let mut data = image(&parts[0], &parts[1..].concat());
    if random.chance(300) {
        let end = data[17 * BLOCK..18 * BLOCK].to_vec();
        let mut volume = data[16 * BLOCK..17 * BLOCK].to_vec();
        volume[0] = 2;
        volume[88..91].copy_from_slice(b"%/E");
        volume[158..166].copy_from_slice(&both(ROOT + random.below(3)));
        data[17 * BLOCK..18 * BLOCK].copy_from_slice(&volume);
        data[18 * BLOCK..19 * BLOCK].copy_from_slice(&end);
    }
    data
}

/// libarchive never finds more than the check before it, and never takes long. `ISO_ROUNDS` sets
/// another number of images.
#[test]
fn libarchive_reads_random_images_like_the_check() {
    let rounds = std::env::var("ISO_ROUNDS").map_or(1000, |rounds| rounds.parse().unwrap());
    let work = move || {
        let tmp = TempDir::new().unwrap();
        // With Rock Ridge, without it, refused by the check, and by libarchive.
        let mut counts = [0; 4];
        for round in 0..rounds {
            let mut random = Random(round);
            let odd = random.pick(&[0, 2, 10, 50, 300]);
            let archive = write(&tmp, &random_image(&mut random, odd));
            let start = Instant::now();
            let result = list_archive(&archive, None);
            assert!(
                start.elapsed() < Duration::from_secs(2),
                "round {round} takes too long"
            );
            let kind = match result {
                Ok(listing) => usize::from(listing.format_label.contains(LABEL)),
                Err(error) => {
                    let error = error.to_string();
                    assert!(!error.contains("more than one meaning"), "round {round}");
                    2 + usize::from(
                        !["repeats", "wrong length", "several parts"]
                            .iter()
                            .any(|text| error.contains(text)),
                    )
                }
            };
            counts[kind] += 1;
        }
        counts
    };
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || sender.send(work()));
    let counts = receiver
        .recv_timeout(Duration::from_secs(120))
        .expect("one round does not end");
    println!("{counts:?}");
    assert!(
        counts.iter().all(|count| *count > rounds / 50),
        "{counts:?}"
    );
}

/// Moved folders with places anywhere: in other folders, in each other, in themselves, twice or not
/// at all. Each has a folder `s` in it. Additions are there twice, or in a block before or after the
/// folders, and the entries are in any order. Whatever the check says, libarchive never takes long
/// and never finds more than the check. `ISO_ROUNDS` sets another number of images.
#[test]
fn libarchive_puts_random_moved_folders_back_quickly() {
    let rounds = std::env::var("ISO_ROUNDS").map_or(1000, |rounds| rounds.parse().unwrap());
    let work = move || {
        let tmp = TempDir::new().unwrap();
        // With Rock Ridge, without it, and refused by libarchive.
        let mut counts = [0; 3];
        for round in 0..rounds {
            let mut random = Random(round ^ 0x5eed);
            let moved = 1 + random.below(7);
            // The root folder, the holder, two plain folders, a block for additions, two folders for
            // each moved one, and two more blocks for additions.
            let block = |index: u32| ROOT + index;
            let (plain, early, first) = ([2, 3], 4, 5);
            let late = first + 2 * moved;
            let count = late + 2;
            let odd = random.pick(&[0, 0, 60, 300]);
            let mut areas: Vec<Vec<u8>> = vec![Vec::new(); count as usize];
            // Put additions into a block, and return what leads there.
            let mut elsewhere = |random: &mut Random, additions: &[u8]| {
                let at = random.pick(&[early, late, late, late + 1]) as usize;
                let start = areas[at].len();
                if start + additions.len() > BLOCK {
                    return additions.to_vec();
                }
                areas[at].extend(additions);
                more(block(at as u32), start as u32, additions.len())
            };
            // What an entry gets: now and then twice, or elsewhere. The second of two is `other`.
            let mut told = |random: &mut Random, parts: &[(Vec<u8>, Vec<u8>)]| {
                let mut all = Vec::new();
                let mut later = Vec::new();
                for (part, other) in parts {
                    match random.below(1000) {
                        chance if chance < odd / 3 => all.extend([&part[..], other].concat()),
                        chance if chance < odd => later.extend(part),
                        // The one in the entry is what libarchive uses first.
                        chance if chance < odd + odd / 4 => {
                            all.extend(part);
                            later.extend(other);
                        }
                        chance if chance < odd + odd => {
                            all.extend(other);
                            later.extend(part);
                        }
                        _ => all.extend(part),
                    }
                }
                if !later.is_empty() {
                    all.extend(elsewhere(random, &later));
                }
                all
            };
            let mut all = vec![Vec::new(); count as usize];
            let name = match random.chance(odd / 3) {
                true => random
                    .pick(&[&b""[..], b"NM\x0c\x01\0moved", b"NM\x0e\x01\0.rr_moved"])
                    .to_vec(),
                false => b"NM\x0d\x01\0rr_moved".to_vec(),
            };
            let extra = told(
                &mut random,
                &[(mode(DIR), mode(FILE)), (name.clone(), name)],
            );
            all[0] = vec![
                record(block(1), BLOCK, 2, b"RR_MOVED", &extra),
                dir("D", block(2), &[]),
            ];
            all[2] = vec![dir("E", block(3), &[])];
            for i in 0..moved {
                let own = first + 2 * i;
                let extra = told(
                    &mut random,
                    &[(mode(DIR), mode(DIR)), (MOVED.to_vec(), MOVED.to_vec())],
                );
                all[1].push(record(
                    block(own),
                    BLOCK,
                    2,
                    format!("M{i}").as_bytes(),
                    &extra,
                ));
                all[own as usize].push(dir("s", block(own + 1), &[]));
                // Where it belongs: mostly in a plain folder or in a moved one before it.
                for _ in 0..random.pick(&[1, 1, 1, 1, 1, 1, 0, 2]) {
                    let inside = match random.chance(odd) {
                        true => {
                            let other = first + random.below(2 * moved);
                            random.pick(&[0, 1, 2, 3, other])
                        }
                        false if random.chance(600) => first + 1 + 2 * random.below(moved),
                        false => random.pick(&plain),
                    };
                    let target = if random.chance(odd / 4) {
                        first + random.below(2 * moved)
                    } else {
                        own
                    };
                    let name = format!("P{}", all[inside as usize].len());
                    let kind = random.pick(&[DIR, DIR, FILE]);
                    let other = place(block(first + 2 * random.below(moved)));
                    let parts = [(mode(kind), mode(FILE)), (place(block(target)), other)];
                    let extra = told(&mut random, &parts);
                    let entry = record(0, 0, 0, name.as_bytes(), &extra);
                    // Before or after the other entries.
                    let at = random.below(all[inside as usize].len() as u32 + 1) as usize;
                    all[inside as usize].insert(at, entry);
                }
            }
            let parts: Vec<Vec<u8>> = (0..count)
                .map(|index| match [early, late, late + 1].contains(&index) {
                    true => {
                        let mut area = areas[index as usize].clone();
                        area.resize(BLOCK, 0);
                        area
                    }
                    false => {
                        let data = folder(block(index), &all[index as usize]);
                        assert_eq!(data.len(), BLOCK, "round {round}");
                        data
                    }
                })
                .collect();
            let archive = write(&tmp, &image(&parts[0], &parts[1..].concat()));
            let start = Instant::now();
            let result = list_archive(&archive, None);
            assert!(
                start.elapsed() < Duration::from_secs(2),
                "round {round} takes too long"
            );
            let kind = match result {
                Ok(listing) => usize::from(listing.format_label.contains(LABEL)),
                Err(error) => {
                    assert!(
                        matches!(error, RustyRarError::Damaged(_)),
                        "round {round}: {error:?}"
                    );
                    assert!(
                        !error.to_string().contains("more than one meaning"),
                        "round {round}"
                    );
                    2
                }
            };
            counts[kind] += 1;
        }
        counts
    };
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || sender.send(work()));
    let counts = receiver
        .recv_timeout(Duration::from_secs(120))
        .expect("one round does not end");
    println!("{counts:?}");
    assert!(
        counts[..2].iter().all(|count| *count > rounds / 50),
        "{counts:?}"
    );
}

/// Images of common programs, with long names, many links and deep folders.
#[test]
fn ordinary_iso_files_are_not_refused() {
    let tmp = TempDir::new().unwrap();
    let src = tmp.path().join("src");
    let mut deep = src.clone();
    for i in 0..12 {
        deep.push(format!("folder {i}"));
    }
    fs::create_dir_all(&deep).unwrap();
    fs::write(deep.join("file"), b"deep").unwrap();
    let many = src.join("many");
    fs::create_dir(&many).unwrap();
    let long = "a long name ".repeat(15);
    for i in 0..1500 {
        fs::write(many.join(format!("{i} {long}")), i.to_string()).unwrap();
        symlink(
            format!("{long}/{long}/{i}"),
            many.join(format!("link {i} {long}")),
        )
        .unwrap();
    }
    let archive = tmp.path().join("t.iso");
    for options in [
        &[
            "/usr/bin/hdiutil",
            "makehybrid",
            "-quiet",
            "-iso",
            "-joliet",
            "-o",
        ][..],
        &["/usr/bin/hdiutil", "makehybrid", "-quiet", "-iso", "-o"],
        &[
            "/usr/bin/hdiutil",
            "makehybrid",
            "-quiet",
            "-iso",
            "-joliet",
            "-udf",
            "-hfs",
            "-o",
        ],
        &["/usr/bin/tar", "--format", "iso9660", "-cf"],
    ] {
        let is_tar = options[0].ends_with("tar");
        let mut command = Command::new(options[0]);
        command.args(&options[1..]).arg(&archive);
        if is_tar {
            command.arg("-C").arg(&src).arg(".");
        } else {
            command.arg(&src);
        }
        let output = command.output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let listing = list_archive(&archive, None).unwrap_or_else(|e| panic!("{options:?}: {e}"));
        assert!(!listing.format_label.contains(LABEL), "{options:?}");
        let entries = listing.entries;
        let links = entries
            .iter()
            .filter(|e| e.link_kind == Some(LinkKind::Symbolic));
        assert_eq!(
            (entries.len(), links.count()),
            (12 + 1 + 1 + 3000, 1500),
            "{options:?}"
        );
        // Without `-joliet`, `hdiutil` writes no long names.
        let has_names = is_tar || options.contains(&"-joliet");
        let is_long =
            |e: &ArchiveEntry| e.path.starts_with("folder 0/") || e.path.contains(" a long name");
        assert_eq!(
            entries.iter().filter(|e| is_long(e)).count() > 3000,
            has_names,
            "{options:?}"
        );
        if is_tar {
            // `tar` has moved the deepest folders, and marked where they belong.
            let deep = (0..12).map(|i| format!("folder {i}/")).collect::<String>() + "file";
            assert!(entries.iter().any(|e| e.path == deep), "{options:?}");
            let target = format!("{long}/{long}/7");
            assert!(
                entries
                    .iter()
                    .any(|e| e.link_target.as_ref() == Some(&target))
            );
        }
        test(&archive).unwrap();
        fs::remove_file(&archive).unwrap();
    }
}
