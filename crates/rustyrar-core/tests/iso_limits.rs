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
const LABEL: &str = "without its Rock Ridge part";

/// Everything works with this image, but only with the plain names, and it says so.
fn assert_plain(case: &str, data: &[u8], count: usize) {
    let tmp = TempDir::new().unwrap();
    let archive = write(&tmp, data);
    let path = archive.clone();
    let listing = soon(&format!("{case}: list"), move || list_archive(&path, None)).unwrap();
    assert!(listing.format_label.contains(LABEL), "{case}: {}", listing.format_label);
    assert_eq!(listing.entries.len(), count, "{case}");
    assert!(listing.entries.iter().all(|entry| entry.link_kind != Some(LinkKind::Symbolic)), "{case}");
    let path = archive.clone();
    soon(&format!("{case}: test"), move || test(&path)).unwrap();
    let dest = tmp.path().join("dest");
    soon(&format!("{case}: extract"), move || extract(&archive, &dest)).unwrap();
}

/// A record that libarchive steps over by its length, although it is too short.
fn short_record() -> Vec<u8> {
    let mut record = vec![0; 34];
    (record[0], record[32], record[33]) = (33, 1, 1);
    record
}

/// A link whose additions go on at `block`.
fn link(name: &str, block: u32, len: usize) -> Vec<u8> {
    record(0, 0, 0, name.as_bytes(), &[mode(LINK), more(block, 0, len)].concat())
}

#[test]
fn entries_that_share_a_long_chain_lose_their_additions() {
    let short = b"SL\x0f\x01\0\0\x08xxxxxxxx";
    // The text of all links together would take 600 MB.
    let long = [&b"SL\xfa\x01\x01\x01\xf3"[..], &[b'x'; 243]].concat();
    for (case, text) in [("time", &short[..]), ("memory", &long)] {
        let links = |chain_at| {
            let links: Vec<_> = (0..1000).map(|i| link(&format!("F{i:06}"), chain_at, BLOCK)).collect();
            folder(ROOT, &links)
        };
        let chain_at = ROOT + (links(0).len() / BLOCK) as u32;
        assert_plain(case, &image(&links(chain_at), &chain(chain_at, 300, text)), 1000);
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
            folder(ROOT, &[first, &(0..60).map(entry).collect::<Vec<_>>()].concat())
        };
        let at = ROOT + (root(0).len() / BLOCK) as u32;
        image(&root(at), &folder(at, &kids))
    };
    // After the end of the additions, libarchive would ignore those of all other entries.
    let end = record(0, 0, 0, b"0", &[&mode(FILE)[..], b"ST\x04\x01"].concat());
    assert_refused("both", &build(2, DIR, &[]), REPEATS);
    assert_refused("only the flag", &build(2, FILE, &[]), REPEATS);
    assert_refused("the flag, after an end", &build(2, FILE, std::slice::from_ref(&end)), REPEATS);
    // These are files then.
    assert_plain("only the mode", &build(0, DIR, &[]), 60);
    assert_plain("only the mode, after an end", &build(0, DIR, &[end]), 61);
}

/// The other volume has names in UTF-16, and only its root folder has the start of Rock Ridge.
#[test]
fn additions_that_start_in_the_second_volume_are_not_used() {
    let at = ROOT + 1;
    let main = blocks(&[record(ROOT, BLOCK, 2, b"\0", &[]), record(ROOT, BLOCK, 2, b"\x01", &[])]);
    let build = |flags, kind, extra: Vec<u8>, kids: &[u8]| {
        let own = [
            record(at, BLOCK, 2, b"\0", &[&START[..], &mode(DIR)].concat()),
            record(at, BLOCK, 2, b"\x01", &mode(DIR)),
        ];
        let extra = [mode(kind), extra].concat();
        let entries = (0..15u8).map(|i| record(at + 1, kids.len(), flags, &[0, b'A' + i], &extra));
        let second = blocks(&own.into_iter().chain(entries).collect::<Vec<_>>());
        let mut image = image(&main, &[&second, kids].concat());
        // The end of the list of volumes moves by one block, to where the first path table was.
        let end = image[17 * BLOCK..18 * BLOCK].to_vec();
        let mut volume = image[16 * BLOCK..17 * BLOCK].to_vec();
        volume[0] = 2;
        volume[88..91].copy_from_slice(b"%/E");
        volume[158..166].copy_from_slice(&both(at));
        image[17 * BLOCK..18 * BLOCK].copy_from_slice(&volume);
        image[18 * BLOCK..19 * BLOCK].copy_from_slice(&end);
        image
    };
    let kids = blocks(&(0..40_000).map(|i| record(0, 0, 0, &u32::to_be_bytes(i), &[])).collect::<Vec<_>>());
    assert_refused("folders", &build(2, FILE, Vec::new(), &kids[..400 * BLOCK]), REPEATS);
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
        ("overlap", [with_mode(&more(at, 0, 28)), vec![record(0, 0, 0, b"B", &more(at, 9, 9))]].concat()),
    ] {
        let count = entries.len();
        let block = b"NM\x09\x01\0long".repeat(BLOCK / 9 + 1);
        assert_plain(case, &image(&folder(ROOT, &entries), &block[..BLOCK]), count);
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
        let kids: Vec<_> =
            (0..files).map(|i| record(0, 0, 0, format!("{i:06}").as_bytes(), &mode(FILE))).collect();
        let kids = folder(at, &kids);
        let extra = [mode(DIR), more(ROOT + 1, 0, BLOCK)].concat();
        let root = folder(ROOT, &[record(at, kids.len(), 2, b"D", &extra)]);
        assert_refused("names", &image(&root, &[names, kids].concat()), refusal);
    }
}

/// Simple random numbers, always the same ones.
struct Random(u64);

impl Random {
    fn below(&mut self, end: u32) -> u32 {
        self.0 = self.0.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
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
        let mut all = mode(if is_dir { DIR } else { random.pick(&[FILE, LINK]) });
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
            let size = if leads_on { BLOCK * (1 + usize::from(random.chance(odd))) } else { 0 };
            let name = match random.chance(odd) {
                true => random.pick(&[&b"\0"[..], b"\x01", b"RR_MOVED", b"\0A\0B", b"x;1"]).to_vec(),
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
                area.extend(more(first_area + random.below(AREAS), random.below(8) * 256, 256));
            }
            if random.chance(odd) {
                area.extend(random.pick(&[&b"ST\x04\x01"[..], &START, &mode(DIR), &mode(FILE), b"??"]));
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
            assert!(start.elapsed() < Duration::from_secs(2), "round {round} takes too long");
            let kind = match result {
                Ok(listing) => usize::from(listing.format_label.contains(LABEL)),
                Err(error) => {
                    let error = error.to_string();
                    assert!(!error.contains("more than one meaning"), "round {round}");
                    2 + usize::from(!["repeats", "wrong length", "several parts"].iter().any(|text| error.contains(text)))
                }
            };
            counts[kind] += 1;
        }
        counts
    };
    let (sender, receiver) = mpsc::channel();
    std::thread::spawn(move || sender.send(work()));
    let counts = receiver.recv_timeout(Duration::from_secs(120)).expect("one round does not end");
    println!("{counts:?}");
    assert!(counts.iter().all(|count| *count > rounds / 50), "{counts:?}");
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
        let listing = list_archive(&archive, None).unwrap_or_else(|e| panic!("{options:?}: {e}"));
        assert!(!listing.format_label.contains(LABEL), "{options:?}");
        let entries = listing.entries;
        let links = entries.iter().filter(|e| e.link_kind == Some(LinkKind::Symbolic));
        assert_eq!((entries.len(), links.count()), (12 + 1 + 1 + 3000, 1500), "{options:?}");
        // Without `-joliet`, `hdiutil` writes no long names.
        let has_names = is_tar || options.contains(&"-joliet");
        let is_long = |e: &ArchiveEntry| e.path.starts_with("folder 0/") || e.path.contains(" a long name");
        assert_eq!(entries.iter().filter(|e| is_long(e)).count() > 3000, has_names, "{options:?}");
        if is_tar {
            let target = format!("{long}/{long}/7");
            assert!(entries.iter().any(|e| e.link_target.as_ref() == Some(&target)));
        }
        test(&archive).unwrap();
        fs::remove_file(&archive).unwrap();
    }
}
