//! Goes through the entries of a TAR, with limits for what is kept of them.
//!
//! The `tar` crate reads a long name or a PAX header into memory, however long it is, and a
//! compressed archive of a few KB can have one of many GB. So the headers are looked at on their way
//! to the crate, and one that is too long is refused before its content is read.

use std::cell::RefCell;
use std::io::{self, Read};
use std::rc::Rc;

use tar::{Archive, Entry, EntryType, Header};

use crate::RustyRarError;
use crate::formats::tar_sparse::Sparse;
use crate::formats::{MAX_NAME, Names, reading_error};
use crate::model::ArchiveFormat;

const BLOCK: u64 = 512;
/// A PAX header can also have the attributes of a file and a list of the parts that are not holes.
/// This is enough for as many as `tar_sparse` accepts.
const MAX_PAX: u64 = 32 << 20;

/// Finds the headers in what the crate reads.
#[derive(Default)]
struct Headers {
    /// How much was read so far.
    position: u64,
    /// Where the next header starts. `None` while an entry is read.
    next: Option<u64>,
    /// What there is of that header.
    block: Vec<u8>,
    /// Up to where the crate may read before it returns this entry. The old form of sparse files has
    /// any number of blocks here.
    limit: Option<u64>,
}

impl Headers {
    fn check(&mut self, mut data: &[u8]) -> Result<(), RustyRarError> {
        let end = self.position + data.len() as u64;
        while let Some(start) = self.next {
            let wanted = start.saturating_add(self.block.len() as u64);
            if wanted >= end {
                break;
            }
            data = &data[(wanted - self.position) as usize..];
            let (part, rest) = data.split_at(data.len().min(BLOCK as usize - self.block.len()));
            self.block.extend(part);
            (data, self.position) = (rest, wanted + part.len() as u64);
            if self.block.len() as u64 == BLOCK {
                self.next = self.after(start)?;
                self.block.clear();
            }
        }
        self.position = end;
        if self.limit.is_some_and(|limit| end > limit) {
            return Err(too_large(MAX_PAX));
        }
        Ok(())
    }

    /// Look at the header at `start`. Returns where the next one is that belongs to the same entry.
    fn after(&mut self, start: u64) -> Result<Option<u64>, RustyRarError> {
        let content = start + BLOCK;
        let header = Header::from_byte_slice(&self.block);
        let kind = header.entry_type();
        let is_name = matches!(kind, EntryType::GNULongName | EntryType::GNULongLink);
        let is_pax = matches!(kind, EntryType::XHeader | EntryType::XGlobalHeader);
        // Zeros are the end. If something is wrong with the size, the crate finds it too.
        let size = header.entry_size().ok().filter(|_| self.block.iter().any(|byte| *byte != 0));
        self.limit = kind.is_gnu_sparse().then_some(content + MAX_PAX);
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
        Ok(Some(content + size.next_multiple_of(BLOCK)))
    }

    /// The crate has returned an entry with `size` bytes of data, which start here.
    fn entry(&mut self, size: u64) {
        self.next = size.checked_next_multiple_of(BLOCK).and_then(|len| self.position.checked_add(len));
        self.block.clear();
        self.limit = None;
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
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let count = self.inner.read(buf)?;
        self.headers.borrow_mut().check(&buf[..count]).map_err(io::Error::other)?;
        Ok(count)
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

    /// Call it only once.
    pub fn entries(&mut self) -> Result<TarEntries<'_, R>, RustyRarError> {
        Ok(TarEntries {
            entries: self.archive.entries()?,
            headers: self.headers.clone(),
            names: Names::new(ArchiveFormat::Tar),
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
            let size = stored_size(&mut entry).map_err(reading_error)?;
            self.headers.borrow_mut().entry(size);
            // Metadata, not a file.
            if entry.header().entry_type().is_pax_global_extensions() {
                continue;
            }
            let (path, sparse) = name_of(&mut entry)?;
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

/// How much data an entry has in the archive. For the old form of sparse files, the crate only
/// tells the size with the holes.
fn stored_size<R: Read>(entry: &mut Entry<'_, R>) -> io::Result<u64> {
    if !entry.header().entry_type().is_gnu_sparse() {
        return Ok(entry.size());
    }
    // As the crate looks for it.
    let extensions = entry.pax_extensions()?.into_iter().flatten().map_while(Result::ok);
    let mut sizes = extensions.filter(|extension| extension.key_bytes() == b"size");
    let size = sizes.next().and_then(|extension| extension.value().ok()?.parse().ok());
    size.map_or_else(|| entry.header().entry_size(), Ok)
}

/// The name of an entry. For a file, also how it is stored if it has holes.
fn name_of<R: Read>(
    entry: &mut Entry<'_, R>,
) -> Result<(String, Option<Sparse>), RustyRarError> {
    let kind = entry.header().entry_type();
    let is_file = !(kind.is_dir()
        || kind.is_symlink()
        || kind.is_hard_link()
        || kind.is_character_special()
        || kind.is_block_special()
        || kind.is_fifo());
    let mut sparse = if is_file { Sparse::of(entry).map_err(reading_error)? } else { None };
    let name = match sparse.as_mut().and_then(|sparse| sparse.name.take()) {
        Some(name) => name,
        None => entry.path().map_err(reading_error)?.to_string_lossy().into_owned(),
    };
    Ok((name, sparse))
}
