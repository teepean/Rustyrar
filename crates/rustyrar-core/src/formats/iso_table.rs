//! Looks for lists of files in an ISO that point to the same data again and again. libarchive reads
//! and keeps it each time, within one call that cannot be cancelled. So an image of 80 KB could take
//! forever, or all memory.
//!
//! This goes through the folders like libarchive does. Where the two could differ, it looks at more:
//! at the folders of all volumes, and at entries that libarchive would refuse.

use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};

use crate::RustyRarError;
use crate::formats::libarchive_fmt::MAX_HEADER_BYTES;
use crate::progress::CancelToken;

/// The volume descriptors start at this sector, and each has one.
const FIRST_SECTOR: u64 = 16;
const SECTOR: usize = 2048;
/// How many bytes may be used again. Common programs never do that.
const MAX_REPEATED: u64 = 8 << 20;
/// Common are one or two, and a third with the same root folder as the first.
const MAX_ROOTS: usize = 8;

const IS_DIR: u8 = 2;
const HAS_MORE_PARTS: u8 = 0x80;

fn damaged(reason: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("ISO archive error: the file is damaged, {reason}"))
}

/// The number at `at`. The formats also store it in the other byte order, after this one.
fn u32_at(bytes: &[u8], at: usize) -> u32 {
    let bytes = bytes.get(at..at + 4).and_then(|bytes| bytes.try_into().ok());
    bytes.map_or(0, u32::from_le_bytes)
}

/// Refuse an image whose lists of files use the same data too often.
pub(crate) fn check(file: &mut File, cancel: &CancelToken) -> Result<(), RustyRarError> {
    let size = file.metadata()?.len();
    let mut walk = Walk {
        file,
        size,
        cancel,
        block_size: SECTOR,
        extra: None,
        area_block: None,
        used: HashMap::new(),
        repeated: 0,
    };
    let mut roots = Vec::new();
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
        let is_usual = own_size >= 512 && own_size.is_power_of_two();
        if !is_usual || block_size.is_some_and(|size| size != own_size) {
            let text = format!("ISO with blocks of {own_size} bytes");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        block_size = Some(own_size);
        // The place of the root folder is the same for all volumes with the same names.
        let root = (volume[0], u32_at(&volume, 156 + 2));
        if !roots.contains(&root) {
            roots.push(root);
        }
        if roots.len() > MAX_ROOTS {
            let text = format!("ISO with more than {MAX_ROOTS} volumes");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
    }
    walk.block_size = block_size.unwrap_or(SECTOR);
    // libarchive starts with the main volume, and what it finds out there stays for the others.
    roots.sort_by_key(|(kind, _)| *kind);
    let mut extra = None;
    for (i, (_, root)) in roots.into_iter().enumerate() {
        walk.extra = extra;
        walk.volume(root)?;
        if i == 0 {
            extra = walk.extra;
        }
    }
    Ok(())
}

struct Walk<'a> {
    file: &'a mut File,
    size: u64,
    cancel: &'a CancelToken,
    block_size: usize,
    /// With Rock Ridge, each entry has additions after its name and this many other bytes.
    extra: Option<u8>,
    /// The last block with more additions. Entries often share one, each with its own part.
    area_block: Option<(u32, Vec<u8>)>,
    /// How many bytes were used of each block.
    used: HashMap<u32, u64>,
    /// How many more those were than the blocks have.
    repeated: u64,
}

struct Folder {
    block: u32,
    size: u32,
}

/// What the additions to an entry tell.
struct Additions {
    is_dir: bool,
    /// This only marks the place of a folder that is stored elsewhere.
    is_moved: bool,
    /// Where more of them are: the block, and the part of it.
    more: Option<(u32, usize, usize)>,
}

impl Walk<'_> {
    /// `None` if the file ends before.
    fn read(&mut self, start: u64, len: usize) -> Result<Option<Vec<u8>>, RustyRarError> {
        if start.checked_add(len as u64).is_none_or(|end| end > self.size) {
            return Ok(None);
        }
        let mut data = vec![0; len];
        self.file.seek(SeekFrom::Start(start))?;
        self.file.read_exact(&mut data)?;
        Ok(Some(data))
    }

    fn count(&mut self, block: u32, len: usize) -> Result<(), RustyRarError> {
        self.cancel.check()?;
        let whole = self.block_size as u64;
        let used = self.used.entry(block).or_default();
        let before = *used;
        *used += len as u64;
        self.repeated += (*used).max(whole) - before.max(whole);
        if self.repeated > MAX_REPEATED {
            return Err(damaged("its list of files repeats itself"));
        }
        Ok(())
    }

    /// Go through all folders of a volume.
    fn volume(&mut self, root: u32) -> Result<(), RustyRarError> {
        self.used.clear();
        self.repeated = 0;
        // The first entry of the root folder is for itself.
        let start = u64::from(root) * SECTOR as u64;
        let Some(first) = self.read(start, self.block_size)? else { return Ok(()) };
        let mut folders = VecDeque::from_iter(self.entry(&first, true)?.flatten());
        while let Some(folder) = folders.pop_front() {
            // Then libarchive stops too.
            if u64::from(folder.size) > MAX_HEADER_BYTES {
                return Err(damaged("a folder in it is too large"));
            }
            let start = u64::from(folder.block) * self.block_size as u64;
            let len = (folder.size as usize).next_multiple_of(self.block_size);
            let Some(data) = self.read(start, len)? else { continue };
            for (block, data) in (folder.block..).zip(data.chunks(self.block_size)) {
                self.count(block, data.len())?;
                let mut at = 0;
                while at + 33 < data.len() && data[at] != 0 && at + usize::from(data[at]) <= data.len() {
                    let Some(folder) = self.entry(&data[at..], false)? else { break };
                    folders.extend(folder);
                    at += usize::from(data[at]);
                }
            }
        }
        Ok(())
    }

    /// Look at the entry at the start of `data`. Returns the folder that it leads to, if any.
    /// `None` if it is not valid, where libarchive stops.
    fn entry(&mut self, data: &[u8], is_root: bool) -> Result<Option<Option<Folder>>, RustyRarError> {
        let len = usize::from(data[0]);
        let name_len = usize::from(data[32]);
        if len < 34 || len > data.len() || name_len == 0 || name_len > len - 33 {
            return Ok(None);
        }
        // The folder itself and the one above it.
        if !is_root && name_len == 1 && data[33] <= 1 {
            return Ok(Some(None));
        }
        let folder = Folder { block: u32_at(data, 2), size: u32_at(data, 10) };
        let flags = data[25];
        let mut found = Additions { is_dir: flags & IS_DIR != 0, is_moved: false, more: None };
        // The name is filled up to an even place.
        let mut area = data[..len].get(33 + (name_len | 1)..).unwrap_or_default();
        if is_root && area.len() >= 7 && area.starts_with(b"SP\x07\x01\xbe\xef") {
            self.extra = Some(area[6]);
            area = &area[7..];
        }
        if let Some(skipped) = self.extra {
            found.read(area.get(usize::from(skipped)..).unwrap_or_default())?;
            while let Some((block, start, len)) = found.more.take() {
                self.count(block, len)?;
                if self.area_block.as_ref().is_none_or(|(last, _)| *last != block) {
                    let place = u64::from(block) * self.block_size as u64;
                    let Some(data) = self.read(place, self.block_size)? else { break };
                    self.area_block = Some((block, data));
                }
                let data = self.area_block.as_ref().map_or(&[][..], |(_, data)| data);
                let Some(area) = start.checked_add(len).and_then(|end| data.get(start..end)) else {
                    break;
                };
                found.read(area)?;
            }
        }
        if !found.is_dir || found.is_moved {
            return Ok(Some(None));
        }
        // libarchive would read as much as all parts have, from the start of the first one.
        if flags & HAS_MORE_PARTS != 0 {
            return Err(damaged("a folder in it has several parts"));
        }
        Ok(Some(Some(folder)))
    }
}

impl Additions {
    /// Each has a name of two letters, its length, a version and its content.
    fn read(&mut self, mut area: &[u8]) -> Result<(), RustyRarError> {
        while let [a @ b'A'..=b'Z', b @ b'A'..=b'Z', len @ (4..), version, ..] = *area {
            let Some((addition, rest)) = area.split_at_checked(len.into()) else { break };
            let content = &addition[4..];
            match (&[a, b], version, content.len()) {
                (b"CE", 1, 24) => {
                    let place = [0, 8, 16].map(|at| u32_at(content, at));
                    // With two, there would be twice as many after each block.
                    if self.more.replace((place[0], place[1] as usize, place[2] as usize)).is_some() {
                        return Err(damaged("an entry in it continues at two places"));
                    }
                }
                (b"CL", 1, 8) => self.is_moved = u32_at(content, 0) != 0,
                (b"PX", 1, 8..) => {
                    let mode = u32_at(content, 0);
                    self.is_dir = mode & u32::from(libc::S_IFMT) == u32::from(libc::S_IFDIR);
                }
                // The end of this area.
                (b"ST", 1, 0) => break,
                _ => {}
            }
            area = rest;
        }
        Ok(())
    }
}
