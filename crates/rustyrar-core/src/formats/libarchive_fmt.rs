//! Reads BZ2, XZ, TAR.BZ2, TAR.XZ, ISO, CAB and LHA with the libarchive that comes with macOS.
//!
//! Each archive enables exactly one format and at most one filter. Nothing is guessed, because
//! libarchive would remove as many layers of compression as it finds, and its complete list of
//! filters can start other programs.
//!
//! A compressed TAR uses two archives: one decompresses, and the other reads the TAR from it. So
//! the compressed data can be read to its end after the TAR, where its last checksum is.
//!
//! # Names
//!
//! libarchive converts names to the character set of the C locale. The locale of the process is
//! left alone: only the current thread uses UTF-8, and only during a call. Then marked names
//! (UTF-8, UTF-16, or a code page in LHA) arrive as UTF-8, and all others as the bytes of the
//! archive. Bytes that are not valid UTF-8 are read as Windows-1252. That gives every byte its own
//! character, so no name is lost and no two become the same. Which encoding was meant cannot be
//! known, so these names are reported.

use std::any::Any;
use std::collections::HashMap;
use std::ffi::{CStr, c_char, c_int, c_void};
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::path::Path;
use std::ptr;
use std::sync::{Once, OnceLock};
use std::time::{Duration, SystemTime};

use crate::RustyRarError;
use crate::extract_out::{EntryMeta, Extractor};
use crate::formats::sevenz_plan::physical_memory;
use crate::formats::{
    Cancellable, Ending, Listed, Names, archive_note, cab_table, format_unix_timestamp, from_io,
    iso_table::{self, RockRidge},
    make_entry, matches_selection, name_without_ending, reading_error, xz_index,
};
use crate::model::{
    ArchiveFormat, ArchiveListing, LinkKind, PreviewContent, SkippedEntry, TestSummary,
};
use crate::preview::{build_preview, max_preview_bytes_for_entry};
use crate::progress::{CancelToken, ProgressTracker, TrackedWriter};
use crate::security::normalize_archive_entry_path;
use crate::volume::{VolumeKind, VolumeSet, resolve_volume_set};

/// The parts of `archive.h` and `archive_entry.h` that are used here. The SDK has the library but
/// not its headers. The declarations are the same in 3.5.3 (macOS 13) and 3.7.4 (macOS 27).
mod sys {
    use std::ffi::{c_char, c_int, c_long, c_void};

    #[repr(C)]
    pub struct Archive {
        _private: [u8; 0],
    }

    #[repr(C)]
    pub struct Entry {
        _private: [u8; 0],
    }

    pub const EOF: c_int = 1;
    pub const OK: c_int = 0;
    pub const WARN: c_int = -20;
    pub const FATAL: c_int = -30;

    pub const FILTER_BZIP2: c_int = 2;
    pub const FILTER_XZ: c_int = 6;

    pub const FORMAT_TAR: c_int = 0x30000;
    pub const FORMAT_ISO9660_ROCKRIDGE: c_int = 0x40001;
    pub const FORMAT_RAW: c_int = 0x90000;
    pub const FORMAT_LHA: c_int = 0xB0000;
    pub const FORMAT_CAB: c_int = 0xC0000;

    pub type ReadCallback =
        unsafe extern "C" fn(*mut Archive, *mut c_void, *mut *const c_void) -> isize;
    pub type SkipCallback = unsafe extern "C" fn(*mut Archive, *mut c_void, i64) -> i64;
    pub type SeekCallback = unsafe extern "C" fn(*mut Archive, *mut c_void, i64, c_int) -> i64;

    #[link(name = "archive")]
    unsafe extern "C" {
        #[cfg(test)]
        pub fn archive_version_string() -> *const c_char;
        pub fn archive_errno(a: *mut Archive) -> c_int;
        pub fn archive_error_string(a: *mut Archive) -> *const c_char;
        pub fn archive_format(a: *mut Archive) -> c_int;
        pub fn archive_format_name(a: *mut Archive) -> *const c_char;
        pub fn archive_filter_bytes(a: *mut Archive, n: c_int) -> i64;

        pub fn archive_read_new() -> *mut Archive;
        pub fn archive_read_free(a: *mut Archive) -> c_int;
        pub fn archive_read_support_format_iso9660(a: *mut Archive) -> c_int;
        pub fn archive_read_set_format(a: *mut Archive, code: c_int) -> c_int;
        pub fn archive_read_append_filter(a: *mut Archive, code: c_int) -> c_int;
        pub fn archive_read_set_format_option(
            a: *mut Archive,
            module: *const c_char,
            option: *const c_char,
            value: *const c_char,
        ) -> c_int;
        pub fn archive_read_set_read_callback(a: *mut Archive, f: ReadCallback) -> c_int;
        pub fn archive_read_set_skip_callback(a: *mut Archive, f: SkipCallback) -> c_int;
        pub fn archive_read_set_seek_callback(a: *mut Archive, f: SeekCallback) -> c_int;
        pub fn archive_read_set_callback_data(a: *mut Archive, data: *mut c_void) -> c_int;
        pub fn archive_read_open1(a: *mut Archive) -> c_int;
        pub fn archive_read_next_header(a: *mut Archive, entry: *mut *mut Entry) -> c_int;
        pub fn archive_read_data_block(
            a: *mut Archive,
            data: *mut *const c_void,
            size: *mut usize,
            offset: *mut i64,
        ) -> c_int;
        pub fn archive_read_data_skip(a: *mut Archive) -> c_int;

        pub fn archive_entry_pathname(e: *mut Entry) -> *const c_char;
        pub fn archive_entry_hardlink(e: *mut Entry) -> *const c_char;
        pub fn archive_entry_symlink(e: *mut Entry) -> *const c_char;
        pub fn archive_entry_filetype(e: *mut Entry) -> libc::mode_t;
        pub fn archive_entry_perm(e: *mut Entry) -> libc::mode_t;
        pub fn archive_entry_size(e: *mut Entry) -> i64;
        pub fn archive_entry_size_is_set(e: *mut Entry) -> c_int;
        pub fn archive_entry_mtime(e: *mut Entry) -> libc::time_t;
        pub fn archive_entry_mtime_nsec(e: *mut Entry) -> c_long;
        pub fn archive_entry_mtime_is_set(e: *mut Entry) -> c_int;
    }
}

const BUFFER_SIZE: usize = 128 * 1024;
/// The most that is read for one header of an ISO, CAB or LHA file. libarchive keeps what a header
/// claims to need in memory, without a limit of its own. For a TAR it has one.
pub(crate) const MAX_HEADER_BYTES: u64 = 256 * 1024 * 1024;

/// libarchive keeps all entries of an ISO in memory.
pub(crate) const MAX_ISO_ENTRIES: u64 = 2_000_000;

const GUESSED_NAME: &str = "the encoding of its name is unknown, so some characters may be wrong";
const UNREADABLE_NAME: &str = "its name cannot be read, so it got another one";
const UNREADABLE_OWNER: &str = "its owner or access list cannot be read";
const UDF_IGNORED: &str = "only the ISO 9660 part of this disc image was read; its UDF part may \
                           have more files, and macOS can open the whole image";
const ROCK_RIDGE_IGNORED: &str = "its Rock Ridge data is unusual, so it was not used; names can be \
                                  shorter, and links can be missing or empty";
/// How the content of a file starts that zisofs has compressed. Only Rock Ridge tells that it is, and
/// only then libarchive unpacks it.
const PACKED_START: [u8; 8] = [0x37, 0xe4, 0x53, 0x96, 0xc9, 0xdb, 0xd6, 0x07];
const PACKED_UNREADABLE: &str = "not extracted: it is compressed, and the Rock Ridge data of the \
                                 image that describes how is unusual";

fn is_stream(format: ArchiveFormat) -> bool {
    matches!(format, ArchiveFormat::Bz2 | ArchiveFormat::Xz)
}

fn is_tar(format: ArchiveFormat) -> bool {
    matches!(format, ArchiveFormat::TarBz2 | ArchiveFormat::TarXz)
}

fn damaged(format: ArchiveFormat, message: &str) -> RustyRarError {
    RustyRarError::Damaged(format!("{} archive error: {message}", format.label()))
}

/// A problem that has nothing to do with the archive.
fn internal_error(format: ArchiveFormat, message: &str) -> RustyRarError {
    RustyRarError::Other(format!("{} archive error: {message}", format.label()))
}

// ---- The locale ----

/// Makes this thread use UTF-8 until it is dropped.
struct Utf8Thread(libc::locale_t);

impl Utf8Thread {
    /// `None` if the system has no such locale.
    fn enter() -> Option<Self> {
        // Made once and kept. The address is stored as a number, because a pointer is not `Sync`.
        static UTF8: OnceLock<usize> = OnceLock::new();
        let locale = *UTF8.get_or_init(|| {
            let make = |name: &CStr| unsafe {
                libc::newlocale(libc::LC_CTYPE_MASK, name.as_ptr(), ptr::null_mut()) as usize
            };
            match make(c"UTF-8") {
                0 => make(c"en_US.UTF-8"),
                locale => locale,
            }
        });
        if locale == 0 {
            return None;
        }
        // Safe: the locale is valid and never freed.
        Some(Self(unsafe { libc::uselocale(locale as libc::locale_t) }))
    }
}

impl Drop for Utf8Thread {
    fn drop(&mut self) {
        // Safe: this is the locale that the thread had before.
        unsafe { libc::uselocale(self.0) };
    }
}

// ---- Input ----

/// Where libarchive gets its data from.
trait Input {
    /// 0 means the end.
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize>;

    /// Go forward by at most `count` bytes, and return by how many.
    fn skip(&mut self, _count: u64) -> io::Result<u64> {
        Ok(0)
    }

    /// `None` if this input cannot do it.
    fn seek(&mut self, _to: SeekFrom) -> io::Result<Option<u64>> {
        Ok(None)
    }

    /// Read what is left, so that all checksums are verified. Returns whether there is other data
    /// than zeros after the first `used` bytes.
    fn finish(&mut self, _used: u64) -> Result<bool, RustyRarError> {
        Ok(false)
    }
}

struct FileInput<'a> {
    file: File,
    position: u64,
    size: u64,
    /// Told about the position, if that is how the progress is measured.
    progress: Option<&'a ProgressTracker>,
    /// For XZ.
    dictionaries: Option<XzDictionaries>,
}

impl Input for FileInput<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let count = self.file.read(buf)?;
        self.position += count as u64;
        if let Some(dictionaries) = &mut self.dictionaries {
            dictionaries
                .check(&buf[..count])
                .map_err(io::Error::other)?;
        }
        if let Some(tracker) = self.progress {
            tracker.set_archive_position(self.position, self.size);
        }
        Ok(count)
    }

    fn skip(&mut self, count: u64) -> io::Result<u64> {
        // Not past the end, so that a file that is cut off is noticed.
        let count = count.min(self.size.saturating_sub(self.position));
        self.position = self.file.seek(SeekFrom::Start(self.position + count))?;
        Ok(count)
    }

    fn seek(&mut self, to: SeekFrom) -> io::Result<Option<u64>> {
        self.position = self.file.seek(to)?;
        Ok(Some(self.position))
    }
}

/// Finds the dictionary size of every block in an XZ file, while the file is read.
///
/// The decoder uses as much memory as the header of a block says, up to 4 GB for a file of a few
/// KB, and libarchive turns its limit off. So a size that is too large is refused here, before the
/// decoder sees it. Of the compressed data, only the lengths of its chunks are looked at.
struct XzDictionaries {
    limit: u64,
    /// Bytes to pass over before the next part.
    skip: u64,
    part: XzPart,
    /// The bytes of the current part so far, at most 1024.
    bytes: Vec<u8>,
    /// The size of the checksum after each block.
    check_len: u64,
    /// The length of the current block or index so far.
    len: u64,
}

enum XzPart {
    /// The header of a stream, or a zero between two streams.
    Stream,
    /// The header of a block, or the first byte of the index.
    Block,
    /// The header of an LZMA2 chunk.
    Chunk,
    /// The number of entries in the index.
    IndexLen,
    /// How many numbers are left in the index.
    Index(u64),
    /// The decoder will find the damage.
    Damaged,
}

impl XzDictionaries {
    fn new() -> Self {
        /// The largest dictionary that `xz` can use.
        const LARGEST: u64 = 1536 << 20;
        Self::with_limit(LARGEST.min(physical_memory() / 2))
    }

    fn with_limit(limit: u64) -> Self {
        Self {
            limit,
            skip: 0,
            part: XzPart::Stream,
            bytes: Vec::new(),
            check_len: 0,
            len: 0,
        }
    }

    /// Look at the next bytes of the file.
    fn check(&mut self, mut data: &[u8]) -> Result<(), RustyRarError> {
        while !data.is_empty() && !matches!(self.part, XzPart::Damaged) {
            if self.skip > 0 {
                let count = usize::try_from(self.skip)
                    .unwrap_or(usize::MAX)
                    .min(data.len());
                self.skip -= count as u64;
                data = &data[count..];
                continue;
            }
            self.bytes.push(data[0]);
            data = &data[1..];
            if let Some((skip, part)) = self.next_part()? {
                self.skip = skip;
                self.part = part;
                self.bytes.clear();
            }
        }
        Ok(())
    }

    /// What follows the current part, and how many bytes are between them. `None` until the
    /// current part is complete.
    fn next_part(&mut self) -> Result<Option<(u64, XzPart)>, RustyRarError> {
        const CHECK_LENS: [u64; 16] = [0, 4, 4, 4, 8, 8, 8, 16, 16, 16, 32, 32, 32, 64, 64, 64];
        let bytes = &self.bytes[..];
        let padding = |len: u64| len.next_multiple_of(4) - len;
        Ok(match self.part {
            XzPart::Stream if bytes[0] == 0 => Some((0, XzPart::Stream)),
            XzPart::Stream if bytes.len() < 12 => None,
            XzPart::Stream => {
                self.check_len = CHECK_LENS[usize::from(bytes[7] & 15)];
                Some((0, XzPart::Block))
            }
            XzPart::Block if bytes[0] == 0 => {
                self.len = 1;
                Some((0, XzPart::IndexLen))
            }
            XzPart::Block if bytes.len() < (usize::from(bytes[0]) + 1) * 4 => None,
            XzPart::Block => match xz_dictionary(bytes) {
                Some(size) if size > self.limit => {
                    return Err(RustyRarError::UnsupportedFormat(format!(
                        "XZ that needs {} MB of memory",
                        size >> 20
                    )));
                }
                Some(_) => {
                    self.len = 0;
                    Some((0, XzPart::Chunk))
                }
                None => Some((0, XzPart::Damaged)),
            },
            XzPart::Chunk => {
                let (head_len, size_at) = match bytes[0] {
                    0 => {
                        let skip = padding(self.len + 1) + self.check_len;
                        return Ok(Some((skip, XzPart::Block)));
                    }
                    1 | 2 => (3, 1),
                    0x80..0xc0 => (5, 3),
                    0xc0.. => (6, 3),
                    _ => return Ok(Some((0, XzPart::Damaged))),
                };
                if bytes.len() < head_len {
                    return Ok(None);
                }
                let size = u64::from(u16::from_be_bytes([bytes[size_at], bytes[size_at + 1]])) + 1;
                self.len += head_len as u64 + size;
                Some((size, XzPart::Chunk))
            }
            XzPart::IndexLen | XzPart::Index(_) => {
                if bytes[bytes.len() - 1] >= 0x80 {
                    return Ok((bytes.len() >= 9).then_some((0, XzPart::Damaged)));
                }
                self.len += bytes.len() as u64;
                let left = match self.part {
                    // Two for each block.
                    XzPart::IndexLen => xz_number(&mut &*bytes).unwrap_or(0) * 2,
                    XzPart::Index(left) => left - 1,
                    _ => 0,
                };
                match left {
                    // The checksum of the index and the end of the stream follow.
                    0 => Some((padding(self.len) + 4 + 12, XzPart::Stream)),
                    _ => Some((0, XzPart::Index(left))),
                }
            }
            XzPart::Damaged => None,
        })
    }
}

/// Take a number from the front of `bytes`. It has 7 bits in each byte, and at most 63.
pub(crate) fn xz_number(bytes: &mut &[u8]) -> Option<u64> {
    let mut number = 0;
    for shift in (0..63).step_by(7) {
        let byte = bytes.split_off_first()?;
        number |= u64::from(byte & 0x7f) << shift;
        if *byte < 0x80 {
            return Some(number);
        }
    }
    None
}

/// The size of the dictionary from the header of a block. `None` if the header is damaged.
fn xz_dictionary(header: &[u8]) -> Option<u64> {
    const LZMA2: u64 = 0x21;
    let flags = *header.get(1)?;
    let mut rest = header.get(2..)?;
    // The compressed and the uncompressed size.
    for flag in [0x40, 0x80] {
        if flags & flag != 0 {
            xz_number(&mut rest)?;
        }
    }
    for _ in 0..=(flags & 3) {
        let id = xz_number(&mut rest)?;
        let len = usize::try_from(xz_number(&mut rest)?).ok()?;
        let options = rest.split_off(..len)?;
        // It is always the last one.
        if id == LZMA2 {
            return match *options.first()? {
                40 => Some(u32::MAX.into()),
                size @ 0..40 => Some(u64::from(2 | (size & 1)) << (size / 2 + 11)),
                _ => None,
            };
        }
    }
    None
}

/// What the callbacks work with.
struct Source<'a> {
    input: Box<dyn Input + 'a>,
    cancel: &'a CancelToken,
    buffer: Vec<u8>,
    /// How much may still be read, during a call that needs a limit.
    budget: Option<u64>,
    /// Set by the first failure. After that, nothing is read any more.
    failed: bool,
    error: Option<RustyRarError>,
    panic: Option<Box<dyn Any + Send>>,
}

impl Source<'_> {
    /// Run a callback. An error or panic is kept for `Archive::call`, and libarchive gets
    /// `failure`.
    fn guard<T>(&mut self, failure: T, work: impl FnOnce(&mut Self) -> io::Result<T>) -> T {
        if self.failed {
            return failure;
        }
        match catch_unwind(AssertUnwindSafe(|| work(self))) {
            Ok(Ok(value)) => return value,
            Ok(Err(error)) => self.error = Some(reading_error(error)),
            Err(panic) => self.panic = Some(panic),
        }
        self.failed = true;
        failure
    }

    fn fill(&mut self) -> io::Result<usize> {
        self.cancel.check().map_err(io::Error::other)?;
        let count = loop {
            match self.input.read(&mut self.buffer) {
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                result => break result?,
            }
        };
        if let Some(budget) = &mut self.budget {
            *budget = budget
                .checked_sub(count as u64)
                .ok_or_else(|| io::Error::other("a header in the archive is too large"))?;
        }
        Ok(count)
    }
}

unsafe extern "C" fn read_callback(
    _archive: *mut sys::Archive,
    data: *mut c_void,
    out: *mut *const c_void,
) -> isize {
    // Safe: `data` is the source of this archive, and nothing else uses it during a call.
    let source = unsafe { &mut *data.cast::<Source<'_>>() };
    let count = source.guard(sys::FATAL as isize, |source| Ok(source.fill()? as isize));
    unsafe { *out = source.buffer.as_ptr().cast() };
    count
}

/// Returns 0 after an error. Then libarchive reads instead, and that reports it.
unsafe extern "C" fn skip_callback(
    _archive: *mut sys::Archive,
    data: *mut c_void,
    count: i64,
) -> i64 {
    // Safe: as above.
    let source = unsafe { &mut *data.cast::<Source<'_>>() };
    source.guard(0, |source| {
        source.cancel.check().map_err(io::Error::other)?;
        Ok(source.input.skip(u64::try_from(count).unwrap_or(0))? as i64)
    })
}

unsafe extern "C" fn seek_callback(
    _archive: *mut sys::Archive,
    data: *mut c_void,
    offset: i64,
    whence: c_int,
) -> i64 {
    // Safe: as above.
    let source = unsafe { &mut *data.cast::<Source<'_>>() };
    source.guard(sys::FATAL.into(), |source| {
        let to = match whence {
            libc::SEEK_SET => SeekFrom::Start(u64::try_from(offset).map_err(io::Error::other)?),
            libc::SEEK_CUR => SeekFrom::Current(offset),
            _ => SeekFrom::End(offset),
        };
        let position = source.input.seek(to)?;
        Ok(position.map_or(sys::FATAL.into(), |position| position as i64))
    })
}

// ---- One archive of the library ----

/// How an archive is read.
enum Mode {
    /// Remove one layer of compression.
    Decompress,
    /// Read the entries. `latin1` is for LHA, see `scan`. The option is what an ISO is read without.
    Entries {
        latin1: bool,
        iso_option: Option<&'static CStr>,
    },
}

/// Owns an archive of the library and its source. Both are freed when it is dropped.
struct Archive<'a> {
    raw: *mut sys::Archive,
    /// From `Box::into_raw`. Only used while no call into the library runs.
    source: *mut Source<'a>,
    format: ArchiveFormat,
    /// The data of the current entry that `read_data` has not returned yet.
    block: Block,
}

#[derive(Default)]
struct Block {
    /// Points into a buffer of the library, which is valid until the next call.
    data: Option<ptr::NonNull<u8>>,
    len: usize,
    /// Zeros that come before the data.
    gap: u64,
    /// The position in the entry after what was returned.
    position: u64,
    ended: bool,
}

impl Drop for Archive<'_> {
    fn drop(&mut self) {
        // Safe: both are valid and freed only here. The archive goes first, as it uses the source.
        unsafe {
            sys::archive_read_free(self.raw);
            drop(Box::from_raw(self.source));
        }
    }
}

impl<'a> Archive<'a> {
    fn open(
        input: Box<dyn Input + 'a>,
        format: ArchiveFormat,
        mode: Mode,
        cancel: &'a CancelToken,
    ) -> Result<Self, RustyRarError> {
        let raw = unsafe { sys::archive_read_new() };
        if raw.is_null() {
            return Err(internal_error(format, "out of memory"));
        }
        let source = Box::into_raw(Box::new(Source {
            input,
            cancel,
            buffer: vec![0; BUFFER_SIZE],
            budget: None,
            failed: false,
            error: None,
            panic: None,
        }));
        let mut archive = Self {
            raw,
            source,
            format,
            block: Block::default(),
        };
        // Safe: `raw` is a new archive, and the strings and `source` outlive it.
        archive.expect_ok(|raw| unsafe {
            let latin1 = matches!(mode, Mode::Entries { latin1: true, .. });
            let steps: &[&dyn Fn() -> c_int] = &[
                &|| match (&mode, format) {
                    (Mode::Decompress, _) => sys::archive_read_set_format(raw, sys::FORMAT_RAW),
                    (_, ArchiveFormat::Iso) => sys::archive_read_support_format_iso9660(raw),
                    (_, ArchiveFormat::Cab) => sys::archive_read_set_format(raw, sys::FORMAT_CAB),
                    (_, ArchiveFormat::Lha) => sys::archive_read_set_format(raw, sys::FORMAT_LHA),
                    _ => sys::archive_read_set_format(raw, sys::FORMAT_TAR),
                },
                &|| match (&mode, format) {
                    (Mode::Decompress, ArchiveFormat::Bz2 | ArchiveFormat::TarBz2) => {
                        sys::archive_read_append_filter(raw, sys::FILTER_BZIP2)
                    }
                    (Mode::Decompress, _) => sys::archive_read_append_filter(raw, sys::FILTER_XZ),
                    // Otherwise an entry `._x` would become a part of `x` and disappear.
                    _ if is_tar(format) => sys::archive_read_set_format_option(
                        raw,
                        c"tar".as_ptr(),
                        c"mac-ext".as_ptr(),
                        ptr::null(),
                    ),
                    // See `iso_table`.
                    (
                        Mode::Entries {
                            iso_option: Some(option),
                            ..
                        },
                        _,
                    ) => sys::archive_read_set_format_option(
                        raw,
                        c"iso9660".as_ptr(),
                        option.as_ptr(),
                        ptr::null(),
                    ),
                    _ if latin1 => sys::archive_read_set_format_option(
                        raw,
                        c"lha".as_ptr(),
                        c"hdrcharset".as_ptr(),
                        c"ISO-8859-1".as_ptr(),
                    ),
                    _ => sys::OK,
                },
                &|| sys::archive_read_set_read_callback(raw, read_callback),
                &|| sys::archive_read_set_skip_callback(raw, skip_callback),
                &|| match format {
                    ArchiveFormat::Iso => sys::archive_read_set_seek_callback(raw, seek_callback),
                    _ => sys::OK,
                },
                &|| sys::archive_read_set_callback_data(raw, source.cast()),
                &|| sys::archive_read_open1(raw),
            ];
            steps
                .iter()
                .map(|step| step())
                .find(|code| *code != sys::OK)
                .unwrap_or(sys::OK)
        })?;
        Ok(archive)
    }

    fn source(&mut self) -> &mut Source<'a> {
        // Safe: it is valid until `drop`, and `&mut self` means that no call is running.
        unsafe { &mut *self.source }
    }

    /// Call the library. An error or panic of a callback comes out here.
    fn call(&mut self, f: impl FnOnce(*mut sys::Archive) -> c_int) -> Result<c_int, RustyRarError> {
        let code = {
            let _locale = Utf8Thread::enter()
                .ok_or_else(|| internal_error(self.format, "the system has no UTF-8 locale"))?;
            f(self.raw)
        };
        let source = self.source();
        if let Some(panic) = source.panic.take() {
            resume_unwind(panic);
        }
        source.error.take().map_or(Ok(code), Err)
    }

    fn expect_ok(
        &mut self,
        f: impl FnOnce(*mut sys::Archive) -> c_int,
    ) -> Result<(), RustyRarError> {
        match self.call(f)? {
            sys::OK => Ok(()),
            _ => Err(self.error()),
        }
    }

    fn message(&self) -> String {
        // Safe: the string is copied before the next call.
        let message = unsafe { text(sys::archive_error_string(self.raw)) };
        let message = message.map_or("the archive is damaged".to_owned(), |m| {
            String::from_utf8_lossy(&m).into_owned()
        });
        // The library cannot fill in these placeholders, which some of its own texts have.
        ["%llu", "%lld", "%llx"]
            .iter()
            .fold(message, |text, raw| text.replace(raw, "?"))
    }

    /// The library gives a code only for a lack of memory. It has the same ones for damage and for
    /// what it does not support, so there the text has to tell.
    fn error(&self) -> RustyRarError {
        let (label, message) = (self.format.label(), self.message());
        // Safe: the archive is valid, and this only reads a number.
        if unsafe { sys::archive_errno(self.raw) } == libc::ENOMEM {
            let text = format!("{label} that needs more memory than is available");
            return RustyRarError::UnsupportedFormat(text);
        }
        // One attribute, or all of a file.
        let too_large = [
            "Rejecting pax extended attribute",
            "Special header too large",
        ];
        if too_large.iter().any(|start| message.starts_with(start)) {
            let what =
                "the archive contains a file with attributes that are too large for this format";
            return RustyRarError::UnsupportedFormat(format!("{label}: {what}"));
        }
        // The last one is for a filter or option of XZ. Its header has a checksum, which was right.
        let starts = [
            "Unsupported ",
            "Unrecognized GNU sparse",
            "Lzma library error: Invalid options",
        ];
        if starts.iter().any(|start| message.starts_with(start)) {
            return RustyRarError::UnsupportedFormat(format!("{label}: {message}"));
        }
        damaged(self.format, &message)
    }

    /// Go to the next entry. Returns it with the code, which is `OK` or `WARN`.
    fn next(&mut self) -> Result<Option<(*mut sys::Entry, c_int)>, RustyRarError> {
        self.block = Block::default();
        let mut entry = ptr::null_mut();
        // Safe: `entry` is only written to.
        let code = self.call(|raw| unsafe { sys::archive_read_next_header(raw, &mut entry) })?;
        match code {
            sys::EOF => Ok(None),
            sys::OK | sys::WARN => Ok(Some((entry, code))),
            _ => Err(self.error()),
        }
    }

    /// Read the data of the current entry. It must have `size` bytes, if that is known.
    ///
    /// Checksums are verified at the end, so an entry is good only once this returned 0. Every
    /// warning is an error here: LHA reports a wrong checksum as one.
    fn read_data(&mut self, buf: &mut [u8], size: Option<u64>) -> Result<usize, RustyRarError> {
        loop {
            let block = &mut self.block;
            if block.gap > 0 && !buf.is_empty() {
                let count = usize::try_from(block.gap)
                    .unwrap_or(usize::MAX)
                    .min(buf.len());
                buf[..count].fill(0);
                block.gap -= count as u64;
                block.position += count as u64;
                return Ok(count);
            }
            if let Some(data) = block.data.filter(|_| block.len > 0) {
                let count = block.len.min(buf.len());
                // Safe: the library has not been called since it returned this block.
                unsafe {
                    ptr::copy_nonoverlapping(data.as_ptr(), buf.as_mut_ptr(), count);
                    block.data = Some(data.add(count));
                }
                block.len -= count;
                block.position += count as u64;
                return Ok(count);
            }
            if block.ended || buf.is_empty() {
                return Ok(0);
            }
            let position = block.position;
            self.source().cancel.check()?;
            let (mut data, mut len, mut offset) = (ptr::null(), 0, 0);
            // Safe: all three are only written to.
            let code = self.call(|raw| unsafe {
                sys::archive_read_data_block(raw, &mut data, &mut len, &mut offset)
            })?;
            match code {
                sys::OK => {
                    let start = u64::try_from(offset)
                        .ok()
                        .filter(|start| *start >= position);
                    let end = start.and_then(|start| start.checked_add(len as u64));
                    let (Some(start), Some(end)) = (start, end) else {
                        return Err(damaged(self.format, "the parts of a file overlap"));
                    };
                    if size.is_some_and(|size| end > size) {
                        let message = "a file is longer than its header says";
                        return Err(damaged(self.format, message));
                    }
                    self.block.gap = start - position;
                    self.block.data = ptr::NonNull::new(data.cast_mut().cast());
                    self.block.len = len;
                }
                sys::EOF => {
                    self.block.ended = true;
                    let missing = size.unwrap_or(position).saturating_sub(position);
                    if missing > 0 && !is_tar(self.format) {
                        return Err(damaged(self.format, "the data of a file ends too early"));
                    }
                    // A sparse file can end with a hole.
                    self.block.gap = missing;
                }
                _ => return Err(self.error()),
            }
        }
    }

    /// How many bytes of the input were used.
    fn input_used(&self) -> u64 {
        // Safe: the archive is valid, and this only reads a number.
        unsafe { sys::archive_filter_bytes(self.raw, -1) }
            .try_into()
            .unwrap_or(0)
    }
}

/// Copy a string of the library.
///
/// # Safety
/// `text` must be null or a valid C string.
unsafe fn text(text: *const c_char) -> Option<Vec<u8>> {
    (!text.is_null()).then(|| unsafe { CStr::from_ptr(text) }.to_bytes().to_vec())
}

/// The data of the current entry.
struct EntryData<'r, 'a> {
    archive: &'r mut Archive<'a>,
    size: Option<u64>,
}

impl Read for EntryData<'_, '_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.archive
            .read_data(buf, self.size)
            .map_err(io::Error::other)
    }
}

// ---- Compressed streams ----

/// What is needed to read an archive.
#[derive(Clone, Copy)]
struct Job<'a> {
    path: &'a Path,
    format: ArchiveFormat,
    cancel: &'a CancelToken,
    progress: Option<&'a ProgressTracker>,
    /// Whether the names of all entries are kept in memory, so that they have a limit.
    keeps_names: bool,
}

impl<'a> Job<'a> {
    fn file(&self) -> Result<FileInput<'a>, RustyRarError> {
        let file = File::open(self.path)?;
        let size = file.metadata()?.len();
        let by_position = is_stream(self.format) || is_tar(self.format);
        let progress = self.progress.filter(|_| by_position);
        let is_xz = matches!(self.format, ArchiveFormat::Xz | ArchiveFormat::TarXz);
        let dictionaries = is_xz.then(XzDictionaries::new);
        Ok(FileInput {
            file,
            position: 0,
            size,
            progress,
            dictionaries,
        })
    }

    /// The archive was read completely.
    fn finished(&self) {
        if let Some(tracker) = self.progress
            && (is_stream(self.format) || is_tar(self.format))
        {
            tracker.set_archive_position(1, 1);
        }
    }
}

/// The decompressed content of a BZ2 or XZ file, with all of its streams.
struct Stream<'a> {
    archive: Archive<'a>,
    job: Job<'a>,
    position: u64,
    /// The position after the last byte that is not zero.
    data_end: u64,
}

impl<'a> Stream<'a> {
    fn open(job: Job<'a>) -> Result<Self, RustyRarError> {
        let mut file = job.file()?;
        // libarchive reads nothing yet, and takes a BZ2 file without a valid start for an empty
        // one. This is enough for the first block header of an XZ file.
        let mut start = Vec::new();
        (&mut file.file).take(12 + 1024).read_to_end(&mut start)?;
        file.file.rewind()?;
        let is_valid = match job.format {
            ArchiveFormat::Bz2 | ArchiveFormat::TarBz2 => {
                start.starts_with(b"BZh") && has_bz2_block(&start[..start.len().min(10)])
            }
            _ => start.starts_with(b"\xfd7zXZ\0"),
        };
        if !is_valid {
            return Err(damaged(job.format, "the start of the file is damaged"));
        }
        if file.dictionaries.is_some() {
            XzDictionaries::new().check(&start)?;
        }
        let mut archive = Archive::open(Box::new(file), job.format, Mode::Decompress, job.cancel)?;
        if !matches!(archive.next()?, Some((_, sys::OK))) {
            return Err(archive.error());
        }
        Ok(Self {
            archive,
            job,
            position: 0,
            data_end: 0,
        })
    }
}

impl Read for Stream<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        // The size is not known, so it is never compared.
        let count = self
            .archive
            .read_data(buf, None)
            .map_err(io::Error::other)?;
        if let Some(last) = buf[..count].iter().rposition(|byte| *byte != 0) {
            self.data_end = self.position + last as u64 + 1;
        }
        self.position += count as u64;
        Ok(count)
    }
}

impl Input for Stream<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        Read::read(self, buf)
    }

    fn finish(&mut self, used: u64) -> Result<bool, RustyRarError> {
        io::copy(self, &mut io::sink()).map_err(from_io)?;
        Ok(has_extra_data(&self.job, self.archive.input_used())? || self.data_end > used)
    }
}

/// Every block of a BZ2 stream, and the end of the stream, starts with one of these numbers.
fn has_bz2_block(bytes: &[u8]) -> bool {
    bytes
        .windows(6)
        .any(|w| w == b"\x31\x41\x59\x26\x53\x59" || w == b"\x17\x72\x45\x38\x50\x90")
}

/// Whether anything but zeros follows the end of an archive, which is at `end`.
///
/// libarchive stops at anything that does not look like another stream or header. If that hides a
/// damaged part of the archive, it is an error.
fn has_extra_data(job: &Job<'_>, end: u64) -> Result<bool, RustyRarError> {
    const OVERLAP: usize = 5;
    let hides_data = |bytes: &[u8]| match job.format {
        ArchiveFormat::Bz2 | ArchiveFormat::TarBz2 => has_bz2_block(bytes),
        ArchiveFormat::Lha => bytes
            .windows(5)
            .any(|w| matches!(w, [b'-', b'l', b'h' | b'z', _, b'-'])),
        _ => false,
    };
    let mut file = File::open(job.path)?;
    file.seek(SeekFrom::Start(end))?;
    let mut buf = vec![0; BUFFER_SIZE];
    // The start of `buf` holds the end of the part before, because a mark can be in both.
    let mut kept = 0;
    let mut is_start = true;
    let mut found = false;
    loop {
        job.cancel.check()?;
        let mut part = Vec::new();
        (&mut file)
            .take((BUFFER_SIZE - OVERLAP) as u64)
            .read_to_end(&mut part)?;
        if part.is_empty() {
            return Ok(found);
        }
        found |= part.iter().any(|byte| *byte != 0);
        let cut_off = is_start
            && matches!(job.format, ArchiveFormat::Bz2 | ArchiveFormat::TarBz2)
            && b"BZh".starts_with(&part[..part.len().min(3)]);
        is_start = false;
        buf.truncate(kept);
        buf.extend(&part);
        if cut_off || hides_data(&buf) {
            return Err(damaged(job.format, "a part of the archive is damaged"));
        }
        kept = buf.len().min(OVERLAP);
        buf.drain(..buf.len() - kept);
    }
}

// ---- Entries ----

enum Kind {
    File,
    Dir,
    Symlink(String),
    Hardlink(String),
    Special,
}

struct Item {
    name: String,
    kind: Kind,
    size: Option<u64>,
    meta: EntryMeta,
    /// The compression method, if the format names one for each entry.
    method: Option<String>,
    /// What is to be reported about it.
    note: Option<&'static str>,
}

struct Reader<'a> {
    archive: Archive<'a>,
    job: Job<'a>,
    latin1: bool,
    /// The number of the current entry, also for names that cannot be read.
    count: u64,
    /// The size of the file, for all but TAR.
    file_size: u64,
    /// How many entries `iso_table` found.
    iso_entries: u64,
    /// Whether the image has Rock Ridge data that is not used.
    without_rock_ridge: bool,
    repetition: Repetition,
    in_entry: bool,
    /// The size of the last file. In an ISO, a hard link always leads to that one.
    last_size: Option<u64>,
    /// An entry of an ISO stores only its own name, so a long one of a folder is used again for
    /// everything in it.
    names: Names,
    /// A TAR has ended without an end mark.
    no_end_mark: bool,
}

impl<'a> Reader<'a> {
    fn open(job: Job<'a>, latin1: bool) -> Result<Self, RustyRarError> {
        if job.format == ArchiveFormat::Lha {
            prepare_lha();
        }
        let mut file_size = 0;
        let (mut iso_option, mut iso_entries) = (None, 0);
        let mut without_rock_ridge = false;
        let input: Box<dyn Input + 'a> = if is_tar(job.format) {
            Box::new(Stream::open(job)?)
        } else {
            let mut file = job.file()?;
            file_size = file.size;
            // Even an LHA file without entries has a mark for its end.
            if file_size == 0 {
                return Err(damaged(job.format, "the file is empty"));
            }
            if job.format == ArchiveFormat::Iso {
                let checked = iso_table::check(&file.file, job.cancel)?;
                iso_entries = checked.entries;
                iso_option = match checked.rock_ridge {
                    RockRidge::Simple => Some(c"joliet"),
                    RockRidge::SimpleInAll => None,
                    RockRidge::Missing | RockRidge::Unusual => Some(c"rockridge"),
                };
                without_rock_ridge = checked.rock_ridge == RockRidge::Unusual;
                file.file.rewind()?;
            }
            Box::new(file)
        };
        let mode = Mode::Entries { latin1, iso_option };
        let archive = Archive::open(input, job.format, mode, job.cancel)?;
        Ok(Self {
            archive,
            job,
            latin1,
            count: 0,
            file_size,
            iso_entries,
            without_rock_ridge,
            repetition: Repetition::default(),
            in_entry: false,
            last_size: None,
            names: Names::new(job.format, job.keeps_names),
            no_end_mark: false,
        })
    }

    /// The next entry, without the one for the folder that was packed.
    fn next(&mut self) -> Result<Option<Item>, RustyRarError> {
        loop {
            // libarchive asks for input only now and then, and for an ISO it has much to do between.
            self.job.cancel.check()?;
            if self.in_entry {
                self.in_entry = false;
                self.archive
                    .expect_ok(|raw| unsafe { sys::archive_read_data_skip(raw) })?;
            }
            self.count += 1;
            let has_limit = !is_tar(self.job.format);
            self.archive.source().budget = has_limit.then_some(MAX_HEADER_BYTES);
            let used = self.archive.input_used();
            let next = self.archive.next();
            self.archive.source().budget = None;
            let Some((entry, code)) = next? else {
                // Otherwise it has read at least one block of zeros.
                self.no_end_mark = is_tar(self.job.format) && self.archive.input_used() == used;
                return Ok(None);
            };
            self.in_entry = true;
            self.check_count()?;
            let item = self.item(entry, code)?;
            self.names.add(item.name.len())?;
            if let Kind::Symlink(target) | Kind::Hardlink(target) = &item.kind {
                self.names.add(target.len())?;
            }
            if self.job.format == ArchiveFormat::Iso
                && self.repetition.found(&item.name, self.archive.input_used())
            {
                let message = "the file is damaged, its list of files repeats itself";
                return Err(damaged(self.job.format, message));
            }
            if !matches!(item.name.as_str(), "" | "." | "./") {
                return Ok(Some(item));
            }
        }
    }

    /// A damaged file can make libarchive return entries forever.
    fn check_count(&self) -> Result<(), RustyRarError> {
        // The size of the smallest header, and the most entries.
        let (header, most) = match self.job.format {
            ArchiveFormat::Iso => (34, MAX_ISO_ENTRIES),
            ArchiveFormat::Lha => (22, 2_000_000),
            ArchiveFormat::Cab => (17, 65_535),
            // Each entry of a TAR uses up a part of it.
            _ => return Ok(()),
        };
        if self.count > most {
            let label = self.job.format.label();
            let text = format!("{label} with more than {most} entries");
            return Err(RustyRarError::UnsupportedFormat(text));
        }
        // This is only a second look, in case libarchive reads something in another way.
        if self.job.format == ArchiveFormat::Iso && self.count > self.iso_entries {
            let message = "the file is damaged, its list of files repeats itself, or has more than one meaning";
            return Err(damaged(self.job.format, message));
        }
        if self.count > self.file_size / header {
            let message = "the file is damaged, it is too small for its number of entries";
            return Err(damaged(self.job.format, message));
        }
        Ok(())
    }

    fn item(&mut self, entry: *mut sys::Entry, code: c_int) -> Result<Item, RustyRarError> {
        let format = self.job.format;
        let mut note = None;
        if code == sys::WARN {
            let message = self.archive.message();
            let starts_with = |texts: &[&str]| texts.iter().any(|t| message.starts_with(t));
            if is_tar(format) && starts_with(&["Pathname can't be conv", "Linkname can't be conv"])
                || !is_tar(format) && starts_with(&["Pathname cannot be converted"])
            {
                // The name is looked at below.
            } else if is_tar(format)
                && (starts_with(&["Uname can't be conv", "Gname can't be conv"])
                    || message.contains("ACL")
                    || message.starts_with("Parse error: SCHILY.acl"))
            {
                note = Some(UNREADABLE_OWNER);
            } else {
                // Everything else means that a part of the entry is missing or wrong.
                return Err(self.archive.error());
            }
        }

        // Converting a name uses the locale too.
        let _locale = Utf8Thread::enter();
        // Safe: `entry` and its strings are valid until the next header, and copied here.
        let (path, hardlink, symlink) = unsafe {
            (
                text(sys::archive_entry_pathname(entry)),
                text(sys::archive_entry_hardlink(entry)),
                text(sys::archive_entry_symlink(entry)),
            )
        };
        let mut name_of = |bytes: Vec<u8>| {
            let (name, is_guess) = decode(bytes, self.latin1);
            if is_guess {
                note = Some(GUESSED_NAME);
            }
            name
        };
        let link = hardlink.map(|to| Kind::Hardlink(name_of(to)));
        let symlink = symlink.map(&mut name_of);
        let name = path.map(&mut name_of).unwrap_or_else(|| {
            note = Some(UNREADABLE_NAME);
            format!("unreadable name {}", self.count)
        });

        // Safe: these only read fields of the valid `entry` or archive.
        let (file_type, perm, size, modified, tells_modes) = unsafe {
            let size = (sys::archive_entry_size_is_set(entry) != 0)
                .then(|| sys::archive_entry_size(entry))
                .and_then(|size| u64::try_from(size).ok());
            let modified = (sys::archive_entry_mtime_is_set(entry) != 0)
                .then(|| {
                    (
                        sys::archive_entry_mtime(entry),
                        sys::archive_entry_mtime_nsec(entry),
                    )
                })
                // The other formats have no date before 1980, and 0 if there is none.
                .filter(|(secs, _)| is_tar(format) || *secs > 0)
                .and_then(|(secs, nanos)| system_time(secs, nanos));
            let tells_modes = format != ArchiveFormat::Iso
                || sys::archive_format(self.archive.raw) == sys::FORMAT_ISO9660_ROCKRIDGE;
            let perm = u32::from(sys::archive_entry_perm(entry));
            (
                sys::archive_entry_filetype(entry),
                perm,
                size,
                modified,
                tells_modes,
            )
        };
        let kind = match (link, file_type) {
            (Some(link), _) => link,
            // A link without a target gets an empty one, which is reported.
            (_, libc::S_IFLNK) => Kind::Symlink(symlink.unwrap_or_default()),
            (_, libc::S_IFDIR) => Kind::Dir,
            (_, libc::S_IFREG) => Kind::File,
            _ => Kind::Special,
        };
        let mode = match (format, perm) {
            _ if !tells_modes => None,
            // libarchive makes these up when the archive has no mode, which CAB never has.
            (ArchiveFormat::Cab | ArchiveFormat::Lha, 0o666) if matches!(kind, Kind::File) => None,
            (ArchiveFormat::Lha, 0o777) if !matches!(kind, Kind::File) => None,
            (ArchiveFormat::Cab, _) => Some(0o444),
            _ => Some(perm),
        };
        let size = match kind {
            Kind::File => {
                self.last_size = size;
                size
            }
            Kind::Hardlink(_) if format == ArchiveFormat::Iso => self.last_size,
            _ => None,
        };
        Ok(Item {
            name,
            kind,
            size,
            meta: EntryMeta { mode, modified },
            method: self.method(),
            note,
        })
    }

    /// The method of the current entry, from a text like `lha -lh5-` or `CAB 1.3 (MSZIP)`.
    fn method(&self) -> Option<String> {
        // Safe: the string is copied before the next call.
        let name = unsafe { text(sys::archive_format_name(self.archive.raw)) }?;
        let name = String::from_utf8_lossy(&name).into_owned();
        match self.job.format {
            ArchiveFormat::Lha => Some(name.split('-').nth(1)?.to_uppercase()),
            ArchiveFormat::Cab => Some(name.split(['(', ')']).nth(1)?.to_owned()),
            _ => None,
        }
    }

    fn data(&mut self, item: &Item) -> EntryData<'_, 'a> {
        EntryData {
            archive: &mut self.archive,
            size: item.size,
        }
    }

    /// The content of the current entry, which is a file. `None` if only what is stored of it can be
    /// read: it is compressed, and the image is read without the Rock Ridge data that tells how.
    fn content(&mut self, item: &Item) -> Result<Option<impl Read + use<'_, 'a>>, RustyRarError> {
        let mut start = Vec::new();
        if self.without_rock_ridge {
            let count = PACKED_START.len() as u64;
            self.data(item)
                .take(count)
                .read_to_end(&mut start)
                .map_err(from_io)?;
            if start == PACKED_START {
                return Ok(None);
            }
        }
        Ok(Some(io::Cursor::new(start).chain(self.data(item))))
    }

    /// Call after the last entry.
    fn finish(mut self) -> Result<Ending, RustyRarError> {
        let extra_data = match self.job.format {
            ArchiveFormat::Lha => has_extra_data(&self.job, self.archive.input_used())?,
            _ => {
                let used = self.archive.input_used();
                self.archive.source().input.finish(used)?
            }
        };
        self.job.finished();
        Ok(Ending {
            extra_data,
            no_end_mark: self.no_end_mark,
        })
    }
}

/// Finds out that the same entries come again and again, without remembering them all: one is
/// kept, and replaced after twice as many entries each time.
#[derive(Default)]
struct Repetition {
    kept: (String, u64),
    seen: u32,
    count: u64,
    replace_at: u64,
}

impl Repetition {
    /// `place` is the position in the file. Some discs have two files with the same name, so one
    /// repetition is not enough.
    fn found(&mut self, name: &str, place: u64) -> bool {
        const ENOUGH: u32 = 3;
        if self.count == self.replace_at {
            self.kept = (name.to_owned(), place);
            self.seen = 0;
            self.replace_at = self.count * 2 + 1;
        } else if self.kept.1 == place && self.kept.0 == name {
            self.seen += 1;
        }
        self.count += 1;
        self.seen >= ENOUGH
    }
}

/// libarchive fills a table for LHA checksums on first use, and marks it as filled before it is.
/// So this must have happened before two threads read LHA files.
fn prepare_lha() {
    struct Zeros;
    impl Input for Zeros {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            buf[..64].fill(0);
            Ok(64)
        }
    }
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let cancel = CancelToken::new();
        let mode = Mode::Entries {
            latin1: false,
            iso_option: None,
        };
        // Zeros are an empty archive.
        if let Ok(mut archive) = Archive::open(Box::new(Zeros), ArchiveFormat::Lha, mode, &cancel) {
            let _ = archive.next();
        }
    });
}

fn system_time(secs: i64, nanos: i64) -> Option<SystemTime> {
    let whole = Duration::from_secs(secs.unsigned_abs());
    let base = if secs < 0 {
        SystemTime::UNIX_EPOCH.checked_sub(whole)
    } else {
        SystemTime::UNIX_EPOCH.checked_add(whole)
    };
    base?.checked_add(Duration::from_nanos(nanos.clamp(0, 999_999_999) as u64))
}

/// Turn a name into text. Also returns whether its encoding was guessed.
///
/// With `latin1`, libarchive has turned each byte into the character with that number, except in
/// names whose encoding is marked.
fn decode(bytes: Vec<u8>, latin1: bool) -> (String, bool) {
    let bytes = match String::from_utf8(bytes) {
        Ok(name) if !latin1 || name.is_ascii() => return (name, false),
        Ok(name) => match to_latin1(&name) {
            Some(bytes) => bytes,
            None => return (name, false),
        },
        Err(e) => e.into_bytes(),
    };
    match String::from_utf8(bytes) {
        Ok(name) => (name, false),
        Err(e) => (
            e.as_bytes()
                .iter()
                .map(|byte| windows_1252(*byte))
                .collect(),
            true,
        ),
    }
}

/// The Latin-1 bytes of `name`, or `None` if it has other characters. The library of macOS splits
/// letters from their accents, which Latin-1 does not have, so they are put together again.
fn to_latin1(name: &str) -> Option<Vec<u8>> {
    let mut bytes: Vec<u8> = Vec::new();
    for c in name.chars() {
        let (letters, joined) = match c {
            '\u{300}' => ("AEIOUaeiou", "ÀÈÌÒÙàèìòù"),
            '\u{301}' => ("AEIOUYaeiouy", "ÁÉÍÓÚÝáéíóúý"),
            '\u{302}' => ("AEIOUaeiou", "ÂÊÎÔÛâêîôû"),
            '\u{303}' => ("ANOano", "ÃÑÕãñõ"),
            '\u{308}' => ("AEIOUaeiouy", "ÄËÏÖÜäëïöüÿ"),
            '\u{30a}' => ("Aa", "Åå"),
            '\u{327}' => ("Cc", "Çç"),
            _ => {
                bytes.push(u8::try_from(u32::from(c)).ok()?);
                continue;
            }
        };
        let letter = char::from(bytes.pop()?);
        let index = letters.chars().position(|l| l == letter)?;
        bytes.push(u8::try_from(u32::from(joined.chars().nth(index)?)).ok()?);
    }
    Some(bytes)
}

/// As browsers read it: the five bytes without a character become control characters.
fn windows_1252(byte: u8) -> char {
    const FROM_80: [char; 32] = [
        '€', '\u{81}', '‚', 'ƒ', '„', '…', '†', '‡', 'ˆ', '‰', 'Š', '‹', 'Œ', '\u{8d}', 'Ž',
        '\u{8f}', '\u{90}', '‘', '’', '“', '”', '•', '–', '—', '˜', '™', 'š', '›', 'œ', '\u{9d}',
        'ž', 'Ÿ',
    ];
    match byte {
        0x80..=0x9f => FROM_80[usize::from(byte - 0x80)],
        _ => char::from(byte),
    }
}

/// The headers of an ISO, CAB or LHA file.
struct Scan {
    items: Vec<Item>,
    /// Whether this LHA file must be read with `latin1`.
    latin1: bool,
}

/// Read all headers. In these formats that is quick, as the data is skipped.
///
/// libarchive cannot read an LHA file with a name in an unmarked encoding other than UTF-8. So if
/// it fails, it is told that such names are in Latin-1, which accepts all bytes. `decode` turns
/// them back.
fn scan(job: Job<'_>) -> Result<Scan, RustyRarError> {
    let job = Job {
        keeps_names: true,
        ..job
    };
    let scan_with = |latin1| -> Result<Scan, RustyRarError> {
        let mut reader = Reader::open(job, latin1)?;
        let mut items = Vec::new();
        while let Some(item) = reader.next()? {
            items.push(item);
        }
        Ok(Scan { items, latin1 })
    };
    match scan_with(false) {
        Err(RustyRarError::Cancelled) => Err(RustyRarError::Cancelled),
        Err(_) if job.format == ArchiveFormat::Lha => scan_with(true),
        result => result,
    }
}

/// For where a file that is not unpacked cannot simply be left out.
fn packed_unreadable(item: &Item) -> RustyRarError {
    RustyRarError::UnsupportedFormat(format!(
        "ISO where '{}' is compressed, and the Rock Ridge data that describes how is unusual",
        item.name
    ))
}

/// libarchive finds out only when it reads the data that it does not know a method.
fn check_method(format: ArchiveFormat, item: &Item) -> Result<(), RustyRarError> {
    let method = item.method.as_deref().unwrap_or_default();
    let is_known = match format {
        ArchiveFormat::Cab => matches!(method, "NONE" | "MSZIP" | "LZX"),
        ArchiveFormat::Lha => matches!(method, "LH0" | "LH5" | "LH6" | "LH7" | "LZ4" | "LHD"),
        _ => true,
    };
    if is_known || !matches!(item.kind, Kind::File) || item.size == Some(0) {
        return Ok(());
    }
    let label = format.label();
    Err(RustyRarError::UnsupportedFormat(format!(
        "{label} with the compression method {method}"
    )))
}

/// These formats are not split into volumes by any common program.
fn single_volume(path: &Path, format: ArchiveFormat) -> Result<VolumeSet, RustyRarError> {
    let vol_set = resolve_volume_set(path)?;
    if vol_set.kind != VolumeKind::Single {
        let label = format.label();
        return Err(RustyRarError::UnsupportedFormat(format!(
            "{label} split into volumes"
        )));
    }
    Ok(vol_set)
}

/// The parts of an ISO that are not read.
#[derive(Default)]
struct Ignored {
    /// libarchive does not know it.
    udf: bool,
    /// See `iso_table`.
    rock_ridge: bool,
}

impl Ignored {
    /// The notes, for an extraction and a test.
    fn notes(self, archive: &Path) -> Vec<SkippedEntry> {
        let notes = [
            (self.udf, UDF_IGNORED),
            (self.rock_ridge, ROCK_RIDGE_IGNORED),
        ];
        notes
            .iter()
            .filter(|(is_so, _)| *is_so)
            .map(|(_, text)| archive_note(archive, text))
            .collect()
    }
}

/// Look for what libarchive would misread. `with_data` is for `cab_table`.
fn check_file(job: Job<'_>, with_data: bool) -> Result<Ignored, RustyRarError> {
    /// The descriptors start here, and each has a sector.
    const FIRST: u64 = 16;
    const SECTOR: usize = 2048;
    match job.format {
        ArchiveFormat::Cab => {
            cab_table::check(job.path, with_data, job.cancel)?;
            return Ok(Ignored::default());
        }
        ArchiveFormat::Iso => {}
        _ => return Ok(Ignored::default()),
    }
    let mut file = File::open(job.path)?;
    file.seek(SeekFrom::Start(FIRST * SECTOR as u64))?;
    let (mut has_iso, mut has_udf) = (false, false);
    let mut sector = Vec::new();
    // Real discs have only a few.
    for _ in 0..256 {
        sector.clear();
        (&mut file).take(SECTOR as u64).read_to_end(&mut sector)?;
        match sector.get(1..6) {
            Some(b"CD001") => has_iso = true,
            Some(b"NSR02" | b"NSR03") => has_udf = true,
            Some(b"BEA01" | b"BOOT2" | b"TEA01" | b"CDW02") => {}
            _ => break,
        }
    }
    if has_udf && !has_iso {
        return Err(RustyRarError::UnsupportedFormat(
            "ISO with only a UDF part; macOS can open this disc image".to_owned(),
        ));
    }
    let checked = iso_table::check(&file, job.cancel)?;
    Ok(Ignored {
        udf: has_udf,
        rock_ridge: checked.rock_ridge == RockRidge::Unusual,
    })
}

/// The name of the only file in a BZ2 or XZ archive.
fn inner_name(path: &Path, format: ArchiveFormat) -> String {
    match format {
        ArchiveFormat::Bz2 => name_without_ending(path, &["bz2", "bz"]),
        _ => name_without_ending(path, &[format.extension()]),
    }
}

/// Whether a BZ2 or XZ file contains a TAR.
pub(crate) fn holds_tar(path: &Path, format: ArchiveFormat, cancel: &CancelToken) -> bool {
    let Ok(stream) = Stream::open(Job {
        path,
        format,
        cancel,
        progress: None,
        keeps_names: false,
    }) else {
        return false;
    };
    let mut start = Vec::new();
    let result = stream.take(262).read_to_end(&mut start);
    result.is_ok() && start.get(257..262) == Some(b"ustar")
}

pub fn list(
    path: &Path,
    format: ArchiveFormat,
    cancel: &CancelToken,
) -> Result<ArchiveListing, RustyRarError> {
    cancel.check()?;
    let vol_set = single_volume(path, format)?;
    let mut listed = Listed::default();
    if is_stream(format) {
        let archive_size = vol_set.total_size;
        // BZ2 does not store a size.
        let size = match format {
            ArchiveFormat::Xz => {
                let file = Cancellable::new(File::open(path)?, cancel);
                // If this fails, the listing is still good without the size.
                xz_index::content_size(file, archive_size).ok().flatten()
            }
            _ => None,
        };
        cancel.check()?;
        if let Some(name) = listed.path(&inner_name(path, format)) {
            let method = Some(format.label().to_owned());
            let shown = size.unwrap_or(archive_size);
            let entry = make_entry(
                &name,
                false,
                shown,
                Some(archive_size),
                None,
                false,
                method,
                None,
            )?;
            listed.push(entry, size.is_none(), None);
        }
        return listed.finish(&vol_set, format);
    }
    let job = Job {
        path,
        format,
        cancel,
        progress: None,
        keeps_names: true,
    };
    let ignored = check_file(job, false)?;
    if is_tar(format) {
        let mut reader = Reader::open(job, false)?;
        while let Some(item) = reader.next()? {
            list_item(&mut listed, item, "TAR")?;
        }
    } else {
        for item in scan(job)?.items {
            list_item(&mut listed, item, "ISO")?;
        }
    }
    let mut listing = listed.finish(&vol_set, format)?;
    if ignored.udf {
        listing.format_label += " • without its UDF part";
    }
    if ignored.rock_ridge {
        listing.format_label += " • without its Rock Ridge part";
    }
    Ok(listing)
}

/// `method` is for the formats that have none.
fn list_item(listed: &mut Listed, item: Item, method: &str) -> Result<(), RustyRarError> {
    let Some(path) = listed.path(&item.name) else {
        return Ok(());
    };
    let modified = item
        .meta
        .modified
        .and_then(|time| time.duration_since(SystemTime::UNIX_EPOCH).ok())
        .and_then(|since| format_unix_timestamp(since.as_secs()));
    // Only an ISO has the size of a hard link.
    let size_unknown = item.size.is_none()
        && match item.kind {
            Kind::File => true,
            Kind::Hardlink(_) => method == "ISO",
            _ => false,
        };
    let entry = make_entry(
        &path,
        matches!(item.kind, Kind::Dir),
        item.size.unwrap_or(0),
        None,
        modified,
        false,
        item.method.or_else(|| Some(method.to_owned())),
        None,
    )?;
    let link = match item.kind {
        Kind::Symlink(target) => Some((LinkKind::Symbolic, Some(target))),
        Kind::Hardlink(target) => Some((LinkKind::Hard, Some(target))),
        _ => None,
    };
    listed.push(entry, size_unknown, link);
    Ok(())
}

pub fn extract(
    path: &Path,
    format: ArchiveFormat,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<(), RustyRarError> {
    single_volume(path, format)?;
    let job = Job {
        path,
        format,
        cancel: ex.cancel,
        progress: Some(ex.tracker),
        keeps_names: false,
    };
    ex.add_notes(check_file(job, true)?.notes(path));
    let ending = if is_stream(format) {
        ex.tracker.set_totals(1, 0);
        // First, so that an archive that cannot be read asks no questions.
        let mut stream = Stream::open(job)?;
        // The formats store neither a mode nor a date.
        let Some(mut out) = ex.file(&inner_name(path, format), EntryMeta::default())? else {
            job.finished();
            return Ok(());
        };
        io::copy(&mut stream, &mut out).map_err(from_io)?;
        // Before the file is put in place, because this can find damage.
        let extra_data = stream.finish(u64::MAX)?;
        out.commit()?;
        job.finished();
        Ending {
            extra_data,
            no_end_mark: false,
        }
    } else {
        extract_entries(job, selected, ex)?
    };
    ex.add_notes(ending.notes(path));
    Ok(())
}

fn extract_entries(
    job: Job<'_>,
    selected: &[String],
    ex: &Extractor<'_>,
) -> Result<Ending, RustyRarError> {
    let is_selected = |name: &str| -> Result<bool, RustyRarError> {
        let name = normalize_archive_entry_path(name)?;
        Ok(!name.is_empty() && matches_selection(&name, selected))
    };
    let mut latin1 = false;
    if !is_tar(job.format) {
        let scan = scan(job)?;
        latin1 = scan.latin1;
        let (mut files, mut bytes) = (0, 0u64);
        for item in &scan.items {
            if is_selected(&item.name)? && !matches!(item.kind, Kind::Dir | Kind::Special) {
                check_method(job.format, item)?;
                files += 1;
                let has_data = match &item.kind {
                    Kind::File => true,
                    Kind::Hardlink(target) => !is_selected(target)?,
                    _ => false,
                };
                if has_data {
                    bytes = bytes.saturating_add(item.size.unwrap_or(0));
                }
            }
        }
        ex.tracker.set_totals(files, bytes);
    }

    // Hard links in an ISO whose files are not selected, by those files. They get the data.
    let mut alone: HashMap<String, Vec<Item>> = HashMap::new();
    let mut reader = Reader::open(job, latin1)?;
    while let Some(item) = reader.next()? {
        ex.cancel.check()?;
        let raw = item.name.as_str();
        if !is_selected(raw)? {
            continue;
        }
        if let Some(note) = item.note {
            let path = normalize_archive_entry_path(raw)?;
            ex.add_notes(vec![SkippedEntry {
                path,
                reason: note.to_owned(),
            }]);
        }
        match &item.kind {
            Kind::Dir => ex.dir(raw, item.meta)?,
            Kind::Symlink(target) => ex.symlink(raw, target)?,
            Kind::Hardlink(target) if job.format == ArchiveFormat::Iso && !is_selected(target)? => {
                alone.entry(target.clone()).or_default().push(item);
            }
            Kind::Hardlink(target) => ex.hardlink(raw, target)?,
            Kind::Special => ex.skip(raw, "devices and pipes are not extracted")?,
            Kind::File => match reader.content(&item)? {
                None => ex.skip(raw, PACKED_UNREADABLE)?,
                Some(mut content) => {
                    if let Some(mut out) = ex.file(raw, item.meta)? {
                        io::copy(&mut content, &mut out).map_err(from_io)?;
                        out.commit()?;
                    }
                }
            },
        }
    }
    let ending = reader.finish()?;

    if !alone.is_empty() {
        let mut reader = Reader::open(job, latin1)?;
        while let Some(file) = reader.next()? {
            let Kind::File = file.kind else { continue };
            let Some(links) = alone.remove(&file.name) else {
                continue;
            };
            let Some(mut content) = reader.content(&file)? else {
                for item in links {
                    ex.skip(&item.name, PACKED_UNREADABLE)?;
                }
                continue;
            };
            // The first gets the data, and the others become links to it.
            let mut first: Option<String> = None;
            for item in links {
                if let Some(first) = &first {
                    ex.hardlink(&item.name, first)?;
                } else if let Some(mut out) = ex.file(&item.name, item.meta)? {
                    io::copy(&mut content, &mut out).map_err(from_io)?;
                    out.commit()?;
                    first = Some(item.name);
                }
            }
        }
    }
    Ok(ending)
}

pub fn test(
    path: &Path,
    format: ArchiveFormat,
    tracker: &ProgressTracker,
    cancel: &CancelToken,
) -> Result<TestSummary, RustyRarError> {
    cancel.check()?;
    let vol_set = single_volume(path, format)?;
    let job = Job {
        path,
        format,
        cancel,
        progress: Some(tracker),
        keeps_names: false,
    };
    let mut skipped = check_file(job, true)?.notes(path);
    let mut sink = TrackedWriter::new(io::sink(), tracker, cancel);
    let (mut files, mut bytes) = (0, 0u64);
    if is_stream(format) {
        tracker.set_totals(1, 0);
        let mut stream = Stream::open(job)?;
        bytes = io::copy(&mut stream, &mut sink).map_err(from_io)?;
        let ending = Ending {
            extra_data: stream.finish(u64::MAX)?,
            no_end_mark: false,
        };
        skipped.extend(ending.notes(path));
        job.finished();
        files = 1;
        tracker.inc_files(1);
    } else {
        let mut latin1 = false;
        if !is_tar(format) {
            let scan = scan(job)?;
            latin1 = scan.latin1;
            for item in &scan.items {
                check_method(format, item)?;
            }
            let files = scan
                .items
                .iter()
                .filter(|i| !matches!(i.kind, Kind::Dir))
                .count();
            let sizes = scan.items.iter().filter(|i| matches!(i.kind, Kind::File));
            let bytes = sizes.fold(0u64, |sum, i| sum.saturating_add(i.size.unwrap_or(0)));
            tracker.set_totals(files as u64, bytes);
        }
        let mut reader = Reader::open(job, latin1)?;
        while let Some(item) = reader.next()? {
            cancel.check()?;
            normalize_archive_entry_path(&item.name)?;
            tracker.set_current_file(&item.name);
            if let Kind::File = item.kind {
                let mut content = reader
                    .content(&item)?
                    .ok_or_else(|| packed_unreadable(&item))?;
                let copied = io::copy(&mut content, &mut sink).map_err(from_io)?;
                bytes = bytes.saturating_add(copied);
            }
            if !matches!(item.kind, Kind::Dir) {
                files += 1;
                tracker.inc_files(1);
            }
        }
        skipped.extend(reader.finish()?.notes(path));
    }
    tracker.finish();
    Ok(TestSummary {
        archive_path: vol_set.first_volume,
        format,
        files_tested: files,
        bytes_verified: bytes,
        elapsed_ms: tracker.elapsed().as_millis() as u64,
        ok: true,
        skipped,
    })
}

pub fn preview(
    path: &Path,
    format: ArchiveFormat,
    entry_path: &str,
) -> Result<PreviewContent, RustyRarError> {
    single_volume(path, format)?;
    let limit = (max_preview_bytes_for_entry(entry_path) + 1) as u64;
    let cancel = CancelToken::new();
    let job = Job {
        path,
        format,
        cancel: &cancel,
        progress: None,
        keeps_names: false,
    };
    check_file(job, false)?;
    let mut buf = Vec::new();
    if is_stream(format) {
        Stream::open(job)?
            .take(limit)
            .read_to_end(&mut buf)
            .map_err(from_io)?;
        return Ok(build_preview(entry_path, &buf, buf.len() as u64));
    }

    let latin1 = format == ArchiveFormat::Lha && scan(job)?.latin1;
    let name = normalize_archive_entry_path(entry_path)?;
    let is_named = |item: &Item, name: &str| {
        !matches!(item.kind, Kind::Dir)
            && normalize_archive_entry_path(&item.name).is_ok_and(|n| n == name)
    };
    // Like when extracting, the last entry of a name wins.
    let mut found = None;
    let mut link = None;
    let mut reader = Reader::open(job, latin1)?;
    while let Some(item) = reader.next()? {
        if !is_named(&item, &name) {
            continue;
        }
        check_method(format, &item)?;
        buf.clear();
        if let Kind::File = item.kind {
            let content = reader
                .content(&item)?
                .ok_or_else(|| packed_unreadable(&item))?;
            content.take(limit).read_to_end(&mut buf).map_err(from_io)?;
        }
        found = Some(item.size.unwrap_or(0));
        link = match item.kind {
            Kind::Hardlink(target) if format == ArchiveFormat::Iso => Some(target),
            _ => None,
        };
    }
    if let Some(target) = link {
        // The data is with the file that it leads to.
        let target = normalize_archive_entry_path(&target)?;
        let mut reader = Reader::open(job, latin1)?;
        while let Some(item) = reader.next()? {
            if is_named(&item, &target) && matches!(item.kind, Kind::File) {
                let content = reader
                    .content(&item)?
                    .ok_or_else(|| packed_unreadable(&item))?;
                content.take(limit).read_to_end(&mut buf).map_err(from_io)?;
                break;
            }
        }
    }
    let size = found.ok_or_else(|| RustyRarError::EntryNotFound(entry_path.to_owned()))?;
    Ok(build_preview(&name, &buf, size))
}

#[cfg(test)]
mod tests {
    use super::*;

    type Trap = fn() -> io::Result<usize>;

    /// Reads from memory, a few bytes at a time.
    struct Bytes {
        data: Vec<u8>,
        position: usize,
        /// What happens instead of the read at this position.
        trap: Option<(usize, Trap)>,
    }

    impl Input for Bytes {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if let Some((at, trap)) = self.trap
                && self.position >= at
            {
                return trap();
            }
            let count = buf.len().min(100).min(self.data.len() - self.position);
            buf[..count].copy_from_slice(&self.data[self.position..][..count]);
            self.position += count;
            Ok(count)
        }

        fn seek(&mut self, to: SeekFrom) -> io::Result<Option<u64>> {
            let mut cursor = io::Cursor::new(&self.data);
            cursor.set_position(self.position as u64);
            let position = cursor.seek(to)?;
            self.position = position as usize;
            Ok(Some(position))
        }
    }

    fn tar() -> Vec<u8> {
        let mut builder = tar::Builder::new(Vec::new());
        let mut header = tar::Header::new_gnu();
        header.set_size(5);
        header.set_mode(0o640);
        header.set_mtime(1_000_000_000);
        builder
            .append_data(&mut header, "file", &b"hello"[..])
            .unwrap();
        header.set_size(0);
        header.set_entry_type(tar::EntryType::Symlink);
        builder.append_link(&mut header, "soft", "file").unwrap();
        header.set_entry_type(tar::EntryType::Link);
        builder.append_link(&mut header, "hard", "file").unwrap();
        builder.into_inner().unwrap()
    }

    fn open(input: Bytes, cancel: &CancelToken) -> Result<Archive<'_>, RustyRarError> {
        let mode = Mode::Entries {
            latin1: false,
            iso_option: None,
        };
        Archive::open(Box::new(input), ArchiveFormat::TarXz, mode, cancel)
    }

    /// Calls each declared function that needs an entry, and checks what it returns.
    #[test]
    fn the_declarations_fit_the_library() {
        let version = unsafe { text(sys::archive_version_string()) }.unwrap();
        assert!(
            version.starts_with(b"libarchive 3."),
            "{}",
            String::from_utf8_lossy(&version)
        );

        let cancel = CancelToken::new();
        let mut archive = open(
            Bytes {
                data: tar(),
                position: 0,
                trap: None,
            },
            &cancel,
        )
        .unwrap();
        let (entry, code) = archive.next().unwrap().unwrap();
        assert_eq!(code, sys::OK);
        unsafe {
            assert_eq!(text(sys::archive_entry_pathname(entry)).unwrap(), b"file");
            assert!(sys::archive_entry_symlink(entry).is_null());
            assert!(sys::archive_entry_hardlink(entry).is_null());
            assert_eq!(sys::archive_entry_filetype(entry), libc::S_IFREG);
            assert_eq!(sys::archive_entry_perm(entry), 0o640);
            assert_ne!(sys::archive_entry_size_is_set(entry), 0);
            assert_eq!(sys::archive_entry_size(entry), 5);
            assert_ne!(sys::archive_entry_mtime_is_set(entry), 0);
            assert_eq!(sys::archive_entry_mtime(entry), 1_000_000_000);
            assert_eq!(sys::archive_entry_mtime_nsec(entry), 0);
            assert_eq!(sys::archive_format(archive.raw) & 0xff0000, sys::FORMAT_TAR);
            assert_eq!(
                text(sys::archive_format_name(archive.raw)).unwrap(),
                b"GNU tar format"
            );
        }
        let mut buf = [0; 9];
        assert_eq!(archive.read_data(&mut buf, Some(5)).unwrap(), 5);
        assert_eq!(&buf[..5], b"hello");
        assert_eq!(archive.read_data(&mut buf, Some(5)).unwrap(), 0);
        archive
            .expect_ok(|raw| unsafe { sys::archive_read_data_skip(raw) })
            .unwrap();
        assert!(archive.input_used() >= 517);

        let (entry, _) = archive.next().unwrap().unwrap();
        assert_eq!(
            unsafe { text(sys::archive_entry_symlink(entry)) }.unwrap(),
            b"file"
        );
        let (entry, _) = archive.next().unwrap().unwrap();
        assert_eq!(
            unsafe { text(sys::archive_entry_hardlink(entry)) }.unwrap(),
            b"file"
        );
        assert!(archive.next().unwrap().is_none());

        // The rest: an option that does not exist, and the callbacks for skipping and seeking.
        let error = archive.expect_ok(|raw| unsafe {
            sys::archive_read_set_format_option(raw, ptr::null(), c"none".as_ptr(), ptr::null())
        });
        assert!(error.unwrap_err().to_string().contains("archive error"));
        unsafe {
            let raw = sys::archive_read_new();
            assert_eq!(sys::archive_read_support_format_iso9660(raw), sys::OK);
            assert_eq!(
                sys::archive_read_append_filter(raw, sys::FILTER_BZIP2),
                sys::OK
            );
            assert_eq!(
                sys::archive_read_append_filter(raw, sys::FILTER_XZ),
                sys::OK
            );
            assert_eq!(
                sys::archive_read_set_skip_callback(raw, skip_callback),
                sys::OK
            );
            assert_eq!(
                sys::archive_read_set_seek_callback(raw, seek_callback),
                sys::OK
            );
            assert_eq!(sys::archive_read_free(raw), sys::OK);
        }
    }

    #[test]
    fn errors_and_panics_of_the_input_come_out() {
        let cancel = CancelToken::new();
        let read_all = |trap| -> Result<(), RustyRarError> {
            let mut archive = open(
                Bytes {
                    data: tar(),
                    position: 0,
                    trap: Some(trap),
                },
                &cancel,
            )?;
            while archive.next()?.is_some() {}
            Ok(())
        };
        for at in [0, 100, 600, 1500] {
            let res = read_all((at, || Err(io::ErrorKind::TimedOut.into())));
            assert!(
                matches!(&res, Err(RustyRarError::Io(e)) if e.kind() == io::ErrorKind::TimedOut),
                "{at}: {res:?}"
            );
            let trap: (usize, fn() -> io::Result<usize>) = (at, || panic!("expected by the test"));
            let panic = catch_unwind(AssertUnwindSafe(|| read_all(trap))).unwrap_err();
            assert_eq!(panic.downcast_ref(), Some(&"expected by the test"));
        }
    }

    #[test]
    fn every_byte_has_its_own_character() {
        let all: std::collections::HashSet<char> = (0..=255).map(windows_1252).collect();
        assert_eq!(all.len(), 256);
        assert_eq!(decode(b"\xe4\x80".to_vec(), false), ("ä€".to_owned(), true));
        assert_eq!(decode("ä".into(), false), ("ä".to_owned(), false));
        assert_eq!(decode("Ã¤".into(), true), ("ä".to_owned(), false));
        assert_eq!(decode("表".into(), true), ("表".to_owned(), false));
        assert_eq!(
            decode("A\u{303}\u{a4}".into(), true),
            ("ä".to_owned(), false)
        );
    }

    /// The size is in the second stream, so everything before it must be understood.
    #[test]
    fn a_dictionary_that_is_too_large_is_refused() {
        let file = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/two-streams.xz");
        let data = std::fs::read(file).unwrap();
        for step in [1, 7, data.len()] {
            let check = |limit| {
                let mut dictionaries = XzDictionaries::with_limit(limit);
                data.chunks(step)
                    .try_for_each(|part| dictionaries.check(part))?;
                assert!(
                    matches!(dictionaries.part, XzPart::Stream),
                    "the end was not understood"
                );
                Ok::<_, RustyRarError>(())
            };
            check(8 << 20).unwrap();
            assert!(matches!(
                check((8 << 20) - 1),
                Err(RustyRarError::UnsupportedFormat(_))
            ));
        }
    }

    #[test]
    fn a_name_without_a_suffix_gets_another_one() {
        let name = |path: &str, format| inner_name(Path::new(path), format);
        assert_eq!(name("d/a.txt.BZ2", ArchiveFormat::Bz2), "a.txt");
        assert_eq!(name("a.xz", ArchiveFormat::Xz), "a");
        assert_eq!(name("a", ArchiveFormat::Xz), "a.out");
        assert_eq!(name(".xz", ArchiveFormat::Xz), ".xz.out");
        assert_eq!(name("ä", ArchiveFormat::Xz), "ä.out");
        // The short ending of BZ2 files.
        assert_eq!(name("notes.txt.bz", ArchiveFormat::Bz2), "notes.txt");
        assert_eq!(name("a.BZ", ArchiveFormat::Bz2), "a");
        assert_eq!(name(".bz", ArchiveFormat::Bz2), ".bz.out");
        assert_eq!(name("a.bz", ArchiveFormat::Xz), "a.bz.out");
    }
}
