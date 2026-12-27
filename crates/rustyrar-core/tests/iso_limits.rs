//! ISO files that are small, but whose lists of files point to the same data again and again.
//! libarchive would read it each time, in one call that cannot be cancelled.
#![cfg(target_os = "macos")]

use rustyrar_core::{
    ArchiveEntry, CancelToken, ExtractOptions, ExtractTarget, LinkKind, ProgressTracker,
    RustyRarError, TestSummary, extract_archive_with, list_archive, preview_entry, test_archive,
};
use std::fs;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc;
use std::time::Duration;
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
    let mut record = [&[0, 0][..], &both(block), &both(size as u32), &[126, 1, 1, 0, 0, 0, 0]].concat();
    record.extend([&[flags, 0, 0][..], &both_short(1), &[name.len() as u8], name].concat());
    record.resize(record.len().next_multiple_of(2), 0);
    record.extend(extra);
    record.resize(record.len().next_multiple_of(2), 0);
    record[0] = u8::try_from(record.len()).unwrap();
    record
}

/// Rock Ridge: what kind of file it is.
fn mode(mode: u32) -> Vec<u8> {
    [&b"PX\x24\x01"[..], &both(mode), &both(1), &both(0), &both(0)].concat()
}

/// Rock Ridge: more is at another place.
fn more(block: u32, start: u32, len: usize) -> Vec<u8> {
    [&b"CE\x1c\x01"[..], &both(block), &both(start), &both(len as u32)].concat()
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
    let mut volume = [&b"\x01CD001\x01\0"[..], &[b' '; 64], &[0; 8], &both(count), &[0; 32]].concat();
    volume.extend([both_short(1), both_short(1), both_short(BLOCK as u16), both(10)].concat());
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

/// Do something that could take forever.
fn soon<T: Send + 'static>(what: &str, work: impl FnOnce() -> T + Send + 'static) -> T {
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || sender.send(work()));
    receiver.recv_timeout(Duration::from_secs(5)).unwrap_or_else(|_| panic!("{what} takes too long"))
}

fn write(tmp: &TempDir, data: &[u8]) -> PathBuf {
    let path = tmp.path().join("t.iso");
    fs::write(&path, data).unwrap();
    path
}

fn test(archive: &Path) -> Result<TestSummary, RustyRarError> {
    test_archive(archive, None, &ProgressTracker::noop("test"), &CancelToken::new())
}

fn extract(archive: &Path, dest: &Path) -> Result<(), RustyRarError> {
    let options = ExtractOptions {
        archive_path: archive.to_owned(),
        target: ExtractTarget::Custom(dest.to_owned()),
        password: None,
        selected_entries: Vec::new(),
        overwrite: true,
    };
    let tracker = ProgressTracker::noop("extract");
    extract_archive_with(&options, 0, &tracker, &CancelToken::new(), None).map(|_| ())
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
        ("preview", |archive, _| preview_entry(archive, "missing", None).err()),
    ];
    for (name, work) in works {
        let (archive, dest) = (archive.clone(), dest.clone());
        let error = soon(&format!("{case}: {name}"), move || work(&archive, &dest));
        let error = error.unwrap_or_else(|| panic!("{case}: {name} works"));
        let is_expected =
            matches!(error, RustyRarError::Damaged(_) | RustyRarError::UnsupportedFormat(_));
        assert!(is_expected && error.to_string().contains(text), "{case}: {name}: {error:?}");
    }
    assert!(!dest.exists(), "{case}");
}

fn entries(data: &[u8]) -> Vec<ArchiveEntry> {
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    soon("list", move || list_archive(&archive, None)).unwrap().entries
}

const REPEATS: &str = "repeats itself";

#[test]
fn an_iso_whose_entries_share_a_long_chain_is_refused() {
    let short = b"SL\x0f\x01\0\0\x08xxxxxxxx";
    // The text of all links together would take 600 MB.
    let long = [&b"SL\xfa\x01\x01\x01\xf3"[..], &[b'x'; 243]].concat();
    for (case, text) in [("time", &short[..]), ("memory", &long)] {
        let links = |chain_at| {
            let entry = |i: u32| {
                let extra = [mode(LINK), more(chain_at, 0, BLOCK)].concat();
                record(0, 0, 0, format!("F{i:06}").as_bytes(), &extra)
            };
            folder(ROOT, &(0..1000).map(entry).collect::<Vec<_>>())
        };
        let chain_at = ROOT + (links(0).len() / BLOCK) as u32;
        let data = image(&links(chain_at), &chain(chain_at, 300, text));
        assert_refused(case, &data, REPEATS);
    }
}

#[test]
fn an_iso_whose_chain_does_not_end_is_refused() {
    let at = ROOT + 1;
    let to_itself = folder(ROOT, &[record(0, 0, 0, b"L", &[mode(LINK), more(at, 0, 28)].concat())]);
    let mut block = more(at, 0, 28);
    block.resize(BLOCK, 0);
    assert_refused("itself", &image(&to_itself, &block), REPEATS);

    // Two ways in each block make 2 ^ 40 in all.
    let root = folder(ROOT, &[record(0, 0, 0, b"L", &[mode(LINK), more(at, 0, 56)].concat())]);
    let mut two = Vec::new();
    for i in 0..40 {
        two.extend(more(at + i + 1, 0, 56).repeat(2));
        two.resize((i as usize + 1) * BLOCK, 0);
    }
    two.extend(mode(LINK));
    two.resize(41 * BLOCK, 0);
    assert_refused("two ways", &image(&root, &two), "damaged");
}

#[test]
fn an_iso_whose_folders_share_their_data_is_refused() {
    // The data of the file is before the folders, so libarchive goes back between them.
    let mut kids = vec![record(ROOT - 1, 4, 0, b"A", &mode(FILE))];
    kids.extend((0..5000).map(|i| record(0, 0, 0, format!("{i:06}").as_bytes(), &mode(FILE))));
    // With the second flag, whether it is a folder is only known from Rock Ridge.
    for flags in [2, 0] {
        let root = |at| {
            let len = folder(at, &kids).len();
            let entry = |i: u32| record(at, len, flags, format!("D{i:05}").as_bytes(), &mode(DIR));
            folder(ROOT, &(0..60).map(entry).collect::<Vec<_>>())
        };
        let at = ROOT + (root(0).len() / BLOCK) as u32;
        assert_refused("folders", &image(&root(at), &folder(at, &kids)), REPEATS);
    }
}

#[test]
fn an_iso_with_a_very_long_name_for_many_files_is_refused() {
    let text = [&b"NM\xfa\x01\x01"[..], &[b'n'; 245]].concat();
    // A folder whose name has 500,000 characters, and one with 59,000 and enough files.
    for (blocks, files, refusal) in [(256, 300, "more than 64 KB"), (30, 2300, "128 MB of names")] {
        let names = chain(ROOT + 1, blocks, &text);
        let at = ROOT + 1 + blocks;
        let kids: Vec<_> =
            (0..files).map(|i| record(0, 0, 0, format!("{i:06}").as_bytes(), &mode(FILE))).collect();
        let kids = folder(at, &kids);
        let extra = [mode(DIR), more(ROOT + 1, 0, BLOCK)].concat();
        let root = folder(ROOT, &[record(at, kids.len(), 2, b"D", &extra)]);
        assert_refused("names", &image(&root, &[names, kids].concat()), refusal);
    }
}

/// A shared chain is no problem as long as it is not used too often.
#[test]
fn an_iso_can_share_a_little() {
    let text = b"SL\x09\x01\0\0\x02to";
    let entry = |i: u32| {
        let extra = [mode(LINK), more(ROOT + 2, 0, text.len())].concat();
        record(0, 0, 0, format!("F{i:02}").as_bytes(), &extra)
    };
    let root = folder(ROOT, &(0..20).map(entry).collect::<Vec<_>>());
    assert_eq!(root.len(), 2 * BLOCK);
    let mut block = text.to_vec();
    block.resize(BLOCK, 0);
    let entries = entries(&image(&root, &block));
    let links = entries.iter().filter(|entry| entry.link_target.as_deref() == Some("to")).count();
    assert_eq!((entries.len(), links), (20, 20));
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
        symlink(format!("{long}/{long}/{i}"), many.join(format!("link {i} {long}"))).unwrap();
    }
    let archive = tmp.path().join("t.iso");
    for options in [
        &["/usr/bin/hdiutil", "makehybrid", "-quiet", "-iso", "-joliet", "-o"][..],
        &["/usr/bin/hdiutil", "makehybrid", "-quiet", "-iso", "-o"],
        &["/usr/bin/hdiutil", "makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-hfs", "-o"],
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
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        let entries = list_archive(&archive, None).unwrap_or_else(|e| panic!("{options:?}: {e}")).entries;
        let links = entries.iter().filter(|e| e.link_kind == Some(LinkKind::Symbolic));
        assert_eq!((entries.len(), links.count()), (12 + 1 + 1 + 3000, 1500), "{options:?}");
        if is_tar {
            let target = format!("{long}/{long}/7");
            assert!(entries.iter().any(|e| e.link_target.as_ref() == Some(&target)));
        }
        test(&archive).unwrap();
        fs::remove_file(&archive).unwrap();
    }
}
