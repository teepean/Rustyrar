//! Goes through the entries of a TAR, with limits for what is kept of them.
//!
//! The `tar` crate reads a long name or a PAX header into memory, however long it is, and a
//! compressed archive of a few KB can have one of many GB. So the headers are looked at on their way
//! to the crate, and one that is too long is refused before its content is read.
//!
//! The crate also reads the old form of sparse files, but it takes the parts from the front of a
//! list, one by one, so 300,000 of them take half a minute within one call. So it never sees that
//! form: the list of parts is read here, and the crate gets the header of a plain file with what is
//! stored. `tar_sparse` puts the holes in, as for the newer forms.
//!
//! A long PAX header is read here too, into one buffer that is used again, and the crate gets it
//! without the long attributes that nothing reads. `tar` of macOS stores a resource fork there, twice.

use std::cell::RefCell;
use std::io::{self, Read};
use std::rc::Rc;

use tar::{Archive, Entry, EntryType, GnuExtSparseHeader, GnuSparseHeader, Header};

use crate::RustyRarError;
use crate::formats::tar_sparse::{self, Part, Sparse};
use crate::formats::{MAX_NAME, Names, reading_error};
use crate::model::ArchiveFormat;

const BLOCK: u64 = 512;
/// A PAX header can also have the attributes of a file and a list of the parts that are not holes.
/// This is enough for as many as `tar_sparse` accepts. It is the limit for what is read from a
/// header: the crate and `tar_sparse` read that into memory.
const MAX_PAX: u64 = 32 << 20;
/// How long a PAX header may be as it is stored, with attributes that are left out. It is in memory
/// once. Enough for a resource fork of 50 MB, as `tar` of macOS stores it.
const MAX_STORED_PAX: u64 = 128 << 20;
/// How many parts a block has that goes on with the list of an old sparse file.
const PARTS_IN_BLOCK: u64 = 21;
/// A header or list of parts that is longer than this is long. What is read into memory in pieces
/// stays there after it is freed if it has 4 MB or more: macOS keeps 64 of each size.
const LONG: u64 = 2 << 20;
/// How much all long headers and lists of one run may have, counted as the crate gets them. So they
/// take about as much memory, where 40 headers of 31 MB took 1.3 GB. Enough for some million parts
/// of sparse files in the forms that have their lists in a header; short ones do not count.
const MAX_LONG: u64 = 128 << 20;

/// Finds the headers in what the crate reads.
#[derive(Default)]
struct Headers {
    /// How much the crate has read so far. It does not get the lists of old sparse files.
    position: u64,
    /// Where the next header starts. `None` while an entry is read.
    next: Option<u64>,
    /// What there is of the block at `position`: a header, or more of the list of a sparse file.
    block: Vec<u8>,
    /// A block that the crate has not read completely yet, and how much it has.
    ready: Vec<u8>,
    taken: usize,
    /// An old sparse file whose list goes on in the next block.
    listing: Option<OldSparse>,
    /// The old sparse file whose header the crate got last.
    listed: Option<OldSparse>,
    /// How much of `MAX_LONG` is used.
    long: u64,
    /// The header block of a long PAX header whose content is read into `content`, and its size.
    attributes: Option<(Vec<u8>, u64)>,
    /// Used again for each of them, so that it is one piece of memory.
    content: Vec<u8>,
    /// The file ended where a header could start, without a block of zeros before.
    no_end_mark: bool,
}

/// A sparse file of the old form.
struct OldSparse {
    /// The header for the crate.
    header: Vec<u8>,
    /// How large the file is with its holes.
    size: u64,
    /// `None` if the list is damaged.
    parts: Option<Vec<Part>>,
    /// How many blocks the list had after the header.
    blocks: u64,
    /// Where the last part ends, and how much is stored of all parts so far.
    end: u64,
    stored: u64,
}

impl OldSparse {
    /// Take the parts of a block of the list. The crate refuses the same lists: parts that are not
    /// in order, and a part that follows one that does not fill its last block.
    fn add(&mut self, parts: &[GnuSparseHeader]) -> Result<(), RustyRarError> {
        for part in parts.iter().filter(|part| !part.is_empty()) {
            let Some(list) = &mut self.parts else {
                return Ok(());
            };
            if list.len() as u64 >= tar_sparse::MAX_PARTS {
                return Err(too_many_parts());
            }
            let end = match (part.offset(), part.length()) {
                (Ok(start), Ok(len))
                    if start >= self.end && (len == 0 || self.stored.is_multiple_of(BLOCK)) =>
                {
                    list.push((start, len));
                    start.checked_add(len).zip(self.stored.checked_add(len))
                }
                _ => None,
            };
            match end {
                Some((end, stored)) => (self.end, self.stored) = (end, stored),
                None => self.parts = None,
            }
        }
        Ok(())
    }
}

fn too_many_parts() -> RustyRarError {
    let most = tar_sparse::MAX_PARTS;
    RustyRarError::UnsupportedFormat(format!("TAR with a sparse file of more than {most} parts"))
}

impl Headers {
    /// How many bytes at `position` the crate may get without a look at them.
    fn plain(&self, wanted: usize) -> Option<usize> {
        match self.next {
            _ if self.listing.is_some() || self.attributes.is_some() => None,
            Some(next) if next == self.position => None,
            // Up to the next header.
            Some(next) if next > self.position => Some(
                usize::try_from(next - self.position)
                    .unwrap_or(usize::MAX)
                    .min(wanted),
            ),
            _ => Some(wanted),
        }
    }

    /// What is read next without the crate, and how much of it: a block, or the content of a long
    /// header.
    fn wanted(&mut self) -> (&mut Vec<u8>, usize) {
        match &self.attributes {
            Some((_, size)) => (&mut self.content, size.next_multiple_of(BLOCK) as usize),
            None => (&mut self.block, BLOCK as usize),
        }
    }

    /// Look at what `wanted` asked for, which is complete, or shorter if the file ends in it.
    fn check(&mut self) -> Result<(), RustyRarError> {
        if let Some((header, size)) = self.attributes.take() {
            let content = std::mem::take(&mut self.content);
            let result = self.shorten(header, &content, size as usize);
            // The room is kept.
            self.content = content;
            self.content.clear();
            return result;
        }
        let block = std::mem::take(&mut self.block);
        if (block.len() as u64) < BLOCK {
            // The crate tells what is wrong with that.
            (self.next, self.listing) = (None, None);
            self.give(block);
            return Ok(());
        }
        if let Some(mut sparse) = self.listing.take() {
            let mut more = GnuExtSparseHeader::new();
            more.as_mut_bytes().copy_from_slice(&block);
            sparse.blocks += 1;
            // Blocks without parts would go on forever.
            if sparse.blocks > tar_sparse::MAX_PARTS / PARTS_IN_BLOCK + 1 {
                return Err(too_many_parts());
            }
            sparse.add(more.sparse())?;
            return self.listed(sparse, more.is_extended());
        }
        self.next = self.after(self.position, &block)?;
        let header = Header::from_byte_slice(&block);
        // The crate refuses a header with a wrong checksum, and takes one of another form for a file.
        let sum: u32 = block
            .iter()
            .enumerate()
            .map(|(at, byte)| match at {
                148..156 => u32::from(b' '),
                _ => u32::from(*byte),
            })
            .sum();
        let is_right = header.cksum().is_ok_and(|stated| stated == sum);
        let is_known = header.as_gnu().is_some() || header.as_ustar().is_some();
        let size = header.entry_size().unwrap_or(0);
        if header.entry_type() == EntryType::XHeader && size > LONG && is_right && is_known {
            (self.next, self.attributes) = (None, Some((block, size)));
            return Ok(());
        }
        let gnu = header
            .as_gnu()
            .filter(|_| header.entry_type().is_gnu_sparse() && is_right);
        let Some(gnu) = gnu else {
            self.give(block);
            return Ok(());
        };
        let mut plain = header.clone();
        plain.set_entry_type(EntryType::Regular);
        plain.set_cksum();
        let size = gnu.real_size().ok();
        let mut sparse = OldSparse {
            header: plain.as_bytes().to_vec(),
            size: size.unwrap_or(0),
            parts: size.map(|_| Vec::new()),
            blocks: 0,
            end: 0,
            stored: 0,
        };
        sparse.add(&gnu.sparse)?;
        self.listed(sparse, gnu.is_extended())
    }

    /// A block of the list of this sparse file was read. `more` tells whether another one follows.
    fn listed(&mut self, mut sparse: OldSparse, more: bool) -> Result<(), RustyRarError> {
        if more {
            self.listing = Some(sparse);
        } else {
            let parts = sparse.parts.as_ref().map_or(0, Vec::len);
            self.count_long((parts * size_of::<Part>()) as u64)?;
            self.give(std::mem::take(&mut sparse.header));
            self.listed = Some(sparse);
        }
        Ok(())
    }

    /// Count a header or list of this size before it is read, or kept.
    fn count_long(&mut self, size: u64) -> Result<(), RustyRarError> {
        if size > LONG {
            self.long = self.long.saturating_add(size);
        }
        if self.long > MAX_LONG {
            let text = format!(
                "TAR whose long headers and lists of sparse files have more than {} MB together",
                MAX_LONG >> 20
            );
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        Ok(())
    }

    /// The crate gets this next.
    fn give(&mut self, block: Vec<u8>) {
        (self.ready, self.taken) = (block, 0);
    }

    /// Look at the header at `start`. Returns where the next one is that belongs to the same entry.
    fn after(&mut self, start: u64, block: &[u8]) -> Result<Option<u64>, RustyRarError> {
        let content = start + BLOCK;
        let header = Header::from_byte_slice(block);
        let kind = header.entry_type();
        let is_name = matches!(kind, EntryType::GNULongName | EntryType::GNULongLink);
        let is_pax = matches!(kind, EntryType::XHeader | EntryType::XGlobalHeader);
        // Zeros are the end. If something is wrong with the size, the crate finds it too.
        let size = header
            .entry_size()
            .ok()
            .filter(|_| block.iter().any(|byte| *byte != 0));
        let Some(size) = size.filter(|_| is_name || is_pax) else {
            return Ok(None);
        };
        // A name has a zero at its end, and can be filled up with more.
        if is_name && size > MAX_NAME as u64 + BLOCK {
            return Err(Names::too_long(ArchiveFormat::Tar));
        }
        // One for the whole archive is an entry for the crate, and its content is skipped.
        let most = if kind == EntryType::XHeader {
            MAX_STORED_PAX
        } else {
            MAX_PAX
        };
        if size > most {
            return Err(too_large(size));
        }
        Ok(Some(content + size.next_multiple_of(BLOCK)))
    }

    /// A long PAX header was read, with `size` bytes of `content` and what fills up its last block.
    /// The crate gets it without the long attributes that nothing reads.
    fn shorten(
        &mut self,
        header: Vec<u8>,
        content: &[u8],
        size: usize,
    ) -> Result<(), RustyRarError> {
        let Some(stored) = content
            .get(..size)
            .filter(|_| (content.len() as u64).is_multiple_of(BLOCK))
        else {
            // The file ends in it. The crate tells what is wrong with that.
            self.next = None;
            self.give([&header[..], content].concat());
            return Ok(());
        };
        let kept = kept_records(stored);
        let len = kept.iter().map(|(start, end)| (end - start) as u64).sum();
        if len > MAX_PAX {
            return Err(too_large(len));
        }
        self.count_long(len)?;
        let mut shorter = Header::from_byte_slice(&header).clone();
        shorter.set_size(len);
        shorter.set_cksum();
        let whole = BLOCK + len.next_multiple_of(BLOCK);
        let mut ready = Vec::with_capacity(whole as usize);
        ready.extend(shorter.as_bytes());
        kept.iter()
            .for_each(|(start, end)| ready.extend(&stored[*start..*end]));
        ready.resize(whole as usize, 0);
        self.next = Some(self.position + whole);
        self.give(ready);
        Ok(())
    }

    /// The crate has returned an entry with `size` bytes of data, which start here. Returns how it
    /// is stored if it is an old sparse file.
    fn entry(&mut self, size: u64) -> Option<OldSparse> {
        self.next = size
            .checked_next_multiple_of(BLOCK)
            .and_then(|len| self.position.checked_add(len));
        self.listed.take()
    }
}

/// The records of a PAX header that the crate gets: where each one starts and ends. Each is its
/// length in digits, a space, a name, `=`, a value and a line end. One with a value of more than
/// 64 KB is left out, if it is not a path or about a sparse file: nothing reads the other ones, and
/// no path may be that long. If the header has another form, all of it is kept.
fn kept_records(stored: &[u8]) -> Vec<(usize, usize)> {
    let mut kept: Vec<(usize, usize)> = Vec::new();
    let mut at = 0;
    while at < stored.len() {
        let rest = &stored[at..];
        let digits = rest
            .iter()
            .take(20)
            .take_while(|byte| byte.is_ascii_digit())
            .count();
        let len = std::str::from_utf8(&rest[..digits])
            .ok()
            .and_then(|len| len.parse::<usize>().ok());
        let record = len
            .and_then(|len| rest.get(digits..len))
            .and_then(|record| record.strip_prefix(b" "));
        let record = record.and_then(|record| record.strip_suffix(b"\n"));
        let pair = record.and_then(|record| {
            let split = record.iter().position(|byte| *byte == b'=')?;
            Some((&record[..split], record.len() - split - 1))
        });
        let (Some(len), Some((name, value_len))) = (len, pair) else {
            return vec![(0, stored.len())];
        };
        let is_read = matches!(name, b"path" | b"linkpath") || name.starts_with(b"GNU.sparse.");
        if is_read || value_len <= MAX_NAME {
            // Next to the one before, they are one piece.
            match kept.last_mut() {
                Some((_, end)) if *end == at => *end = at + len,
                _ => kept.push((at, at + len)),
            }
        }
        at += len;
    }
    kept
}

fn too_large(size: u64) -> RustyRarError {
    RustyRarError::UnsupportedFormat(format!("TAR with a header of {} MB or more", size >> 20))
}

/// What the crate reads from.
pub(crate) struct Checked<R> {
    inner: R,
    headers: Rc<RefCell<Headers>>,
}

impl<R: Read> Read for Checked<R> {
    /// An error of `inner` loses nothing: what was read of a block is kept for the next call.
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let headers = &mut *self.headers.borrow_mut();
        loop {
            if headers.taken < headers.ready.len() {
                let rest = &headers.ready[headers.taken..];
                let count = rest.len().min(buf.len());
                buf[..count].copy_from_slice(&rest[..count]);
                headers.taken += count;
                headers.position += count as u64;
                return Ok(count);
            }
            if let Some(count) = headers.plain(buf.len()) {
                let count = self.inner.read(&mut buf[..count])?;
                headers.position += count as u64;
                return Ok(count);
            }
            let is_block = headers.attributes.is_none();
            let (into, wanted) = headers.wanted();
            if into.capacity() < wanted {
                // Room for all of it at once, and more than twice of what there was. What grows
                // in small steps stays in memory after it is freed.
                *into = Vec::with_capacity(wanted.max(2 * into.capacity()));
            }
            let left = (wanted - into.len()) as u64;
            (&mut self.inner).take(left).read_to_end(into)?;
            let ends = is_block && into.is_empty();
            headers.no_end_mark |= ends && headers.next == Some(headers.position);
            headers.check().map_err(io::Error::other)?;
            if ends || buf.is_empty() {
                return Ok(0);
            }
        }
    }
}

pub(crate) struct TarReader<R: Read> {
    archive: Archive<Checked<R>>,
    headers: Rc<RefCell<Headers>>,
}

impl<R: Read> TarReader<R> {
    pub fn new(inner: R) -> Self {
        let headers = Rc::new(RefCell::new(Headers {
            next: Some(0),
            ..Headers::default()
        }));
        Self {
            archive: Archive::new(Checked {
                inner,
                headers: headers.clone(),
            }),
            headers,
        }
    }

    /// Call it only once. `keeps_names` tells whether the caller keeps the names of all entries,
    /// which then have a limit.
    pub fn entries(&mut self, keeps_names: bool) -> Result<TarEntries<'_, R>, RustyRarError> {
        Ok(TarEntries {
            entries: self.archive.entries()?,
            headers: self.headers.clone(),
            names: Names::new(ArchiveFormat::Tar, keeps_names),
        })
    }

    /// Whether the archive has ended without an end mark. Call after the last entry.
    pub fn has_no_end_mark(&self) -> bool {
        self.headers.borrow().no_end_mark
    }

    /// What follows the end mark.
    pub fn into_rest(self) -> Checked<R> {
        self.archive.into_inner()
    }
}

pub(crate) struct TarEntries<'a, R: Read> {
    entries: tar::Entries<'a, Checked<R>>,
    headers: Rc<RefCell<Headers>>,
    names: Names,
}

pub(crate) struct TarEntry<'a, R: Read> {
    pub entry: Entry<'a, Checked<R>>,
    /// As it is in the archive, so it can be unsafe.
    pub path: String,
    /// How a file with holes is stored.
    pub sparse: Option<Sparse>,
}

impl<'a, R: Read> TarEntries<'a, R> {
    /// The next entry, without those for the whole archive or for the folder that was packed.
    pub fn next(&mut self) -> Result<Option<TarEntry<'a, R>>, RustyRarError> {
        loop {
            let Some(entry) = self.entries.next() else {
                return Ok(None);
            };
            let mut entry = entry.map_err(reading_error)?;
            let old = self.headers.borrow_mut().entry(entry.size());
            // Metadata, not a file.
            if entry.header().entry_type().is_pax_global_extensions() {
                continue;
            }
            let (path, sparse) = name_of(&mut entry, old)?;
            self.names.add(path.len())?;
            let kind = entry.header().entry_type();
            if kind.is_symlink() || kind.is_hard_link() {
                self.names
                    .add(entry.link_name_bytes().map_or(0, |target| target.len()))?;
            }
            if !matches!(path.as_str(), "" | "." | "./") {
                return Ok(Some(TarEntry {
                    entry,
                    path,
                    sparse,
                }));
            }
        }
    }
}

/// The name of an entry. For a file, also how it is stored if it has holes.
fn name_of<R: Read>(
    entry: &mut Entry<'_, R>,
    old: Option<OldSparse>,
) -> Result<(String, Option<Sparse>), RustyRarError> {
    let kind = entry.header().entry_type();
    let is_file = !(kind.is_dir()
        || kind.is_symlink()
        || kind.is_hard_link()
        || kind.is_character_special()
        || kind.is_block_special()
        || kind.is_fifo());
    let mut sparse = if is_file {
        Sparse::of(entry).map_err(reading_error)?
    } else {
        None
    };
    if let Some(old) = old {
        // Both forms for one file have no meaning.
        sparse = Some(Sparse::old(
            old.size,
            old.parts.filter(|_| sparse.is_none()),
        ));
    }
    let name = match sparse.as_mut().and_then(|sparse| sparse.name.take()) {
        Some(name) => name,
        None => entry
            .path()
            .map_err(reading_error)?
            .to_string_lossy()
            .into_owned(),
    };
    Ok((name, sparse))
}
