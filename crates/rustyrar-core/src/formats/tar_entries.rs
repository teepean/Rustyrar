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
/// This is enough for as many as `tar_sparse` accepts.
const MAX_PAX: u64 = 32 << 20;
/// How many parts a block has that goes on with the list of an old sparse file.
const PARTS_IN_BLOCK: u64 = 21;
/// A header or list of parts that is longer than this is long. What is read into memory in pieces
/// stays there after it is freed if it has 4 MB or more: macOS keeps 64 of each size.
const LONG: u64 = 2 << 20;
/// How much all long headers and lists of one run may have. So they take about as much memory, where
/// 40 headers of 31 MB took 1.3 GB. Enough for some million parts of sparse files in the forms that
/// have their lists in a header; short ones do not count.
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
            let Some(list) = &mut self.parts else { return Ok(()) };
            if list.len() as u64 >= tar_sparse::MAX_PARTS {
                return Err(too_many_parts());
            }
            let end = match (part.offset(), part.length()) {
                (Ok(start), Ok(len)) if start >= self.end && (len == 0 || self.stored % BLOCK == 0) => {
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
            _ if self.listing.is_some() => None,
            Some(next) if next == self.position => None,
            // Up to the next header.
            Some(next) if next > self.position => {
                Some(usize::try_from(next - self.position).unwrap_or(usize::MAX).min(wanted))
            }
            _ => Some(wanted),
        }
    }

    /// Look at `block`, which is complete, or shorter if the file ends in it.
    fn check(&mut self) -> Result<(), RustyRarError> {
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
        // The crate refuses any other header of this kind, or one with a wrong checksum.
        let sum: u32 = block.iter().enumerate().map(|(at, byte)| match at {
            148..156 => u32::from(b' '),
            _ => u32::from(*byte),
        }).sum();
        let gnu = header.as_gnu().filter(|_| {
            header.entry_type().is_gnu_sparse() && header.cksum().is_ok_and(|stated| stated == sum)
        });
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
        let size = header.entry_size().ok().filter(|_| block.iter().any(|byte| *byte != 0));
        let Some(size) = size.filter(|_| is_name || is_pax) else {
            return Ok(None);
        };
        // A name has a zero at its end, and can be filled up with more.
        if is_name && size > MAX_NAME as u64 + BLOCK {
            return Err(Names::too_long(ArchiveFormat::Tar));
        }
        if size > MAX_PAX {
            return Err(too_large(size));
        }
        // One for the whole archive is an entry for the crate, and its content is skipped.
        if kind == EntryType::XHeader {
            self.count_long(size)?;
        }
        Ok(Some(content + size.next_multiple_of(BLOCK)))
    }

    /// The crate has returned an entry with `size` bytes of data, which start here. Returns how it
    /// is stored if it is an old sparse file.
    fn entry(&mut self, size: u64) -> Option<OldSparse> {
        self.next = size.checked_next_multiple_of(BLOCK).and_then(|len| self.position.checked_add(len));
        self.listed.take()
    }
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
            let mut part = [0; BLOCK as usize];
            while (headers.block.len() as u64) < BLOCK {
                let count = self.inner.read(&mut part[..BLOCK as usize - headers.block.len()])?;
                if count == 0 {
                    break;
                }
                headers.block.extend(&part[..count]);
            }
            let ends = headers.block.is_empty();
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
        let headers = Rc::new(RefCell::new(Headers { next: Some(0), ..Headers::default() }));
        Self { archive: Archive::new(Checked { inner, headers: headers.clone() }), headers }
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
            let Some(entry) = self.entries.next() else { return Ok(None) };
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
                self.names.add(entry.link_name_bytes().map_or(0, |target| target.len()))?;
            }
            if !matches!(path.as_str(), "" | "." | "./") {
                return Ok(Some(TarEntry { entry, path, sparse }));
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
    let mut sparse = if is_file { Sparse::of(entry).map_err(reading_error)? } else { None };
    if let Some(old) = old {
        // Both forms for one file have no meaning.
        sparse = Some(Sparse::old(old.size, old.parts.filter(|_| sparse.is_none())));
    }
    let name = match sparse.as_mut().and_then(|sparse| sparse.name.take()) {
        Some(name) => name,
        None => entry.path().map_err(reading_error)?.to_string_lossy().into_owned(),
    };
    Ok((name, sparse))
}
