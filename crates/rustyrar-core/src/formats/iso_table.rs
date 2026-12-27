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
/// How many steps libarchive may take to put the moved folders back, in one call that cannot be
/// cancelled: see `Additions::moves_are_simple`. It takes about 0.2 s for them. A tree of 100,000
/// folders that is 40 levels deep needs a quarter of this.
const MAX_MOVE_STEPS: u64 = 100_000_000;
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

fn damaged(reason: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("ISO archive error: the file is damaged, {reason}"))
}

/// The number at `at`. The formats also store it in the other byte order, after this one.
fn u32_at(bytes: &[u8], at: usize) -> u32 {
    let bytes = bytes.get(at..at + 4).and_then(|bytes| bytes.try_into().ok());
    bytes.map_or(0, u32::from_le_bytes)
}

/// Refuse an image whose folders use the same data too often, and find out about Rock Ridge.
pub(crate) fn check(file: &File, cancel: &CancelToken) -> Result<Checked, RustyRarError> {
    let size = file.metadata()?.len();
    let mut walk = Walk {
        file: BufReader::new(file),
        size,
        cancel,
        block_size: SECTOR,
        additions: None,
        entries: 0,
        used: HashSet::new(),
        repeated: 0,
    };
    let (mut main_roots, mut roots) = (Vec::new(), Vec::new());
    let mut block_size = None;
    // Real discs have only a few.
    for sector in FIRST_SECTOR..FIRST_SECTOR + 256 {
        let Some(volume) = walk.read(sector * SECTOR as u64, SECTOR)? else { break };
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
                if !matches!(walk.volume(*other)?, RockRidge::Simple | RockRidge::SimpleInAll) {
                    rock_ridge = RockRidge::Unusual;
                    break;
                }
                entries = walk.entries.max(entries);
            }
        }
        if matches!(rock_ridge, RockRidge::Simple | RockRidge::SimpleInAll) {
            return Ok(Checked { rock_ridge, entries });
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
    Ok(Checked { rock_ridge, entries })
}

struct Walk<'a> {
    file: BufReader<&'a File>,
    size: u64,
    cancel: &'a CancelToken,
    block_size: usize,
    /// `None` if they are ignored.
    additions: Option<Additions>,
    entries: u64,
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
}

impl Walk<'_> {
    /// `None` if the file ends before.
    fn read(&mut self, start: u64, len: usize) -> Result<Option<Vec<u8>>, RustyRarError> {
        if start.checked_add(len as u64).is_none_or(|end| end > self.size) {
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
        (self.repeated, self.entries) = (0, 0);
        // The first entry of the root folder is for itself.
        let start = u64::from(root) * SECTOR as u64;
        let Some(first) = self.read(start, self.block_size)? else {
            return Ok(RockRidge::Missing);
        };
        let area = area_of(&first)?;
        if self.additions.is_some() && !area.starts_with(START) {
            return Ok(RockRidge::Missing);
        }
        let area = area.get(START.len()..).and_then(|area| area.strip_prefix(&[0])).unwrap_or_default();
        let mut own = Found::new(true);
        own.read(area);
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
            let Some(data) = self.read(start, len)? else { continue };
            for (block, data) in (folder.block..).zip(data.chunks(self.block_size)) {
                self.count(block)?;
                let mut at = 0;
                while at + 33 < data.len() && data[at] != 0 && at + usize::from(data[at]) <= data.len() {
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
        let is_simple = |additions: &mut Additions| {
            additions.have_own_areas() && additions.moves_are_simple()
        };
        Ok(match self.additions.as_mut().is_some_and(is_simple) {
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
        let mut folder = Folder { block: u32_at(data, 2), size: u32_at(data, 10), depth, moved: None };
        if self.additions.is_some() {
            let Some(found) = self.simple(area, is_dir)? else { return Ok(None) };
            let Some(additions) = &mut self.additions else { return Ok(None) };
            match additions.add(&found, &folder, parent) {
                Some(moved) => folder.moved = moved,
                None => return Ok(None),
            }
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
        if !found.read(area) {
            return Ok(None);
        }
        while let Some([block, start, len]) = found.more.take() {
            self.cancel.check()?;
            if u64::from(start) + u64::from(len) > self.block_size as u64 {
                return Ok(None);
            }
            let place = u64::from(block) * self.block_size as u64 + u64::from(start);
            let Some(area) = self.read(place, len as usize)? else { return Ok(None) };
            let Some(additions) = &mut self.additions else { return Ok(None) };
            additions.areas.push((place, len));
            additions.areas_len += u64::from(len);
            // This also ends a chain that leads back to itself.
            if additions.areas_len > self.size || additions.areas.len() as u64 > MAX_ISO_ENTRIES {
                return Ok(None);
            }
            if !found.read(&area) {
                return Ok(None);
            }
        }
        // The mark for a place is a file by its flag, whatever its mode says.
        let is_right = if found.place.is_some() { !is_dir } else { found.is_dir == is_dir };
        Ok(is_right.then_some(found))
    }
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
        self.areas.windows(2).all(|two| two[0].0 + u64::from(two[0].1) <= two[1].0)
    }

    /// Take note of an entry, which leads to `folder` if it is one, and is stored in `parent`. Returns
    /// the moved folder that it is or is in, or `None` if it has something to do with moved folders in
    /// another way than common programs write it.
    fn add(&mut self, found: &Found, folder: &Folder, parent: Option<&Folder>) -> Option<Option<usize>> {
        let inside = parent.and_then(|parent| parent.moved);
        if let Some(moved) = inside.and_then(|inside| self.moved.get_mut(inside)) {
            let below = folder.depth - MOVED_DEPTH;
            moved.deepest = moved.deepest.max(below);
            if found.is_dir {
                moved.folders += 1;
                moved.depths += below as u64;
            }
        }
        if self.moved.len() + self.places.len() >= MAX_MOVED && (found.is_moved || found.place.is_some()) {
            return None;
        }
        if let Some(target) = found.place {
            let parent = parent.filter(|_| !found.is_moved)?;
            self.places.push(Place { target, depth: folder.depth, parent: parent.block, inside });
        } else if found.is_moved {
            // All of them are in one folder, which is in the root folder.
            let parent = parent.filter(|parent| parent.depth + 1 == MOVED_DEPTH && found.is_dir)?;
            if *self.holder.get_or_insert(parent.block) != parent.block {
                return None;
            }
            self.moved.push(Moved { block: folder.block, folders: 1, depths: 0, deepest: 0 });
            return Some(Some(self.moved.len() - 1));
        }
        Some(inside)
    }

    /// Whether each moved folder has one place, the folders are a tree when all are in their places,
    /// and libarchive has not too much work with that.
    ///
    /// It keeps a list of the folders in each moved one. When one gets its place inside another, it
    /// goes through the folders above each one in the list, up to the moved one around them, and adds
    /// it to the list of that. This happens again for each moved folder around, and all of it in one
    /// call if nothing can be shown before. In a ring, it would never find a moved folder above.
    fn moves_are_simple(&self) -> bool {
        let mut by_block = HashMap::new();
        for (index, moved) in self.moved.iter().enumerate() {
            if by_block.insert(moved.block, index).is_some() {
                return false;
            }
        }
        let mut places: Vec<Option<&Place>> = vec![None; self.moved.len()];
        for place in &self.places {
            let Some(index) = by_block.get(&place.target) else { return false };
            // libarchive refuses one in the root folder or in the holder.
            let is_allowed = place.depth >= MOVED_DEPTH && Some(place.parent) != self.holder;
            if !is_allowed || places[*index].replace(place).is_some() {
                return false;
            }
        }
        // Where each one ends up: how deep, and in how many moved folders, with itself.
        let mut ends: Vec<Option<(usize, u64)>> = vec![None; self.moved.len()];
        let mut steps = 0u64;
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
                    return false;
                }
                around.push(index);
                let Some(place) = places[index] else { return false };
                next = place.inside;
            }
            for index in around.into_iter().rev() {
                let (moved, Some(place)) = (&self.moved[index], places[index]) else { return false };
                let depth = match place.inside {
                    Some(_) => outer.0 + place.depth - MOVED_DEPTH,
                    None => place.depth,
                };
                if depth + moved.deepest > MAX_DEPTH {
                    return false;
                }
                outer = (depth, outer.1 + 1);
                ends[index] = Some(outer);
                // Each folder in it, once for each moved folder around it, with all levels above.
                let levels = moved.folders * depth as u64 + moved.depths;
                steps = steps.saturating_add(outer.1.saturating_mul(levels));
            }
        }
        steps <= MAX_MOVE_STEPS
    }
}

impl Found {
    fn new(is_dir: bool) -> Self {
        Self { is_dir, place: None, is_moved: false, has_details: false, more: None }
    }

    /// Each addition has a name of two letters, its length, a version and its content. Returns whether
    /// `area` has at least one, and nothing unusual.
    fn read(&mut self, mut area: &[u8]) -> bool {
        let mut has_any = false;
        while let [a @ b'A'..=b'Z', b @ b'A'..=b'Z', len @ (4..), version, ..] = *area {
            let Some((addition, rest)) = area.split_at_checked(len.into()) else { return false };
            let content = &addition[4..];
            self.has_details |= matches!(&[a, b], b"NM" | b"PX" | b"TF" | b"SL" | b"PN") && version == 1;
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
