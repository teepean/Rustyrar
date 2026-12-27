//! Goes through the folders of an ISO before libarchive does, which reads and keeps the same data as
//! often as something points to it, within one call that cannot be cancelled. So an image of 80 KB
//! could take forever, or all memory.
//!
//! That only helps if both read the same. For the plain format this is simple, and whatever is wrong
//! there is refused. The additions of Rock Ridge (long names, links, moved folders) have many rules,
//! and libarchive changes its mind about them on the way. So it may use them only if all of them have
//! the simple form that common programs write. Otherwise it is told to ignore them.

use std::collections::{HashSet, VecDeque};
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
/// levels, and macOS about 500.
const MAX_DEPTH: usize = 400;
/// Moved folders and the places where they belong. libarchive compares each with each.
const MAX_MOVED: usize = 20_000;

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
    Missing,
    /// libarchive must not use it.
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
    // With several, it is not clear which one libarchive takes.
    if let [root] = main_roots[..] {
        walk.additions = Some(Additions::default());
        rock_ridge = walk.volume(root)?;
        let mut entries = walk.entries;
        let others = roots.iter().filter(|other| **other != root);
        if rock_ridge == RockRidge::SimpleInAll {
            for other in others {
                walk.additions = Some(Additions::default());
                rock_ridge = match walk.volume(*other)? {
                    RockRidge::Simple => RockRidge::SimpleInAll,
                    other => other,
                };
                entries = walk.entries.max(entries);
                if rock_ridge != RockRidge::SimpleInAll {
                    break;
                }
            }
        }
        if matches!(rock_ridge, RockRidge::Simple | RockRidge::SimpleInAll) {
            return Ok(Checked { rock_ridge, entries });
        }
        walk.additions = None;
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
}

/// What was found of Rock Ridge in the whole volume.
#[derive(Default)]
struct Additions {
    /// Where parts of them are that had no space in the entries, and their lengths.
    areas: Vec<(u64, u32)>,
    areas_len: u64,
    moved: usize,
}

/// What the additions to an entry tell.
struct Found {
    is_dir: bool,
    /// This only marks the place of a folder that is stored elsewhere.
    is_place: bool,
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
        let Some(folder) = self.entry(&first, area, 0)? else {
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
                    let Some(folder) = self.entry(data, area, folder.depth + 1)? else {
                        return Ok(RockRidge::Unusual);
                    };
                    folders.extend(folder);
                }
            }
        }
        Ok(match self.additions.as_mut().is_some_and(Additions::have_own_areas) {
            true if own.has_details => RockRidge::Simple,
            true => RockRidge::SimpleInAll,
            false => RockRidge::Unusual,
        })
    }

    /// Look at the entry at the start of `data`, with its additions. Returns the folder that it leads
    /// to, if any, or `None` if the additions are unusual.
    fn entry(
        &mut self,
        data: &[u8],
        area: &[u8],
        depth: usize,
    ) -> Result<Option<Option<Folder>>, RustyRarError> {
        self.entries += 1;
        if self.entries > MAX_ISO_ENTRIES {
            let text = format!("ISO with more than {MAX_ISO_ENTRIES} entries");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        let is_dir = data[25] & IS_DIR != 0;
        if self.additions.is_some() && !self.is_simple(area, is_dir)? {
            return Ok(None);
        }
        if !is_dir {
            return Ok(Some(None));
        }
        // libarchive would read as much as all parts have, from the start of the first one.
        if data[25] & HAS_MORE_PARTS != 0 {
            return Err(damaged("a folder in it has several parts"));
        }
        Ok(Some(Some(Folder { block: u32_at(data, 2), size: u32_at(data, 10), depth })))
    }

    /// Whether the additions to an entry have the simple form, and agree with its flag for folders.
    fn is_simple(&mut self, area: &[u8], is_dir: bool) -> Result<bool, RustyRarError> {
        let mut found = Found::new(is_dir);
        if !found.read(area) {
            return Ok(false);
        }
        while let Some([block, start, len]) = found.more.take() {
            self.cancel.check()?;
            if u64::from(start) + u64::from(len) > self.block_size as u64 {
                return Ok(false);
            }
            let place = u64::from(block) * self.block_size as u64 + u64::from(start);
            let Some(area) = self.read(place, len as usize)? else { return Ok(false) };
            let Some(additions) = &mut self.additions else { return Ok(false) };
            additions.areas.push((place, len));
            additions.areas_len += u64::from(len);
            // This also ends a chain that leads back to itself.
            if additions.areas_len > self.size || additions.areas.len() as u64 > MAX_ISO_ENTRIES {
                return Ok(false);
            }
            if !found.read(&area) {
                return Ok(false);
            }
        }
        let Some(additions) = &mut self.additions else { return Ok(false) };
        additions.moved += usize::from(found.is_moved || found.is_place);
        let is_right = if found.is_place { !is_dir } else { found.is_dir == is_dir };
        Ok(is_right && additions.moved <= MAX_MOVED)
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
}

impl Found {
    fn new(is_dir: bool) -> Self {
        Self { is_dir, is_place: false, is_moved: false, has_details: false, more: None }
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
                (b"CL", 1, 8) => self.is_place = u32_at(content, 0) != 0,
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
