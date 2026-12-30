//! Finds out whether a RAR 5 archive ends too early. UnRAR takes a cut between two entries or in a
//! header for the normal end, but RAR 5 always writes a record there.

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, SeekFrom};
use std::path::PathBuf;

use crate::RustyRarError;
use crate::progress::CancelToken;

pub(crate) const TOO_EARLY: &str = "the archive ends too early, files may be missing";

const SIGNATURE: &[u8] = b"Rar!\x1a\x07\x01\0";
/// How far UnRAR looks for the signature, if there is a program in front.
const MAX_PROGRAM: u64 = 2 << 20;

/// The kinds of blocks that matter here.
const ENCRYPTION: u64 = 4;
const END: u64 = 5;

/// What a walk over the blocks of one volume has found.
#[derive(Debug, PartialEq, Eq)]
enum Found {
    End {
        is_last: bool,
    },
    /// The file is over, and there was no end.
    Cut,
    /// Another format, encrypted headers, or something that does not follow the format.
    Unknown,
}

/// Whether one of these volumes, which UnRAR has opened, ends before its last record. False if that
/// is not known, so this is only of use if UnRAR had no problem with the archive.
pub(crate) fn ends_too_early(
    volumes: &[PathBuf],
    cancel: &CancelToken,
) -> Result<bool, RustyRarError> {
    for path in volumes {
        let file = File::open(path)?;
        let len = file.metadata()?.len();
        match find_end(BufReader::new(file), len, cancel)? {
            Found::End { is_last: false } => {}
            Found::End { is_last: true } | Found::Unknown => return Ok(false),
            Found::Cut => return Ok(true),
        }
    }
    // UnRAR itself fails if another volume should follow and is missing.
    Ok(false)
}

/// Nothing in the file can be trusted, so each position is compared with its length `len`.
fn find_end<R: Read + Seek>(
    mut reader: BufReader<R>,
    len: u64,
    cancel: &CancelToken,
) -> Result<Found, RustyRarError> {
    let Some(start) = find_signature(&mut reader)? else {
        return Ok(Found::Unknown);
    };
    let mut position = start + SIGNATURE.len() as u64;
    reader.seek(SeekFrom::Start(position))?;
    loop {
        cancel.check()?;
        // The checksum, and the size of the header in at most 3 bytes.
        let mut left = len.saturating_sub(position);
        let mut start = [0; 7];
        let known = left.min(7) as usize;
        reader.read_exact(&mut start[..known])?;
        let mut rest = start[..known].get(4..).unwrap_or_default();
        let is_whole = rest.iter().any(|byte| byte & 0x80 == 0);
        let Some(size) = number(&mut rest) else {
            return Ok(if is_whole || known == 7 {
                Found::Unknown
            } else {
                Found::Cut
            });
        };
        let first = known - rest.len();
        // With the checksum and the size, so there is always some progress.
        let header_size = first as u64 + size;
        if size == 0 {
            return Ok(Found::Unknown);
        }
        if header_size > left {
            return Ok(Found::Cut);
        }
        // At most 2 MB, as its size has only 3 bytes.
        let mut header = vec![0; header_size as usize];
        reader.seek_relative(-(known as i64))?;
        reader.read_exact(&mut header)?;
        if crc32fast::hash(&header[4..]).to_le_bytes() != header[..4] {
            return Ok(Found::Unknown);
        }
        let mut fields = &header[first..];
        let Some((kind, data_size)) = kind_and_data(&mut fields) else {
            return Ok(Found::Unknown);
        };
        match kind {
            END => {
                let flags = number(&mut fields).unwrap_or(0);
                return Ok(Found::End {
                    is_last: flags & 1 == 0,
                });
            }
            ENCRYPTION => return Ok(Found::Unknown),
            _ => {}
        }
        left -= header_size;
        if data_size > left {
            // UnRAR takes a position that is no number for a damaged header.
            let is_number = (position + header_size).checked_add(data_size).is_some();
            return Ok(if is_number {
                Found::Cut
            } else {
                Found::Unknown
            });
        }
        // Both are in the file, so they fit.
        reader.seek_relative(data_size as i64)?;
        position += header_size + data_size;
    }
}

/// Where UnRAR finds the signature. `None` if the first one is that of another version.
fn find_signature(reader: &mut (impl Read + Seek)) -> io::Result<Option<u64>> {
    let mut start = Vec::new();
    reader
        .take(SIGNATURE.len() as u64)
        .read_to_end(&mut start)?;
    if start == SIGNATURE {
        return Ok(Some(0));
    }
    // The oldest format has another signature.
    if start.starts_with(b"RE~^") {
        return Ok(None);
    }
    reader.take(MAX_PROGRAM).read_to_end(&mut start)?;
    let is_start = |at: &usize| {
        let rest = &start[*at..];
        // The byte after these is the version.
        rest.starts_with(&SIGNATURE[..6]) && rest.get(6).is_some_and(|version| *version < 5)
    };
    // After the first try, it goes on behind the bytes that it has read.
    let found = std::iter::once(0).chain(7..start.len()).find(is_start);
    Ok(found
        .filter(|at| start[*at..].starts_with(SIGNATURE))
        .map(|at| at as u64))
}

/// The start of a header: the kind of the block, and the size of the data after it.
fn kind_and_data(fields: &mut &[u8]) -> Option<(u64, u64)> {
    let kind = number(fields)?;
    let flags = number(fields)?;
    if flags & 1 != 0 {
        // The size of the extra fields, which are in the header.
        number(fields)?;
    }
    let data_size = if flags & 2 != 0 { number(fields)? } else { 0 };
    Some((kind, data_size))
}

/// Take a number from the front: 7 bits in each byte, the lowest first, and the highest bit is set
/// if it goes on. `None` if it does not end or is too large.
fn number(bytes: &mut &[u8]) -> Option<u64> {
    let mut value = 0u64;
    for (i, byte) in bytes.iter().enumerate().take(10) {
        let part = u64::from(byte & 0x7f);
        let shifted = part << (7 * i);
        if shifted >> (7 * i) != part {
            return None;
        }
        value |= shifted;
        if byte & 0x80 == 0 {
            *bytes = &bytes[i + 1..];
            return Some(value);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    const LAST: Found = Found::End { is_last: true };

    fn block(header: &[u8]) -> Vec<u8> {
        let body = [&[header.len() as u8][..], header].concat();
        [&crc32fast::hash(&body).to_le_bytes()[..], &body].concat()
    }

    /// Everything after the signature.
    fn find(blocks: &[u8]) -> Found {
        let bytes = [SIGNATURE, blocks].concat();
        let len = bytes.len() as u64;
        find_end(BufReader::new(Cursor::new(bytes)), len, &CancelToken::new()).unwrap()
    }

    /// The field for a size of data that is not there.
    fn size(mut n: u64) -> Vec<u8> {
        let mut out = Vec::new();
        while n > 0x7f {
            out.push(n as u8 | 0x80);
            n >>= 7;
        }
        out.push(n as u8);
        out
    }

    #[test]
    fn sizes_can_be_anything() {
        let end = block(&[5, 0, 0]);
        let with_data = |n: u64| [block(&[&[2, 2][..], &size(n)].concat()), end.clone()].concat();
        assert_eq!(find(&with_data(0)), LAST);
        assert_eq!(find(&with_data(1)), Found::Cut);
        for n in [end.len() as u64, 1000, 1 << 32, 1 << 63] {
            assert_eq!(find(&with_data(n)), Found::Cut, "{n}");
        }
        // Behind it the position would be a small number again.
        for n in [u64::MAX, u64::MAX - 10] {
            assert_eq!(find(&with_data(n)), Found::Unknown, "{n}");
        }
        // A number of more than 64 bits, one without an end, and a header without the fields.
        for header in [
            &[&[2, 2][..], &[0xff; 9], &[2]].concat()[..],
            &[2, 2, 0x80],
            &[2],
        ] {
            assert_eq!(find(&[block(header), end.clone()].concat()), Found::Unknown);
        }
        // Headers of 0 bytes, with a size in more than 3 bytes, and with the most that is possible.
        assert_eq!(find(&[0; 100]), Found::Unknown);
        assert_eq!(find(&[1, 2, 3, 4, 0x80, 0x80, 0x80, 1]), Found::Unknown);
        assert_eq!(find(&[1, 2, 3, 4, 0xff, 0xff, 0x7f]), Found::Cut);
    }

    #[test]
    fn what_is_not_understood_is_not_called_cut_off() {
        let end = block(&[5, 0, 0]);
        assert_eq!(find(&end), LAST);
        assert_eq!(find(&block(&[5, 0, 1])), Found::End { is_last: false });
        // The headers after this one are encrypted.
        assert_eq!(
            find(&[&block(&[4, 0, 0, 0])[..], &[9; 50]].concat()),
            Found::Unknown
        );
        let mut changed = end;
        changed[0] ^= 1;
        assert_eq!(find(&changed), Found::Unknown);
        // The library uses the first signature, whatever comes later.
        for start in [&b"program Rar!\x1a\x07\0 "[..], b"RE~^ and more"] {
            let bytes = [start, SIGNATURE].concat();
            let len = bytes.len() as u64;
            let found = find_end(BufReader::new(Cursor::new(bytes)), len, &CancelToken::new());
            assert_eq!(found.unwrap(), Found::Unknown);
        }
    }

    #[test]
    fn the_walk_stops_on_cancel_and_reads_no_data() {
        struct Counter(Cursor<Vec<u8>>, u64);
        impl Read for Counter {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                let n = self.0.read(buf)?;
                self.1 += n as u64;
                Ok(n)
            }
        }
        impl Seek for Counter {
            fn seek(&mut self, to: SeekFrom) -> io::Result<u64> {
                self.0.seek(to)
            }
        }
        const DATA: u64 = 20 << 20;
        let header = block(&[&[2, 2][..], &size(DATA)].concat());
        let bytes = [
            SIGNATURE,
            &header,
            &vec![1; DATA as usize],
            &block(&[5, 0, 0]),
        ]
        .concat();
        let len = bytes.len() as u64;
        let mut counter = Counter(Cursor::new(bytes), 0);
        let cancel = CancelToken::new();
        assert_eq!(
            find_end(BufReader::new(&mut counter), len, &cancel).unwrap(),
            LAST
        );
        assert!(counter.1 < 100_000, "{}", counter.1);
        cancel.cancel();
        counter.0.set_position(0);
        let result = find_end(BufReader::new(&mut counter), len, &cancel);
        assert!(
            matches!(result, Err(RustyRarError::Cancelled)),
            "{result:?}"
        );
    }
}
