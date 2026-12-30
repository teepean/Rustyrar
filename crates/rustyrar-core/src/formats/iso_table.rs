//! Goes through the folders of an ISO before libarchive does, which reads and keeps the same data as
//! often as something points to it, within one call that cannot be cancelled. So an image of 80 KB
//! could take forever, or all memory.
//!
//! That only helps if both read the same. For the plain format this is simple, and whatever is wrong
//! there is refused. The additions of Rock Ridge (long names, links, moved folders) have many rules,
//! and libarchive changes its mind about them on the way. So it may use them only if all of them have
//! the simple form that common programs write. Otherwise it is told to ignore them.
//!
//! Moved folders are the part where libarchive does more than read: it puts each one where it belongs,
//! and goes through the folders above it again and again. So this module puts them there first, and
//! libarchive gets them only if that gives a tree, and one that is not too much work for it.

use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::File;
use std::io::{BufReader, Read, Seek};

use crate::RustyRarError;
use crate::formats::libarchive_fmt::{MAX_HEADER_BYTES, MAX_ISO_ENTRIES};
use crate::progress::CancelToken;

/// The volume descriptors start at this sector, and each has one.
const FIRST_SECTOR: u64 = 16;
const SECTOR: usize = 2048;
/// How many bytes of folders may be used again. Common programs never do that.
const MAX_REPEATED: u64 = 8 << 20;
/// Common are one or two, and a third with the same root folder as the first.
const MAX_ROOTS: usize = 8;
/// libarchive goes through all folders above an entry, for each entry. The format itself allows 8
/// levels, and macOS about 500. With Rock Ridge, this is where an entry is after the moved folders
/// are back in their places.
const MAX_DEPTH: usize = 400;
/// Moved folders and the places where they belong. libarchive compares each with each, between two
/// entries: 0.5 s for all of them.
const MAX_MOVED: usize = 20_000;
/// How many steps libarchive may take through the folders above folders, and above other entries:
/// see `Steps`. A step of the first kind takes 1 ns if the folders are close to each other in
/// memory, and 64 ns and more if they are not. Images of about 120 MB just below these limits took
/// up to 7.6 s to list and 13.5 s to test, with a cancel seen within 0.7 s; the number of folders
/// that are read adds to that, whatever the steps are. Ordinary images are far below: a million
/// folders that are 20 levels deep count 40 million of the first kind.
const MAX_STEPS: Steps = Steps {
    folders: FOLDER_STEPS,
    others: OTHER_STEPS,
};
const FOLDER_STEPS: u64 = 48_000_000;
const OTHER_STEPS: u64 = 96_000_000;
/// The folder that holds the moved ones is in the root folder, and they are in it.
const MOVED_DEPTH: usize = 2;

const IS_DIR: u8 = 2;
const HAS_MORE_PARTS: u8 = 0x80;
/// The first addition of the root folder. It ends with how many other bytes come before the
/// additions of each entry.
const START: &[u8] = b"SP\x07\x01\xbe\xef";

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(crate) enum RockRidge {
    /// libarchive reads it like this module, if it is told not to use Joliet.
    Simple,
    /// The same, but the main volume seems to have no names. Then libarchive takes those of Joliet, if
    /// there are any, together with Rock Ridge. All volumes have the simple form, so it can choose.
    SimpleInAll,
    /// No volume that libarchive could take has any.
    Missing,
    /// libarchive must not use it, so something of the image is not shown.
    Unusual,
}

pub(crate) struct Checked {
    pub rock_ridge: RockRidge,
    /// libarchive must not find more, with the root folder.
    pub entries: u64,
}

/// How often libarchive goes from a folder to the one above it. It goes through all of them for each
/// entry when it reads it (`parse_file_info` looks for a loop) and when it returns it
/// (`build_pathname`), and once more for a folder in a moved one each time that one or one around it
/// gets its place (`rede_add_entry`).
#[derive(Clone, Copy, Default)]
struct Steps {
    /// For folders. Each one can have other folders above it than the one before.
    folders: u64,
    /// For other entries, which mostly have the same folders above as the one before.
    others: u64,
}

impl Steps {
    /// An entry at `depth`, in `moved` moved folders.
    fn add(&mut self, is_dir: bool, depth: usize, moved: u64) {
        if is_dir {
            self.folders = self
                .folders
                .saturating_add((2 + moved).saturating_mul(depth as u64));
        } else {
            self.others = self.others.saturating_add(2 * depth as u64);
        }
    }

    fn is_within(self, most: Steps) -> bool {
        self.folders <= most.folders && self.others <= most.others
    }
}

fn damaged(reason: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("ISO archive error: the file is damaged, {reason}"))
}

/// The number at `at`. The formats also store it in the other byte order, after this one.
fn u32_at(bytes: &[u8], at: usize) -> u32 {
    let bytes = bytes
        .get(at..at + 4)
        .and_then(|bytes| bytes.try_into().ok());
    bytes.map_or(0, u32::from_le_bytes)
}

/// Refuse an image whose folders use the same data too often, and find out about Rock Ridge.
pub(crate) fn check(file: &File, cancel: &CancelToken) -> Result<Checked, RustyRarError> {
    check_within(file, cancel, MAX_STEPS)
}

fn check_within(file: &File, cancel: &CancelToken, most: Steps) -> Result<Checked, RustyRarError> {
    let size = file.metadata()?.len();
    let mut walk = Walk {
        file: BufReader::new(file),
        size,
        cancel,
        block_size: SECTOR,
        additions: None,
        entries: 0,
        steps: Steps::default(),
        most,
        used: HashSet::new(),
        repeated: 0,
    };
    let (mut main_roots, mut roots) = (Vec::new(), Vec::new());
    let mut block_size = None;
    // Real discs have only a few.
    for sector in FIRST_SECTOR..FIRST_SECTOR + 256 {
        let Some(volume) = walk.read(sector * SECTOR as u64, SECTOR)? else {
            break;
        };
        if &volume[1..6] != b"CD001" || volume[0] == 255 {
            break;
        }
        // The main volume, and those with other kinds of names.
        if !matches!(volume[0], 1 | 2) {
            continue;
        }
        let own_size = usize::from(u16::from_le_bytes([volume[128], volume[129]]));
        if own_size < 512 || !own_size.is_power_of_two() {
            let text = format!("ISO with blocks of {own_size} bytes");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        if block_size.is_some_and(|size| size != own_size) {
            let text = "ISO whose volumes have blocks of different sizes".to_owned();
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        block_size = Some(own_size);
        let root = u32_at(&volume, 156 + 2);
        if !roots.contains(&root) {
            roots.push(root);
        }
        if volume[0] == 1 && !main_roots.contains(&root) {
            main_roots.push(root);
        }
        if roots.len() > MAX_ROOTS {
            let text = format!("ISO with more than {MAX_ROOTS} volumes");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
    }
    walk.block_size = block_size.unwrap_or(SECTOR);
    let mut rock_ridge = RockRidge::Missing;
    if let [root] = main_roots[..] {
        walk.additions = Some(Additions::default());
        rock_ridge = walk.volume(root)?;
        let mut entries = walk.entries;
        let others = roots.iter().filter(|other| **other != root);
        if rock_ridge == RockRidge::SimpleInAll {
            for other in others {
                walk.additions = Some(Additions::default());
                // The main volume has them, so they are missed if another one stops them.
                if !matches!(
                    walk.volume(*other)?,
                    RockRidge::Simple | RockRidge::SimpleInAll
                ) {
                    rock_ridge = RockRidge::Unusual;
                    break;
                }
                entries = walk.entries.max(entries);
            }
        }
        if matches!(rock_ridge, RockRidge::Simple | RockRidge::SimpleInAll) {
            return Ok(Checked {
                rock_ridge,
                entries,
            });
        }
        walk.additions = None;
    } else {
        // With several, it is not clear which one libarchive takes.
        for root in &main_roots {
            if walk.has_start(*root)? {
                rock_ridge = RockRidge::Unusual;
            }
        }
    }
    let mut entries = 0;
    for root in roots {
        walk.volume(root)?;
        entries = walk.entries.max(entries);
    }
    Ok(Checked {
        rock_ridge,
        entries,
    })
}

struct Walk<'a> {
    file: BufReader<&'a File>,
    size: u64,
    cancel: &'a CancelToken,
    block_size: usize,
    /// `None` if they are ignored.
    additions: Option<Additions>,
    entries: u64,
    steps: Steps,
    most: Steps,
    /// The blocks with folders.
    used: HashSet<u32>,
    /// How many bytes of them were read again.
    repeated: u64,
}

struct Folder {
    block: u32,
    size: u32,
    depth: usize,
    /// The moved folder that it is, or is stored in: its number in `Additions::moved`.
    moved: Option<usize>,
}

/// What was found of Rock Ridge in the whole volume.
#[derive(Default)]
struct Additions {
    /// Where parts of them are that had no space in the entries, and their lengths.
    areas: Vec<(u64, u32)>,
    areas_len: u64,
    /// The block of the folder that holds the moved ones.
    holder: Option<u32>,
    /// The block of the first folder in the root folder with the name that libarchive knows the
    /// holder by.
    named: Option<u32>,
    moved: Vec<Moved>,
    places: Vec<Place>,
}

/// A folder that is stored in the holder, because it is deeper than the format allows.
struct Moved {
    block: u32,
    /// How many folders are stored in it, with itself.
    folders: u64,
    /// How deep they are below it, added up.
    depths: u64,
    /// The same for the other entries.
    others: u64,
    other_depths: u64,
    /// How deep the deepest entry is below it.
    deepest: usize,
}

/// The mark for where a moved folder belongs.
struct Place {
    /// The block of that folder.
    target: u32,
    /// How deep the mark is stored.
    depth: usize,
    /// The block of the folder with the mark.
    parent: u32,
    /// The moved folder that the mark is stored in.
    inside: Option<usize>,
}

/// What the additions to an entry tell.
struct Found {
    is_dir: bool,
    /// This only marks the place of the folder at this block, which is stored elsewhere.
    place: Option<u32>,
    is_moved: bool,
    /// Whether there is anything that a system would show. If the root folder has nothing itself,
    /// libarchive prefers Joliet.
    has_details: bool,
    /// Where more of them are: the block, the start in it, and the length.
    more: Option<[u32; 3]>,
    /// How often each of `ONCE` was found, in the entry and where `more` led to.
    counts: [u8; ONCE.len()],
}

/// The additions that decide where an entry is in the tree or what kind it is. The first two come
/// too late for libarchive if they are not in the entry itself: it has looked at the entry by then
/// (`parse_file_info`), and reads what `CE` leads to only after a folder that ends where that starts
/// (`read_CE`), which can be never. `PL` and `ER` are not here: `parse_rockridge` has no use for
/// them, and xorriso writes two `ER` for a root folder with access lists or attributes.
const ONCE: [&[u8; 2]; 3] = [b"CL", b"RE", b"PX"];
/// The names of the folder with the moved ones (`parse_file_info`).
const HOLDER_NAMES: [&[u8]; 2] = [b"rr_moved", b".rr_moved"];

impl Walk<'_> {
    /// `None` if the file ends before.
    fn read(&mut self, start: u64, len: usize) -> Result<Option<Vec<u8>>, RustyRarError> {
        if start
            .checked_add(len as u64)
            .is_none_or(|end| end > self.size)
        {
            return Ok(None);
        }
        let mut data = vec![0; len];
        // Unlike `seek`, this keeps what was read ahead.
        let offset = start as i64 - self.file.stream_position()? as i64;
        self.file.seek_relative(offset)?;
        self.file.read_exact(&mut data)?;
        Ok(Some(data))
    }

    fn count(&mut self, block: u32) -> Result<(), RustyRarError> {
        self.cancel.check()?;
        if !self.used.insert(block) {
            self.repeated += self.block_size as u64;
        }
        if self.repeated > MAX_REPEATED {
            return Err(damaged("its list of files repeats itself"));
        }
        Ok(())
    }

    /// Go through all folders of a volume. It stops at the first unusual addition.
    fn volume(&mut self, root: u32) -> Result<RockRidge, RustyRarError> {
        self.used.clear();
        (self.repeated, self.entries, self.steps) = (0, 0, Steps::default());
        // The first entry of the root folder is for itself.
        let start = u64::from(root) * SECTOR as u64;
        let Some(first) = self.read(start, self.block_size)? else {
            return Ok(RockRidge::Missing);
        };
        let area = area_of(&first)?;
        if self.additions.is_some() && !area.starts_with(START) {
            return Ok(RockRidge::Missing);
        }
        let area = area
            .get(START.len()..)
            .and_then(|area| area.strip_prefix(&[0]))
            .unwrap_or_default();
        let mut own = Found::new(true);
        own.read(area, false);
        let Some(folder) = self.entry(&first, area, None)? else {
            return Ok(RockRidge::Unusual);
        };
        let mut folders = VecDeque::from_iter(folder);
        while let Some(folder) = folders.pop_front() {
            // Then libarchive stops too.
            if u64::from(folder.size) > MAX_HEADER_BYTES {
                return Err(damaged("a folder in it is too large"));
            }
            if folder.depth > MAX_DEPTH {
                return Err(damaged("its folders are too deep"));
            }
            let start = u64::from(folder.block) * self.block_size as u64;
            let len = (folder.size as usize).next_multiple_of(self.block_size);
            let Some(data) = self.read(start, len)? else {
                continue;
            };
            for (block, data) in (folder.block..).zip(data.chunks(self.block_size)) {
                self.count(block)?;
                let mut at = 0;
                while at + 33 < data.len()
                    && data[at] != 0
                    && at + usize::from(data[at]) <= data.len()
                {
                    let data = &data[at..];
                    at += usize::from(data[0]);
                    let area = area_of(data)?;
                    // The folder itself and the one above it.
                    if data[32] == 1 && data[33] <= 1 {
                        continue;
                    }
                    let Some(folder) = self.entry(data, area, Some(&folder))? else {
                        return Ok(RockRidge::Unusual);
                    };
                    folders.extend(folder);
                }
            }
        }
        let Some(additions) = &mut self.additions else {
            // Without Rock Ridge there is nothing else to show the image with.
            if !self.steps.is_within(self.most) {
                return Err(damaged("its folders are too deep for their number"));
            }
            return Ok(RockRidge::Unusual);
        };
        let moved = additions
            .moves_are_simple()
            .filter(|_| additions.have_own_areas());
        let Some(moved) = moved else {
            return Ok(RockRidge::Unusual);
        };
        let steps = Steps {
            folders: self.steps.folders.saturating_add(moved.folders),
            others: self.steps.others.saturating_add(moved.others),
        };
        Ok(match steps.is_within(self.most) {
            true if own.has_details => RockRidge::Simple,
            true => RockRidge::SimpleInAll,
            false => RockRidge::Unusual,
        })
    }

    /// Whether the root folder at this block starts the additions.
    fn has_start(&mut self, root: u32) -> Result<bool, RustyRarError> {
        let Some(first) = self.read(u64::from(root) * SECTOR as u64, self.block_size)? else {
            return Ok(false);
        };
        Ok(area_of(&first)?.starts_with(START))
    }

    /// Look at the entry at the start of `data`, with its additions. `parent` is the folder that it
    /// is stored in. Returns the folder that it leads to, if any, or `None` if the additions are
    /// unusual.
    fn entry(
        &mut self,
        data: &[u8],
        area: &[u8],
        parent: Option<&Folder>,
    ) -> Result<Option<Option<Folder>>, RustyRarError> {
        self.entries += 1;
        if self.entries > MAX_ISO_ENTRIES {
            let text = format!("ISO with more than {MAX_ISO_ENTRIES} entries");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        let is_dir = data[25] & IS_DIR != 0;
        let depth = parent.map_or(0, |parent| parent.depth + 1);
        let mut folder = Folder {
            block: u32_at(data, 2),
            size: u32_at(data, 10),
            depth,
            moved: None,
        };
        if self.additions.is_some() {
            let Some(found) = self.simple(area, is_dir)? else {
                return Ok(None);
            };
            let Some(additions) = &mut self.additions else {
                return Ok(None);
            };
            if depth == 1
                && is_dir
                && additions.named.is_none()
                && HOLDER_NAMES.contains(&&name_of(data, area)[..])
            {
                additions.named = Some(folder.block);
            }
            match additions.add(&found, &folder, parent) {
                Some(moved) => folder.moved = moved,
                None => return Ok(None),
            }
        }
        // Those in moved folders are counted when it is known where they belong.
        if folder.moved.is_none() {
            self.steps.add(is_dir, depth, 0);
        }
        if !is_dir {
            return Ok(Some(None));
        }
        // libarchive would read as much as all parts have, from the start of the first one.
        if data[25] & HAS_MORE_PARTS != 0 {
            return Err(damaged("a folder in it has several parts"));
        }
        Ok(Some(Some(folder)))
    }

    /// What the additions to an entry tell, if they have the simple form and agree with its flag for
    /// folders.
    fn simple(&mut self, area: &[u8], is_dir: bool) -> Result<Option<Found>, RustyRarError> {
        let mut found = Found::new(is_dir);
        if !found.read(area, false) {
            return Ok(None);
        }
        while let Some([block, start, len]) = found.more.take() {
            self.cancel.check()?;
            if u64::from(start) + u64::from(len) > self.block_size as u64 {
                return Ok(None);
            }
            let place = u64::from(block) * self.block_size as u64 + u64::from(start);
            let Some(area) = self.read(place, len as usize)? else {
                return Ok(None);
            };
            let Some(additions) = &mut self.additions else {
                return Ok(None);
            };
            additions.areas.push((place, len));
            additions.areas_len += u64::from(len);
            // This also ends a chain that leads back to itself.
            if additions.areas_len > self.size || additions.areas.len() as u64 > MAX_ISO_ENTRIES {
                return Ok(None);
            }
            if !found.read(&area, true) {
                return Ok(None);
            }
        }
        // The mark for a place is a file by its flag, whatever its mode says.
        let is_right = if found.place.is_some() {
            !is_dir
        } else {
            found.is_dir == is_dir
        };
        Ok(is_right.then_some(found))
    }
}

/// The name that libarchive has for an entry when it decides whether it holds the moved folders: the
/// plain one without its version and last dot, or the one of Rock Ridge as far as it is in the entry
/// itself (`parse_file_info`, `parse_rockridge_NM1`). `area` has the simple form.
fn name_of(data: &[u8], mut area: &[u8]) -> Vec<u8> {
    let mut name = &data[33..33 + usize::from(data[32])];
    name = name
        .strip_suffix(b";1")
        .filter(|_| name.len() > 2)
        .unwrap_or(name);
    name = name
        .strip_suffix(b".")
        .filter(|_| name.len() > 1)
        .unwrap_or(name);
    let (mut name, mut goes_on) = (name.to_vec(), false);
    while let [a, b, len @ (4..), version, ..] = *area {
        let Some((addition, rest)) = area.split_at_checked(len.into()) else {
            break;
        };
        area = rest;
        if [a, b, version] != *b"NM\x01" {
            continue;
        }
        if !std::mem::take(&mut goes_on) {
            name.clear();
        }
        match addition[4..] {
            [0, ref text @ ..] if !text.is_empty() => name.extend(text),
            [1, ref text @ ..] if !text.is_empty() => {
                name.extend(text);
                goes_on = true;
            }
            [2, ..] => name.push(b'.'),
            [4, ..] => name.extend(b".."),
            _ => {}
        }
    }
    name
}

/// The bytes after the name of the entry at the start of `data`.
fn area_of(data: &[u8]) -> Result<&[u8], RustyRarError> {
    let (len, name_len) = (usize::from(data[0]), usize::from(data[32]));
    if len < 34 || len > data.len() || name_len == 0 || name_len > len - 33 {
        return Err(damaged("an entry in it has a wrong length"));
    }
    // The name is filled up to an even place.
    Ok(data[..len].get(33 + (name_len | 1)..).unwrap_or_default())
}

impl Additions {
    /// Whether no two entries share a part of their additions. So all of them together are not longer
    /// than the file.
    fn have_own_areas(&mut self) -> bool {
        self.areas.sort_unstable();
        self.areas
            .windows(2)
            .all(|two| two[0].0 + u64::from(two[0].1) <= two[1].0)
    }

    /// Take note of an entry, which leads to `folder` if it is one, and is stored in `parent`. Returns
    /// the moved folder that it is or is in, or `None` if it has something to do with moved folders in
    /// another way than common programs write it.
    fn add(
        &mut self,
        found: &Found,
        folder: &Folder,
        parent: Option<&Folder>,
    ) -> Option<Option<usize>> {
        let inside = parent.and_then(|parent| parent.moved);
        if let Some(moved) = inside.and_then(|inside| self.moved.get_mut(inside)) {
            let below = folder.depth - MOVED_DEPTH;
            moved.deepest = moved.deepest.max(below);
            // A place counts as the folder that comes there.
            if found.is_dir {
                moved.folders += 1;
                moved.depths += below as u64;
            } else {
                moved.others += 1;
                moved.other_depths += below as u64;
            }
            // libarchive would show a folder whose place is in a moved one itself before that one
            // has its own place (`next_cache_entry`). Common programs never need this.
            if found.place.is_some() && below == 1 {
                return None;
            }
        }
        if self.moved.len() + self.places.len() >= MAX_MOVED
            && (found.is_moved || found.place.is_some())
        {
            return None;
        }
        if let Some(target) = found.place {
            let parent = parent.filter(|_| !found.is_moved)?;
            self.places.push(Place {
                target,
                depth: folder.depth,
                parent: parent.block,
                inside,
            });
        } else if found.is_moved {
            // All of them are in one folder, which is in the root folder.
            let parent = parent.filter(|parent| parent.depth + 1 == MOVED_DEPTH && found.is_dir)?;
            if *self.holder.get_or_insert(parent.block) != parent.block {
                return None;
            }
            let moved = Moved {
                block: folder.block,
                folders: 1,
                depths: 0,
                others: 0,
                other_depths: 0,
                deepest: 0,
            };
            self.moved.push(moved);
            return Some(Some(self.moved.len() - 1));
        }
        Some(inside)
    }

    /// Whether each moved folder has one place, and the folders are a tree when all are in their
    /// places. Returns the steps of libarchive for what is in the moved folders then.
    ///
    /// It keeps a list of the folders in each moved one (`next_cache_entry`). When one gets its place
    /// inside another, it goes through the folders above each one in the list, up to the moved one
    /// around them, and adds it to the list of that (`rede_add_entry`). This happens again for each
    /// moved folder around, and all of it in one call if nothing can be shown before. In a ring, it
    /// would never find a moved folder above. The folders above are never more than in the end, in
    /// whatever order it finds the places.
    fn moves_are_simple(&self) -> Option<Steps> {
        // libarchive refuses moved folders in any other folder than the one it knows by its name.
        if !self.moved.is_empty() && self.holder != self.named {
            return None;
        }
        let mut by_block = HashMap::new();
        for (index, moved) in self.moved.iter().enumerate() {
            if by_block.insert(moved.block, index).is_some() {
                return None;
            }
        }
        let mut places: Vec<Option<&Place>> = vec![None; self.moved.len()];
        for place in &self.places {
            let Some(index) = by_block.get(&place.target) else {
                return None;
            };
            // libarchive refuses one in the root folder or in the holder.
            let is_allowed = place.depth >= MOVED_DEPTH && Some(place.parent) != self.holder;
            if !is_allowed || places[*index].replace(place).is_some() {
                return None;
            }
        }
        // Where each one ends up: how deep, and in how many moved folders, with itself.
        let mut ends: Vec<Option<(usize, u64)>> = vec![None; self.moved.len()];
        let mut steps = Steps::default();
        for first in 0..self.moved.len() {
            // The moved folders around this one that are not known yet, from the inside.
            let mut around = Vec::new();
            let mut next = Some(first);
            let mut outer = (0, 0);
            while let Some(index) = next {
                if let Some(end) = ends[index] {
                    outer = end;
                    break;
                }
                // A ring.
                if around.len() > self.moved.len() {
                    return None;
                }
                around.push(index);
                let Some(place) = places[index] else {
                    return None;
                };
                next = place.inside;
            }
            for index in around.into_iter().rev() {
                let (moved, Some(place)) = (&self.moved[index], places[index]) else {
                    return None;
                };
                let depth = match place.inside {
                    Some(_) => outer.0 + place.depth - MOVED_DEPTH,
                    None => place.depth,
                };
                if depth + moved.deepest > MAX_DEPTH {
                    return None;
                }
                outer = (depth, outer.1 + 1);
                ends[index] = Some(outer);
                // Each folder in it, also once for each moved folder around it, with all levels above.
                let levels = (moved.folders * depth as u64).saturating_add(moved.depths);
                steps.folders = steps
                    .folders
                    .saturating_add((2 + outer.1).saturating_mul(levels));
                let levels = (moved.others * depth as u64).saturating_add(moved.other_depths);
                steps.others = steps.others.saturating_add(2 * levels);
            }
        }
        Some(steps)
    }
}

impl Found {
    fn new(is_dir: bool) -> Self {
        Self {
            is_dir,
            place: None,
            is_moved: false,
            has_details: false,
            more: None,
            counts: [0; ONCE.len()],
        }
    }

    /// Each addition has a name of two letters, its length, a version and its content. Returns whether
    /// `area` has at least one, and nothing unusual. `is_more` tells that it is not in the entry
    /// itself. libarchive reads both with `parse_rockridge`.
    fn read(&mut self, mut area: &[u8], is_more: bool) -> bool {
        let mut has_any = false;
        while let [a @ b'A'..=b'Z', b @ b'A'..=b'Z', len @ (4..), version, ..] = *area {
            let Some((addition, rest)) = area.split_at_checked(len.into()) else {
                return false;
            };
            let content = &addition[4..];
            // What makes libarchive see Rock Ridge in the root folder (`choose_volume`).
            let is_detail = matches!(&[a, b], b"NM" | b"PX" | b"TF" | b"SL")
                || (&[a, b] == b"PN" && content.len() == 16);
            self.has_details |= is_detail && version == 1;
            if let Some(index) = ONCE.iter().position(|name| **name == [a, b]) {
                self.counts[index] += 1;
                if self.counts[index] > 1 || (is_more && index < 2) {
                    return false;
                }
            }
            match (&[a, b], version, content.len()) {
                (b"CE", 1, 24) => {
                    let place = [0, 8, 16].map(|at| u32_at(content, at));
                    // With two, there would be twice as many after each block.
                    if self.more.replace(place).is_some() {
                        return false;
                    }
                }
                (b"CL", 1, 8) => self.place = Some(u32_at(content, 0)).filter(|block| *block != 0),
                (b"RE", 1, _) => self.is_moved = true,
                (b"PX", 1, 8..) => {
                    let mode = u32_at(content, 0);
                    self.is_dir = mode & u32::from(libc::S_IFMT) == u32::from(libc::S_IFDIR);
                }
                // The start belongs only to the root folder. After an end, libarchive ignores the
                // additions of all other entries too.
                (b"SP" | b"ST", ..) => return false,
                _ => {}
            }
            area = rest;
            has_any = true;
        }
        // A zero ends them, whatever follows. After it, `hdiutil` has padding with a name.
        has_any && area.first().is_none_or(|byte| *byte == 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// An entry of a folder. `mode` is for Rock Ridge.
    fn record(block: u32, flags: u8, name: &[u8], start: &[u8], mode: Option<u32>) -> Vec<u8> {
        let both = |number: u32| [number.to_le_bytes(), number.to_be_bytes()].concat();
        let mut record = [
            &[0, 0][..],
            &both(block),
            &both(SECTOR as u32),
            &[0; 7],
            &[flags, 0, 0, 1, 0, 0, 1],
        ]
        .concat();
        record.extend([&[name.len() as u8][..], name].concat());
        record.resize(record.len().next_multiple_of(2), 0);
        record.extend(start);
        if let Some(mode) = mode {
            record.extend(
                [
                    &b"PX\x24\x01"[..],
                    &both(mode),
                    &both(1),
                    &both(0),
                    &both(0),
                ]
                .concat(),
            );
        }
        record[0] = record.len() as u8;
        record
    }

    /// An image with `depth` folders inside each other, and `files` files in the last one.
    fn image(depth: u32, files: u32, has_rock_ridge: bool) -> File {
        const ROOT: u32 = 20;
        let kind = |mode: u32| has_rock_ridge.then_some(mode);
        let mut data = vec![0; ROOT as usize * SECTOR];
        let mut volume = b"\x01CD001\x01".to_vec();
        volume.resize(128, 0);
        volume.extend([0, 8, 8, 0]);
        volume.resize(156, 0);
        volume.extend(record(ROOT, 2, b"\0", &[], None));
        data[16 * SECTOR..][..volume.len()].copy_from_slice(&volume);
        data[17 * SECTOR..][..7].copy_from_slice(b"\xffCD001\x01");
        for level in 0..=depth {
            let at = ROOT + level;
            let start = if level == 0 && has_rock_ridge {
                &START[..]
            } else {
                &[]
            };
            let mut folder = record(
                at,
                2,
                b"\0",
                &[start, &[0][..start.len().min(1)]].concat(),
                kind(0o40_755),
            );
            folder.extend(record(
                at.saturating_sub(1),
                2,
                b"\x01",
                &[],
                kind(0o40_755),
            ));
            if level < depth {
                folder.extend(record(at + 1, 2, b"D", &[], kind(0o40_755)));
            } else {
                (0..files).for_each(|i| {
                    folder.extend(record(0, 0, &[b'A' + i as u8], &[], kind(0o100_644)))
                });
            }
            folder.resize(SECTOR, 0);
            data.extend(folder);
        }
        let mut file = tempfile::tempfile().unwrap();
        file.write_all(&data).unwrap();
        file
    }

    /// libarchive goes through the folders above each entry, twice.
    #[test]
    fn the_steps_through_the_folders_above_have_a_limit() {
        let cancel = CancelToken::new();
        let check =
            |file: &File, folders, others| check_within(file, &cancel, Steps { folders, others });
        // Ten folders at the depths 1 to 10, and five files at 11.
        for has_rock_ridge in [true, false] {
            let file = image(10, 5, has_rock_ridge);
            let kind = if has_rock_ridge {
                RockRidge::Simple
            } else {
                RockRidge::Missing
            };
            let checked = check(&file, 2 * 55, 2 * 55).unwrap();
            assert_eq!((checked.rock_ridge, checked.entries), (kind, 16));
            // Without Rock Ridge it is the same work, and nothing else is left.
            for (folders, others) in [(2 * 55 - 1, 2 * 55), (2 * 55, 2 * 55 - 1)] {
                let error = check(&file, folders, others).err().expect("it is accepted");
                assert!(
                    error.to_string().contains("too deep for their number"),
                    "{error}"
                );
            }
        }
        assert!(check(&image(400, 60, true), FOLDER_STEPS, OTHER_STEPS).is_ok());
    }
}
