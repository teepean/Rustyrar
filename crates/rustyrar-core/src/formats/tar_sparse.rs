//! Sparse files in PAX headers, which the `tar` crate does not know. It would give the stored
//! parts, or even the list of parts, as the whole file.
//!
//! GNU tar has three forms: 0.0 and 0.1 have the map of the parts in the PAX header, and 1.0, which
//! macOS uses too, in front of the data. In all of them, only the parts are stored. That is also so
//! in the old form, which has the map in the header of the entry: `tar_entries` reads it.

use std::io::{self, Read};
use std::vec;

use crate::RustyRarError;
use crate::formats::{WholeEntry, reading_error};

/// The most parts that are accepted. They take 16 MB of memory, and are read as fast as other data.
/// A disk image with holes has some thousand of them.
pub(crate) const MAX_PARTS: u64 = 1 << 20;
/// The most empty lines in a row inside an attribute. There is no way to tell more of them from the
/// end of the header, and this many are looked at for each entry with such an attribute.
const MAX_EMPTY_LINES: u32 = 1 << 16;
const BLOCK: usize = 512;

/// What the PAX header says about an entry with holes.
pub(crate) struct Sparse {
    /// The real name. The entry itself can have a made-up one.
    pub name: Option<String>,
    /// The size with the holes, if it is known.
    pub size: Option<u64>,
    map: Result<Map, Refused>,
}

/// Why a file cannot be read.
enum Refused {
    Damaged,
    Unknown,
    NoDescription,
}

enum Map {
    InHeader(Vec<Part>),
    BeforeData,
}

/// The position in the file, and the length.
pub(crate) type Part = (u64, u64);

/// The parts as they are read from a PAX header, number by number.
#[derive(Default)]
struct Parts {
    parts: Vec<Part>,
    /// The start of a part whose length is still to come.
    start: Option<u64>,
    is_damaged: bool,
}

impl Parts {
    fn add(&mut self, number: Option<u64>) {
        match (number, self.start.take()) {
            _ if self.is_damaged => {}
            (Some(len), Some(start)) if (self.parts.len() as u64) < MAX_PARTS => {
                self.parts.push((start, len));
            }
            (Some(start), None) => self.start = Some(start),
            _ => self.is_damaged = true,
        }
    }

    /// `None` if a number is missing or wrong, or there are not `count` parts.
    fn complete(self, count: Option<u64>) -> Option<Vec<Part>> {
        let is_complete = !self.is_damaged && self.start.is_none();
        Some(self.parts).filter(|parts| is_complete && count == Some(parts.len() as u64))
    }
}

fn number(value: &[u8]) -> Option<u64> {
    // `parse` would accept a plus sign.
    if value.is_empty() || !value.iter().all(u8::is_ascii_digit) {
        return None;
    }
    std::str::from_utf8(value).ok()?.parse().ok()
}

impl Sparse {
    /// A file of the old form, with `size` bytes. `parts` is `None` if its list is damaged.
    pub fn old(size: u64, parts: Option<Vec<Part>>) -> Self {
        let map = parts.map(Map::InHeader).ok_or(Refused::Damaged);
        Self {
            name: None,
            size: Some(size),
            map,
        }
    }

    /// `None` if the entry is stored completely. It must be a file.
    pub fn of<R: Read>(entry: &mut tar::Entry<'_, R>) -> io::Result<Option<Self>> {
        let stored = entry.size();
        let made_up_name = {
            let name = entry.header().path_bytes();
            name.split(|b| *b == b'/')
                .any(|part| part.starts_with(b"GNUSparseFile."))
        };
        let Some(mut extensions) = entry.pax_extensions()? else {
            return Ok(None);
        };

        let mut name = None;
        let mut size = None;
        let (mut major, mut minor, mut count) = (None, None, None);
        let mut parts = Parts::default();
        let mut is_sparse = false;
        let mut problem = None;
        // Records that the crate cannot read are other attributes with line ends in them.
        let mut has_unreadable = false;
        let mut empty = 0;
        loop {
            // The crate ends at an empty line, and then goes on with the next one if there is more.
            // Only an attribute with line ends has one, and that was unreadable before.
            let extension = match extensions.next() {
                Some(Ok(extension)) => extension,
                Some(Err(_)) => {
                    (has_unreadable, empty) = (true, 0);
                    continue;
                }
                None if has_unreadable && empty < MAX_EMPTY_LINES => {
                    empty += 1;
                    continue;
                }
                None => break,
            };
            empty = 0;
            let value = extension.value_bytes();
            let Some(key) = extension.key_bytes().strip_prefix(b"GNU.sparse.") else {
                match extension.key_bytes() {
                    // The forms of Solaris and of star.
                    b"SUN.holesdata" => (is_sparse, problem) = (true, Some(Refused::Unknown)),
                    b"SCHILY.realsize" if number(value) != Some(stored) => {
                        (is_sparse, problem) = (true, Some(Refused::Unknown));
                    }
                    _ => {}
                }
                continue;
            };
            is_sparse = true;
            match key {
                b"name" => name = Some(String::from_utf8_lossy(value).into_owned()),
                b"size" | b"realsize" => size = number(value),
                b"major" => major = Some(value),
                b"minor" => minor = Some(value),
                b"numblocks" => count = Some(number(value)),
                // They come in pairs, and in this order.
                b"offset" if parts.start.is_none() => parts.add(number(value)),
                b"numbytes" if parts.start.is_some() => parts.add(number(value)),
                b"offset" | b"numbytes" => problem = Some(Refused::Damaged),
                b"map" => {
                    // Room for all at once. A list that grows stays in memory after it is freed.
                    let count = value.iter().filter(|b| **b == b',').count() / 2 + 1;
                    let room = Vec::with_capacity(count.min(MAX_PARTS as usize));
                    parts = Parts {
                        parts: room,
                        ..Parts::default()
                    };
                    value
                        .split(|b| *b == b',')
                        .for_each(|value| parts.add(number(value)));
                }
                _ => problem = Some(Refused::Unknown),
            }
        }
        if !is_sparse {
            if !made_up_name {
                return Ok(None);
            }
            problem = Some(Refused::NoDescription);
        }

        let map = if let Some(problem) = problem {
            Err(problem)
        } else {
            match (major, minor) {
                (Some(b"1"), Some(b"0")) => Ok(Map::BeforeData),
                (None, None) | (Some(b"0"), Some(b"0" | b"1")) if count.is_some() => parts
                    .complete(count.flatten())
                    .map(Map::InHeader)
                    .ok_or(Refused::Damaged),
                _ => Err(Refused::Unknown),
            }
        };
        let map = if size.is_none() {
            map.and(Err(Refused::Damaged))
        } else {
            map
        };
        Ok(Some(Self { name, size, map }))
    }
}

/// The content of the file `name`, with zeros in its holes. An entry that ends too early is an
/// error, and so is a sparse file that cannot be read correctly.
pub(crate) fn content<'e, R: Read>(
    entry: &'e mut tar::Entry<'_, R>,
    sparse: Option<Sparse>,
    name: &str,
) -> Result<Box<dyn Read + 'e>, RustyRarError> {
    let mut stored = entry.size();
    let Some(Sparse { size, map, .. }) = sparse else {
        return Ok(Box::new(WholeEntry::new(entry, stored)));
    };
    let damaged = |what: &str| {
        RustyRarError::Damaged(format!(
            "TAR archive error: the sparse file '{name}': {what}"
        ))
    };
    let unsupported = |what: &str| {
        RustyRarError::UnsupportedFormat(format!("TAR with the sparse file '{name}': {what}"))
    };
    let map = map.map_err(|refused| match refused {
        Refused::Damaged => damaged("its description is damaged"),
        Refused::Unknown => unsupported("its form is not known"),
        Refused::NoDescription => unsupported("its description cannot be found"),
    })?;
    let parts = match map {
        Map::InHeader(parts) => parts,
        Map::BeforeData => read_map(entry, &mut stored)
            .map_err(reading_error)?
            .ok_or_else(|| damaged("the list of its parts is damaged"))?,
    };
    let size = size.unwrap_or(0);
    if !fits(&parts, size, stored) {
        return Err(damaged("the list of its parts is damaged"));
    }
    Ok(Box::new(SparseContent {
        entry,
        parts: parts.into_iter(),
        position: 0,
        gap: 0,
        data: 0,
        size,
    }))
}

/// Whether the parts are in order and inside the file, and are exactly what is stored.
fn fits(parts: &[Part], size: u64, stored: u64) -> bool {
    let mut position = 0;
    let mut total = 0u64;
    for (start, len) in parts {
        match start.checked_add(*len) {
            Some(end) if *start >= position && end <= size => position = end,
            _ => return false,
        }
        // Cannot overflow, as the parts do not overlap.
        total += len;
    }
    total == stored
}

/// Read a map of the form 1.0: the number of parts, then the two numbers of each, one per line and
/// filled up to a whole block. `stored` is reduced by what was read. `None` if it is damaged.
fn read_map(entry: &mut impl Read, stored: &mut u64) -> io::Result<Option<Vec<Part>>> {
    let mut block = [0; BLOCK];
    let mut line = Vec::new();
    let mut count = None;
    let mut start = None;
    // Grows with what is read, not with what the count says.
    let mut parts = Vec::new();
    loop {
        let Some(left) = stored.checked_sub(BLOCK as u64) else {
            return Ok(None);
        };
        *stored = left;
        entry.read_exact(&mut block)?;
        for byte in block {
            if byte != b'\n' {
                line.push(byte);
                // The longest number has 20 digits.
                if line.len() > 20 {
                    return Ok(None);
                }
                continue;
            }
            let Some(value) = number(&line) else {
                return Ok(None);
            };
            line.clear();
            if count.is_none() {
                if value > MAX_PARTS {
                    return Ok(None);
                }
                count = Some(value);
            } else if let Some(start) = start.take() {
                parts.push((start, value));
            } else {
                start = Some(value);
            }
            if count == Some(parts.len() as u64) {
                return Ok(Some(parts));
            }
        }
    }
}

struct SparseContent<'e, 'a, R: Read> {
    /// At the start of the first part.
    entry: &'e mut tar::Entry<'a, R>,
    parts: vec::IntoIter<Part>,
    /// The end of the current part.
    position: u64,
    /// Zeros before the current part, and then its data, that are still to come.
    gap: u64,
    data: u64,
    size: u64,
}

impl<R: Read> Read for SparseContent<'_, '_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let room = buf.len();
        let up_to = |left: u64| usize::try_from(left).unwrap_or(usize::MAX).min(room);
        if buf.is_empty() {
            return Ok(0);
        }
        while self.gap == 0 && self.data == 0 {
            // After the last part, the rest is a hole.
            let next = self.parts.next();
            if next.is_none() && self.position == self.size {
                return Ok(0);
            }
            let (start, len) = next.unwrap_or((self.size, 0));
            self.gap = start - self.position;
            self.data = len;
            self.position = start + len;
        }
        if self.gap > 0 {
            let count = up_to(self.gap);
            buf[..count].fill(0);
            self.gap -= count as u64;
            return Ok(count);
        }
        let count = self.entry.read(&mut buf[..up_to(self.data)])?;
        if count == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        self.data -= count as u64;
        Ok(count)
    }
}
