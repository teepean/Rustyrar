//! Finds out how large the content of an XZ file is. Each stream has an index at its end, with the
//! size of every block.

use std::io::{self, Read, Seek, SeekFrom};

use crate::formats::libarchive_fmt::xz_number;

/// The header of a stream is as long as its footer.
const ENDS: u64 = 12;
/// The most bytes that are read for all indexes and for the zeros between the streams. That is
/// enough for some million blocks.
const MAX_READ: u64 = 16 << 20;
const MAX_STREAMS: usize = 10_000;

/// The size of the content of a file with `len` bytes. `None` if anything in it does not add up:
/// the indexes have to describe the whole file, so nothing else can be before, between or after the
/// streams.
pub(crate) fn content_size(mut file: impl Read + Seek, len: u64) -> io::Result<Option<u64>> {
    let mut size = 0u64;
    let mut end = len;
    let mut left = MAX_READ;
    for _ in 0..MAX_STREAMS {
        let Some((start, content)) = last_stream(&mut file, end, &mut left)? else {
            return Ok(None);
        };
        let Some(sum) = size.checked_add(content) else {
            return Ok(None);
        };
        (size, end) = (sum, start);
        if end == 0 {
            return Ok(Some(size));
        }
    }
    Ok(None)
}

/// The start of the stream that ends at `end` or before some zeros there, and the size of its
/// content. `left` is how much may still be read.
fn last_stream(
    file: &mut (impl Read + Seek),
    end: u64,
    left: &mut u64,
) -> io::Result<Option<(u64, u64)>> {
    let Some(end) = without_padding(file, end, left)? else {
        return Ok(None);
    };
    let Some(index_end) = end.checked_sub(ENDS) else {
        return Ok(None);
    };
    let mut footer = [0; ENDS as usize];
    read_at(file, index_end, &mut footer)?;
    let [c0, c1, c2, c3, s0, s1, s2, s3, f0, f1, b'Y', b'Z'] = footer else {
        return Ok(None);
    };
    if u32::from_le_bytes([c0, c1, c2, c3]) != crc32fast::hash(&footer[4..10]) {
        return Ok(None);
    }
    let index_len = (u64::from(u32::from_le_bytes([s0, s1, s2, s3])) + 1) * 4;
    let Some(index_start) = index_end
        .checked_sub(index_len)
        .filter(|_| index_len <= *left)
    else {
        return Ok(None);
    };
    *left -= index_len;
    // This much is really in the file.
    let mut index = vec![0; index_len as usize];
    read_at(file, index_start, &mut index)?;
    let Some((blocks, content)) = sum_of(&index) else {
        return Ok(None);
    };
    let Some(start) = index_start
        .checked_sub(blocks)
        .and_then(|at| at.checked_sub(ENDS))
    else {
        return Ok(None);
    };
    let mut header = [0; ENDS as usize];
    read_at(file, start, &mut header)?;
    let is_valid = header.starts_with(b"\xfd7zXZ\0")
        && header[6..8] == [f0, f1]
        && header[8..] == crc32fast::hash(&header[6..8]).to_le_bytes();
    Ok(is_valid.then_some((start, content)))
}

/// The place before the zeros that end at `end`. There are always a multiple of 4.
fn without_padding(
    file: &mut (impl Read + Seek),
    mut end: u64,
    left: &mut u64,
) -> io::Result<Option<u64>> {
    // Mostly there are none, so the first pieces are small.
    let mut piece = 4;
    loop {
        let count = end.min(piece);
        if count == 0 || count > *left {
            return Ok(None);
        }
        *left -= count;
        let mut bytes = vec![0; count as usize];
        read_at(file, end - count, &mut bytes)?;
        let zeros = bytes.iter().rev().take_while(|byte| **byte == 0).count() as u64;
        // A stream ends with "YZ".
        if zeros < count {
            return Ok(zeros.is_multiple_of(4).then_some(end - zeros));
        }
        end -= count;
        piece = (piece * 4).min(64 << 10);
    }
}

/// How long all blocks of an index are together, packed and unpacked.
fn sum_of(index: &[u8]) -> Option<(u64, u64)> {
    let (data, crc) = index.split_last_chunk::<4>()?;
    if crc32fast::hash(data).to_le_bytes() != *crc {
        return None;
    }
    let mut data = data.strip_prefix(&[0])?;
    let count = xz_number(&mut data)?;
    let (mut packed, mut unpacked) = (0u64, 0u64);
    // Each step takes something from `data`, whatever `count` is.
    for _ in 0..count {
        let block = xz_number(&mut data)?;
        let content = xz_number(&mut data)?;
        // The smallest block has a header of 8 bytes. A part of LZMA2 has a header of 6 bytes, and
        // at most 2 MB of content.
        if block < 8 || content > (block / 6 + 1).checked_mul(2 << 20)? {
            return None;
        }
        packed = packed.checked_add(block.checked_next_multiple_of(4)?)?;
        unpacked = unpacked.checked_add(content)?;
    }
    (data.len() < 4 && data.iter().all(|byte| *byte == 0)).then_some((packed, unpacked))
}

fn read_at(file: &mut (impl Read + Seek), at: u64, buf: &mut [u8]) -> io::Result<()> {
    file.seek(SeekFrom::Start(at))?;
    file.read_exact(buf)
}
